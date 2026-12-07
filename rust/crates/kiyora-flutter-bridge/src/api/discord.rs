//! Device-local Linux Discord Presence settings and read-only status.
//! No Discord token or private Telegram identifier crosses this bridge.
use super::{BridgeError, id, runtime};
use vault_core::{
    ApiError, DiscordConnectionState, DiscordPresenceConfig, DiscordPresencePreview,
    DiscordPresenceStatus, ErrorCode,
};

#[derive(Debug, Clone)]
pub struct DiscordSettings {
    pub enabled: bool,
    pub application_id: String,
    pub show_album: bool,
    pub show_paused: bool,
    pub show_progress: bool,
    pub show_artwork: bool,
    pub artwork_asset_key: Option<String>,
}

impl From<DiscordPresenceConfig> for DiscordSettings {
    fn from(value: DiscordPresenceConfig) -> Self {
        Self {
            enabled: value.enabled,
            application_id: value.application_id,
            show_album: value.show_album,
            show_paused: value.show_paused,
            show_progress: value.show_progress,
            show_artwork: value.show_artwork,
            artwork_asset_key: value.artwork_asset_key,
        }
    }
}

impl From<DiscordSettings> for DiscordPresenceConfig {
    fn from(value: DiscordSettings) -> Self {
        Self {
            enabled: value.enabled,
            application_id: value.application_id,
            show_album: value.show_album,
            show_paused: value.show_paused,
            show_progress: value.show_progress,
            show_artwork: value.show_artwork,
            artwork_asset_key: value.artwork_asset_key,
        }
    }
}

#[derive(Debug, Clone)]
pub struct DiscordPreview {
    pub details: String,
    pub state: String,
    pub large_image: Option<String>,
    pub large_text: Option<String>,
    pub start_ms: Option<u64>,
    pub end_ms: Option<u64>,
    pub paused: bool,
    pub github_url: String,
}

impl From<DiscordPresencePreview> for DiscordPreview {
    fn from(value: DiscordPresencePreview) -> Self {
        Self {
            details: value.details,
            state: value.state,
            large_image: value.large_image,
            large_text: value.large_text,
            start_ms: value.start_ms,
            end_ms: value.end_ms,
            paused: value.paused,
            github_url: value.github_url,
        }
    }
}

#[derive(Debug, Clone)]
pub struct DiscordStatus {
    pub connection: String,
    pub preview: Option<DiscordPreview>,
}

impl From<DiscordPresenceStatus> for DiscordStatus {
    fn from(value: DiscordPresenceStatus) -> Self {
        let connection = match value.connection {
            DiscordConnectionState::Unsupported => "unsupported",
            DiscordConnectionState::Disabled => "disabled",
            DiscordConnectionState::Idle => "idle",
            DiscordConnectionState::Connecting => "connecting",
            DiscordConnectionState::Connected => "connected",
            DiscordConnectionState::Reconnecting => "reconnecting",
        };
        Self {
            connection: connection.to_owned(),
            preview: value.preview.map(Into::into),
        }
    }
}

async fn fenced_backend(
    session_id: &str,
) -> Result<std::sync::Arc<vault_core::Backend>, BridgeError> {
    let session_id = id(session_id)?;
    let state = runtime().await?;
    let backend = std::sync::Arc::clone(&state.backend);
    if backend
        .context()
        .await
        .is_none_or(|context| context.session_id != session_id)
    {
        return Err(ApiError::new(ErrorCode::Closed).into());
    }
    Ok(backend)
}

pub async fn get_discord_settings(session_id: String) -> Result<DiscordSettings, BridgeError> {
    let backend = fenced_backend(&session_id).await?;
    backend
        .discord_presence_config()
        .map(Into::into)
        .map_err(Into::into)
}

pub async fn set_discord_settings(
    session_id: String,
    settings: DiscordSettings,
) -> Result<(), BridgeError> {
    let backend = fenced_backend(&session_id).await?;
    backend.set_discord_presence_config(settings.into())?;
    // The Rust worker observes the config file on a bounded one-second cadence.
    Ok(())
}

pub async fn get_discord_status(session_id: String) -> Result<DiscordStatus, BridgeError> {
    let backend = fenced_backend(&session_id).await?;
    Ok(backend.discord_presence_status().await.into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn settings_roundtrip_preserves_privacy_controls() {
        let source = DiscordSettings {
            enabled: true,
            application_id: "12345678987654".into(),
            show_album: false,
            show_paused: false,
            show_progress: false,
            show_artwork: false,
            artwork_asset_key: None,
        };
        let core: DiscordPresenceConfig = source.clone().into();
        assert!(core.valid());
        let restored: DiscordSettings = core.into();
        assert_eq!(restored.show_progress, source.show_progress);
        assert_eq!(restored.show_artwork, source.show_artwork);
        assert!(!restored.show_paused);
        assert_eq!(restored.application_id, source.application_id);
    }
}
