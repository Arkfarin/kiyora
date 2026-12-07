//! Device-local Discord settings and bridge-safe status types.
use super::Backend;
use crate::{ApiError, ErrorCode};
use serde::{Deserialize, Serialize};

#[cfg(target_os = "linux")]
pub(super) const CONFIG_FILE: &str = "discord-presence.json";
#[cfg(target_os = "linux")]
pub(super) const GITHUB_URL: &str = "https://github.com/arkfarin/kiyora";

/// Device-local opt-in. An empty application ID is allowed only when disabled.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct DiscordPresenceConfig {
    pub enabled: bool,
    pub application_id: String,
    /// If false, hide the album name while retaining title and artist.
    pub show_album: bool,
    /// If false, clear activity whenever audio is paused or buffering.
    pub show_paused: bool,
    /// When false, omit all playback timestamps.
    pub show_progress: bool,
    /// Permit an explicitly registered Discord application asset.
    pub show_artwork: bool,
    /// A pre-registered asset key, never a private file or arbitrary URL.
    pub artwork_asset_key: Option<String>,
}

impl Default for DiscordPresenceConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            application_id: String::new(),
            show_album: true,
            show_paused: true,
            show_progress: true,
            show_artwork: true,
            artwork_asset_key: None,
        }
    }
}

impl DiscordPresenceConfig {
    pub fn valid(&self) -> bool {
        ((!self.enabled && self.application_id.is_empty())
            || (self.application_id.parse::<u64>().is_ok_and(|id| id != 0)
                && self.application_id.bytes().all(|b| b.is_ascii_digit())))
            && self.artwork_asset_key.as_ref().is_none_or(|key| {
                !key.is_empty()
                    && key.len() <= 128
                    && key
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
            })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DiscordConnectionState {
    Unsupported,
    Disabled,
    Idle,
    Connecting,
    Connected,
    Reconnecting,
}

/// The last activity acknowledged by Discord. No private paths, raw socket
/// responses, account identifiers, or Telegram URLs are exposed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiscordPresencePreview {
    pub details: String,
    pub state: String,
    pub large_image: Option<String>,
    pub large_text: Option<String>,
    pub start_ms: Option<u64>,
    pub end_ms: Option<u64>,
    pub paused: bool,
    pub github_url: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiscordPresenceStatus {
    pub connection: DiscordConnectionState,
    pub preview: Option<DiscordPresencePreview>,
}

impl DiscordPresenceStatus {
    pub(super) fn new(connection: DiscordConnectionState) -> Self {
        Self {
            connection,
            preview: None,
        }
    }
}

#[cfg(target_os = "linux")]
use std::{
    fs,
    io::{self, Read},
    path::Path,
};

#[cfg(target_os = "linux")]
pub(super) fn read_config(path: &Path) -> io::Result<DiscordPresenceConfig> {
    fn invalid_data() -> io::Error {
        io::Error::new(io::ErrorKind::InvalidData, "invalid Discord configuration")
    }
    let config = match fs::metadata(path) {
        Ok(metadata) => {
            if !metadata.is_file() || metadata.len() > 4096 {
                return Err(invalid_data());
            }
            let file = fs::File::open(path)?;
            let mut bytes = Vec::new();
            file.take(4097).read_to_end(&mut bytes)?;
            if bytes.len() > 4096 {
                return Err(invalid_data());
            }
            serde_json::from_slice(&bytes).map_err(|_| invalid_data())?
        }
        Err(err) if err.kind() == io::ErrorKind::NotFound => {
            // Setting the ID explicitly opts in for this process. Persisted
            // settings, including disabled, always override the environment.
            let application_id = std::env::var("KIYORA_DISCORD_APPLICATION_ID").unwrap_or_default();
            DiscordPresenceConfig {
                enabled: !application_id.is_empty(),
                application_id,
                ..DiscordPresenceConfig::default()
            }
        }
        Err(err) => return Err(err),
    };
    if !config.valid() {
        return Err(invalid_data());
    }
    Ok(config)
}

#[cfg(target_os = "linux")]
pub(super) fn save_config(path: &Path, config: &DiscordPresenceConfig) -> io::Result<()> {
    if !config.valid() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "invalid Discord configuration",
        ));
    }
    let dir = path.parent().ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "missing configuration directory",
        )
    })?;
    let mut file = tempfile::NamedTempFile::new_in(dir)?;
    serde_json::to_writer(file.as_file_mut(), config).map_err(io::Error::other)?;
    file.as_file().sync_all()?;
    file.persist(path).map_err(|err| err.error)?;
    fs::File::open(dir)?.sync_all()?;
    Ok(())
}

impl Backend {
    pub fn discord_presence_config(&self) -> Result<DiscordPresenceConfig, ApiError> {
        #[cfg(target_os = "linux")]
        return read_config(&self.store.root().join(CONFIG_FILE)).map_err(Into::into);
        #[cfg(not(target_os = "linux"))]
        Ok(DiscordPresenceConfig::default())
    }

    pub fn set_discord_presence_config(
        &self,
        config: DiscordPresenceConfig,
    ) -> Result<(), ApiError> {
        if !config.valid() {
            return Err(ApiError::new(ErrorCode::InvalidInput));
        }
        #[cfg(target_os = "linux")]
        return save_config(&self.store.root().join(CONFIG_FILE), &config).map_err(Into::into);
        #[cfg(not(target_os = "linux"))]
        Err(ApiError::new(ErrorCode::InvalidInput))
    }

    pub async fn discord_presence_status(&self) -> DiscordPresenceStatus {
        #[cfg(target_os = "linux")]
        {
            if let Some(status) = self
                .session
                .lock()
                .await
                .as_ref()
                .and_then(|s| s.discord_presence.as_ref())
                .map(|rpc| rpc.status())
            {
                return status;
            }
            let enabled = self
                .discord_presence_config()
                .is_ok_and(|config| config.enabled);
            DiscordPresenceStatus::new(if enabled {
                DiscordConnectionState::Idle
            } else {
                DiscordConnectionState::Disabled
            })
        }
        #[cfg(not(target_os = "linux"))]
        DiscordPresenceStatus::new(DiscordConnectionState::Unsupported)
    }
}
