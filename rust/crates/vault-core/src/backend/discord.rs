//! Linux Discord Rich Presence. No network requests or audio-thread work.
#[cfg(test)]
use super::discord_config::save_config;
use super::discord_config::{
    CONFIG_FILE, DiscordConnectionState, DiscordPresenceConfig, DiscordPresencePreview,
    DiscordPresenceStatus, GITHUB_URL, read_config,
};
use serde_json::{Value, json};
use std::{
    fs,
    io::{self, Read, Write},
    os::unix::{fs::MetadataExt, net::UnixStream},
    path::{Path, PathBuf},
    thread,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tokio::sync::watch;
use tokio_util::sync::CancellationToken;
use uuid::Uuid;
use vault_media::{PlaybackProgressSample, PlaybackState};
use vault_sync::ProjectionReader;

const FRAME_LIMIT: usize = 64 * 1024;
const IO_TIMEOUT: Duration = Duration::from_millis(500);
const POLL: Duration = Duration::from_millis(250);
const UPDATE_WINDOW: Duration = Duration::from_secs(20);
const MAX_UPDATES: usize = 5;
fn invalid_data() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "invalid Discord IPC data")
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Presence {
    playback_id: Uuid,
    seek_revision: u64,
    title: String,
    artist: String,
    album: String,
    paused: bool,
    position_ms: u64,
    duration_ms: u64,
    sampled_ms: u64,
}

impl Presence {
    fn equivalent(&self, other: &Self, config: &DiscordPresenceConfig) -> bool {
        self.title == other.title
            && self.artist == other.artist
            && (!config.show_album || self.album == other.album)
            && self.paused == other.paused
            && (!config.show_progress
                || self.paused
                || (self.playback_id == other.playback_id
                    && self.seek_revision == other.seek_revision
                    && self.duration_ms == other.duration_ms
                    && self
                        .sampled_ms
                        .saturating_sub(self.position_ms)
                        .abs_diff(other.sampled_ms.saturating_sub(other.position_ms))
                        <= 2000))
    }

    fn preview(&self, config: &DiscordPresenceConfig) -> DiscordPresencePreview {
        let title = if self.title.trim().is_empty() {
            "Unknown track"
        } else {
            self.title.as_str()
        };
        let mut secondary = if self.artist.trim().is_empty() {
            "Unknown artist".to_owned()
        } else {
            self.artist.clone()
        };
        if config.show_album && !self.album.trim().is_empty() {
            secondary.push_str(" · ");
            secondary.push_str(&self.album);
        }
        if self.paused {
            // Prefix so the pause label survives truncation.
            secondary = format!("Paused · {secondary}");
        }
        let large_image = config
            .show_artwork
            .then(|| config.artwork_asset_key.clone())
            .flatten();
        let large_text = large_image.as_ref().map(|_| {
            if config.show_album && !self.album.trim().is_empty() {
                clean_text(&self.album)
            } else {
                "Kiyora".into()
            }
        });
        let (start_ms, end_ms) = if config.show_progress && !self.paused {
            let position = if self.duration_ms > 0 {
                self.position_ms.min(self.duration_ms)
            } else {
                self.position_ms
            };
            let start = self.sampled_ms.saturating_sub(position);
            (
                Some(start),
                (self.duration_ms > 0).then(|| start.saturating_add(self.duration_ms)),
            )
        } else {
            (None, None)
        };
        DiscordPresencePreview {
            details: {
                let text = clean_text(title);
                if text.trim().is_empty() {
                    "Unknown track".into()
                } else {
                    text
                }
            },
            state: clean_text(&secondary),
            large_image,
            large_text,
            start_ms,
            end_ms,
            paused: self.paused,
            github_url: GITHUB_URL.to_owned(),
        }
    }

    fn activity(&self, config: &DiscordPresenceConfig) -> Value {
        let preview = self.preview(config);
        let mut activity = json!({"type": 2, "details": preview.details, "state": preview.state,
            "instance": false, "buttons": [{"label": "GitHub", "url": preview.github_url}]});
        if let Some(start) = preview.start_ms {
            activity["timestamps"] = json!({"start": start});
            if let Some(end) = preview.end_ms {
                activity["timestamps"]["end"] = json!(end);
            }
        }
        if let Some(image) = preview.large_image {
            activity["assets"] = json!({"large_image": image, "large_text": preview.large_text});
        }
        activity
    }
}

fn clean_text(s: &str) -> String {
    let mut result = String::new();
    for c in s.chars().filter(|c| !c.is_control()) {
        if result.len() + c.len_utf8() > 128 {
            break;
        }
        result.push(c);
    }
    result
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |duration| {
            u64::try_from(duration.as_millis()).unwrap_or(u64::MAX)
        })
}

fn current_sample(
    state: &PlaybackState,
    sample: Option<PlaybackProgressSample>,
) -> Option<(PlaybackProgressSample, bool)> {
    let (track_id, paused) = match state {
        PlaybackState::Playing { track_id, .. } => (*track_id, false),
        PlaybackState::Paused { track_id, .. } => (*track_id, true),
        // Buffering is not active listening; clear until PCM resumes.
        _ => return None,
    };
    let sample = sample?;
    (sample.track_id == track_id && sample.paused == paused).then_some((sample, paused))
}

/// Owned by the engine's profile. Closing cancels metadata production and
/// joins the isolated IPC worker before another profile can publish presence.
pub(super) struct DiscordPresence {
    cancel: CancellationToken,
    producer: tokio::task::JoinHandle<()>,
    worker: Option<thread::JoinHandle<()>>,
    status: watch::Receiver<DiscordPresenceStatus>,
}

impl DiscordPresence {
    pub(super) fn start(
        root: &Path,
        reader: ProjectionReader,
        state: watch::Receiver<PlaybackState>,
        progress: watch::Receiver<Option<PlaybackProgressSample>>,
    ) -> Option<Self> {
        let cancel = CancellationToken::new();
        let (tx, rx) = watch::channel(None);
        let (status_tx, status) =
            watch::channel(DiscordPresenceStatus::new(DiscordConnectionState::Idle));
        let (enabled_tx, enabled_rx) = watch::channel(false);
        let runtime = tokio::runtime::Handle::current();
        let worker_cancel = cancel.clone();
        let path = root.join(CONFIG_FILE);
        let worker = thread::Builder::new()
            .name("kiyora-discord".into())
            .spawn(move || {
                run_worker(&path, rx, &worker_cancel, &status_tx, &enabled_tx, || {
                    connect_discord(&runtime, &worker_cancel)
                })
            })
            .ok()?;
        let producer_cancel = cancel.clone();
        let producer = tokio::spawn(produce(
            reader,
            state,
            progress,
            tx,
            enabled_rx,
            producer_cancel,
        ));
        Some(Self {
            cancel,
            producer,
            worker: Some(worker),
            status,
        })
    }

    pub(super) fn stop(&self) {
        self.cancel.cancel();
        self.producer.abort();
        if let Some(worker) = &self.worker {
            worker.thread().unpark();
        }
    }

    pub(super) fn status(&self) -> DiscordPresenceStatus {
        self.status.borrow().clone()
    }

    pub(super) async fn close(mut self) {
        self.stop();
        if let Some(worker) = self.worker.take() {
            let _ = tokio::task::spawn_blocking(move || worker.join()).await;
        }
    }
}

impl Drop for DiscordPresence {
    fn drop(&mut self) {
        self.stop();
    }
}

async fn produce(
    reader: ProjectionReader,
    state: watch::Receiver<PlaybackState>,
    progress: watch::Receiver<Option<PlaybackProgressSample>>,
    tx: watch::Sender<Option<Presence>>,
    mut enabled: watch::Receiver<bool>,
    cancel: CancellationToken,
) {
    let mut interval = tokio::time::interval(POLL);
    interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut metadata: Option<(Uuid, vault_domain::Metadata)> = None;
    loop {
        if !*enabled.borrow_and_update() {
            metadata = None;
            tx.send_replace(None);
            tokio::select! {
                _ = cancel.cancelled() => break,
                changed = enabled.changed() => if changed.is_err() { break; },
            }
            continue;
        }
        tokio::select! {
            _ = cancel.cancelled() => break,
            _ = interval.tick() => {},
            changed = enabled.changed() => { if changed.is_err() { break; } continue; }
        }
        if state.has_changed().is_err() || progress.has_changed().is_err() {
            break;
        }
        let Some((sample, _)) = current_sample(&state.borrow(), *progress.borrow()) else {
            tx.send_replace(None);
            continue;
        };
        if metadata
            .as_ref()
            .is_none_or(|(id, _)| *id != sample.track_id)
        {
            tx.send_replace(None);
            let result = tokio::select! {
                _ = cancel.cancelled() => break,
                result = tokio::time::timeout(Duration::from_secs(2), reader.track(sample.track_id)) => result,
            };
            let Ok(Ok(Some(track))) = result else {
                continue;
            };
            metadata = Some((sample.track_id, track.metadata));
        }
        // Metadata lookup may suspend across a skip, seek or profile switch.
        let Some((fresh, paused)) = current_sample(&state.borrow(), *progress.borrow()) else {
            tx.send_replace(None);
            continue;
        };
        let Some((_, meta)) = metadata.as_ref().filter(|(id, _)| *id == fresh.track_id) else {
            tx.send_replace(None);
            continue;
        };
        tx.send_replace(Some(Presence {
            playback_id: fresh.playback_id,
            seek_revision: fresh.seek_revision,
            title: meta.title.clone(),
            artist: meta.performer.clone(),
            album: meta.album.clone(),
            paused,
            position_ms: fresh.position_ms,
            duration_ms: fresh.duration_ms,
            sampled_ms: now_ms(),
        }));
    }
    tx.send_replace(None);
}

fn socket_paths() -> Vec<PathBuf> {
    let mut roots = Vec::new();
    for key in ["XDG_RUNTIME_DIR", "TMPDIR", "TMP", "TEMP"] {
        if let Some(root) = std::env::var_os(key)
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
            && !roots.contains(&root)
        {
            roots.push(root);
        }
    }
    let tmp = PathBuf::from("/tmp");
    if !roots.contains(&tmp) {
        roots.push(tmp);
    }
    let mut paths = Vec::new();
    for root in roots {
        for subdir in [
            "",
            "app/com.discordapp.Discord",
            "app/dev.vencord.Vesktop",
            "app/com.discordapp.DiscordCanary",
            "app/com.discordapp.DiscordPTB",
        ] {
            for i in 0..10 {
                paths.push(root.join(subdir).join(format!("discord-ipc-{i}")));
            }
        }
    }
    paths
}

fn connect_discord(
    runtime: &tokio::runtime::Handle,
    cancel: &CancellationToken,
) -> io::Result<UnixStream> {
    connect_paths(runtime, cancel, socket_paths())
}

fn connect_paths(
    runtime: &tokio::runtime::Handle,
    cancel: &CancellationToken,
    paths: Vec<PathBuf>,
) -> io::Result<UnixStream> {
    let uid = fs::metadata("/proc/self")?.uid();
    runtime.block_on(async {
        // A single deadline bounds discovery even if several sockets have full accept queues.
        let attempt = async {
            for path in paths {
                if let Ok(stream) = tokio::net::UnixStream::connect(path).await {
                    // Never disclose playback metadata to another local user's socket.
                    if stream.peer_cred().is_ok_and(|cred| cred.uid() == uid) {
                        let stream = stream.into_std()?;
                        stream.set_nonblocking(false)?;
                        return Ok(stream);
                    }
                }
            }
            Err(io::Error::new(io::ErrorKind::NotFound, "Discord IPC unavailable"))
        };
        tokio::select! {
            _ = cancel.cancelled() => Err(io::Error::new(io::ErrorKind::Interrupted, "Discord IPC cancelled")),
            result = tokio::time::timeout(IO_TIMEOUT, attempt) => result.map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "Discord IPC connection timeout"))?,
        }
    })
}

struct Connection(UnixStream);

fn remaining(deadline: Instant) -> io::Result<Duration> {
    deadline
        .checked_duration_since(Instant::now())
        .filter(|duration| !duration.is_zero())
        .ok_or_else(|| io::Error::new(io::ErrorKind::TimedOut, "Discord IPC frame timeout"))
}

impl Connection {
    fn new(stream: UnixStream, id: &str) -> io::Result<Self> {
        stream.set_read_timeout(Some(IO_TIMEOUT))?;
        stream.set_write_timeout(Some(IO_TIMEOUT))?;
        let mut this = Self(stream);
        this.send(
            0,
            &serde_json::to_vec(&json!({"v": 1, "client_id": id})).map_err(io::Error::other)?,
        )?;
        this.await_response(None)?;
        Ok(this)
    }

    fn send(&mut self, opcode: u32, body: &[u8]) -> io::Result<()> {
        if body.len() > FRAME_LIMIT {
            return Err(invalid_data());
        }
        let len = u32::try_from(body.len()).map_err(|_| invalid_data())?;
        let deadline = Instant::now() + IO_TIMEOUT;
        for mut bytes in [&opcode.to_le_bytes()[..], &len.to_le_bytes()[..], body] {
            while !bytes.is_empty() {
                self.0.set_write_timeout(Some(remaining(deadline)?))?;
                match self.0.write(bytes) {
                    Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
                    Ok(n) => bytes = &bytes[n..],
                    Err(err) if err.kind() == io::ErrorKind::Interrupted => {}
                    Err(err) => return Err(err),
                }
            }
        }
        Ok(())
    }

    fn read_bounded(&mut self, mut bytes: &mut [u8], deadline: Instant) -> io::Result<()> {
        while !bytes.is_empty() {
            self.0.set_read_timeout(Some(remaining(deadline)?))?;
            match self.0.read(bytes) {
                Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
                Ok(n) => bytes = &mut bytes[n..],
                Err(err) if err.kind() == io::ErrorKind::Interrupted => {}
                Err(err) => return Err(err),
            }
        }
        Ok(())
    }

    fn receive(&mut self) -> io::Result<Option<(u32, Vec<u8>)>> {
        let mut header = [0u8; 8];
        // Idle timeouts are normal, partial-frame timeouts break the stream.
        self.0.set_read_timeout(Some(IO_TIMEOUT))?;
        match self.0.read_exact(&mut header[..1]) {
            Ok(()) => {}
            Err(err)
                if matches!(
                    err.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
                ) =>
            {
                return Ok(None);
            }
            Err(err) => return Err(err),
        }
        let deadline = Instant::now() + IO_TIMEOUT;
        self.read_bounded(&mut header[1..], deadline)?;
        let opcode = u32::from_le_bytes(header[..4].try_into().map_err(|_| invalid_data())?);
        let len = u32::from_le_bytes(header[4..].try_into().map_err(|_| invalid_data())?) as usize;
        if len > FRAME_LIMIT {
            return Err(invalid_data());
        }
        let mut body = vec![0; len];
        self.read_bounded(&mut body, deadline)?;
        Ok(Some((opcode, body)))
    }

    fn poll(&mut self) -> io::Result<Option<Value>> {
        match self.receive()? {
            None => Ok(None),
            Some((1, body)) => serde_json::from_slice(&body)
                .map(Some)
                .map_err(|_| invalid_data()),
            Some((3, body)) => {
                self.send(4, &body)?;
                Ok(None)
            }
            Some((4, _)) => Ok(None),
            _ => Err(invalid_data()), // CLOSE or unexpected opcode
        }
    }

    fn await_response(&mut self, nonce: Option<&str>) -> io::Result<()> {
        let deadline = Instant::now() + IO_TIMEOUT * 3;
        while Instant::now() < deadline {
            let Some(value) = self.poll()? else { continue };
            if nonce.is_none() && value["evt"] == "READY" && value["cmd"] == "DISPATCH" {
                return Ok(());
            }
            if nonce.is_some_and(|nonce| value["nonce"] == nonce) {
                if value["evt"] == "ERROR" || value["cmd"] != "SET_ACTIVITY" {
                    return Err(invalid_data());
                }
                return Ok(());
            }
            if nonce.is_none() && value["evt"] == "ERROR" {
                return Err(invalid_data());
            }
        }
        Err(io::Error::new(
            io::ErrorKind::TimedOut,
            "Discord IPC response timeout",
        ))
    }

    fn set_activity(&mut self, activity: Option<Value>) -> io::Result<()> {
        let nonce = Uuid::new_v4().to_string();
        let payload = json!({
            "cmd": "SET_ACTIVITY",
            "args": {"pid": std::process::id(), "activity": activity},
            "nonce": nonce
        });
        self.send(1, &serde_json::to_vec(&payload).map_err(io::Error::other)?)?;
        self.await_response(Some(&nonce))
    }

    fn clear(&mut self) {
        // Best effort; closing the socket also removes the connection's activity.
        let _ = self.set_activity(None);
    }
}

fn publish_status(tx: &watch::Sender<DiscordPresenceStatus>, value: DiscordPresenceStatus) {
    tx.send_if_modified(|previous| {
        if *previous == value {
            false
        } else {
            *previous = value;
            true
        }
    });
}

fn run_worker(
    path: &Path,
    rx: watch::Receiver<Option<Presence>>,
    cancel: &CancellationToken,
    status: &watch::Sender<DiscordPresenceStatus>,
    enabled: &watch::Sender<bool>,
    connect: impl Fn() -> io::Result<UnixStream>,
) {
    use DiscordConnectionState as State;
    let mut connection: Option<Connection> = None;
    let mut config = DiscordPresenceConfig::default();
    let mut sent: Option<Presence> = None;
    let mut force_update = false;
    let mut updates = std::collections::VecDeque::<Instant>::new();
    let mut retry_at = Instant::now();
    let mut retry = Duration::from_secs(1);
    let mut config_at = Instant::now();
    loop {
        if cancel.is_cancelled() || rx.has_changed().is_err() {
            break;
        }
        if Instant::now() >= config_at {
            config_at = Instant::now() + Duration::from_secs(1);
            let next = read_config(path).unwrap_or_default();
            if next != config {
                enabled.send_replace(next.enabled);
                if !next.enabled || !config.enabled || next.application_id != config.application_id
                {
                    publish_status(
                        status,
                        DiscordPresenceStatus::new(if next.enabled {
                            State::Idle
                        } else {
                            State::Disabled
                        }),
                    );
                    if let Some(mut old) = connection.take()
                        && sent.is_some()
                    {
                        old.clear();
                    }
                    sent = None;
                    updates.clear();
                    retry_at = Instant::now();
                    retry = Duration::from_secs(1);
                } else {
                    // Privacy switches must apply immediately, even inside the rate window.
                    force_update = true;
                }
                config = next;
            }
        }
        let desired = rx
            .borrow()
            .clone()
            .filter(|p| config.enabled && (!p.paused || config.show_paused));
        if connection.is_none() {
            if !config.enabled {
                publish_status(status, DiscordPresenceStatus::new(State::Disabled));
            } else if desired.is_none() {
                publish_status(status, DiscordPresenceStatus::new(State::Idle));
            } else if Instant::now() >= retry_at {
                publish_status(status, DiscordPresenceStatus::new(State::Connecting));
                match connect().and_then(|stream| Connection::new(stream, &config.application_id)) {
                    Ok(client) => {
                        connection = Some(client);
                        sent = None;
                        publish_status(status, DiscordPresenceStatus::new(State::Connected));
                    }
                    Err(_) => {
                        publish_status(status, DiscordPresenceStatus::new(State::Reconnecting));
                        retry_at = Instant::now() + retry;
                        retry = (retry * 2).min(Duration::from_secs(30));
                    }
                }
                // Reload config and refilter after potentially slow handshake.
                config_at = Instant::now();
                continue;
            } else {
                publish_status(status, DiscordPresenceStatus::new(State::Reconnecting));
            }
            thread::park_timeout(if config.enabled {
                POLL
            } else {
                Duration::from_secs(1)
            });
            continue;
        }
        while updates
            .front()
            .is_some_and(|t| t.elapsed() >= UPDATE_WINDOW)
        {
            updates.pop_front();
        }
        let changed = match (&sent, &desired) {
            (Some(old), Some(new)) => force_update || !old.equivalent(new, &config),
            (None, None) => false,
            _ => true,
        };
        let due = desired.is_none() || force_update || updates.len() < MAX_UPDATES;
        let Some(client) = connection.as_mut() else {
            continue;
        };
        let result = if changed && (due || sent.is_some()) {
            if cancel.is_cancelled() || rx.has_changed().is_err() {
                break;
            }
            // A skip/pause may arrive while the previous ACK is pending. Read the
            // newest snapshot, never publish the one captured before handshake.
            let latest = rx
                .borrow()
                .clone()
                .filter(|p| config.enabled && (!p.paused || config.show_paused));
            let publish = if due { latest } else { None };
            let preview = publish.as_ref().map(|p| p.preview(&config));
            client
                .set_activity(publish.as_ref().map(|p| p.activity(&config)))
                .map(|()| {
                    if publish.is_some() {
                        updates.push_back(Instant::now());
                    }
                    sent = publish;
                    force_update = false;
                    retry = Duration::from_secs(1);
                    publish_status(
                        status,
                        DiscordPresenceStatus {
                            connection: State::Connected,
                            preview,
                        },
                    );
                })
        } else {
            client.poll().map(|_| ())
        };
        if result.is_err() {
            connection = None;
            sent = None;
            publish_status(status, DiscordPresenceStatus::new(State::Reconnecting));
            retry_at = Instant::now() + retry;
            retry = (retry * 2).min(Duration::from_secs(30));
        }
    }
    if let Some(mut client) = connection
        && sent.is_some()
    {
        client.clear();
    }
    publish_status(
        status,
        DiscordPresenceStatus::new(if config.enabled {
            State::Idle
        } else {
            State::Disabled
        }),
    );
}

#[cfg(test)]
#[allow(
    clippy::unwrap_used,
    reason = "IPC fixture setup and assertions must fail the test immediately"
)]
mod tests {
    use super::*;

    fn presence(paused: bool) -> Presence {
        Presence {
            playback_id: Uuid::new_v4(),
            seek_revision: 0,
            title: "A track".into(),
            artist: "An artist".into(),
            album: "An album".into(),
            paused,
            position_ms: 20_000,
            duration_ms: 100_000,
            sampled_ms: 1_000_000,
        }
    }

    fn config() -> DiscordPresenceConfig {
        DiscordPresenceConfig {
            enabled: true,
            application_id: "123456789".into(),
            show_album: true,
            show_paused: true,
            ..DiscordPresenceConfig::default()
        }
    }

    #[test]
    fn payload_and_dedup() {
        let p = presence(false);
        let payload = p.activity(&config());
        assert_eq!(payload["type"], 2);
        assert_eq!(payload["details"], "A track");
        assert_eq!(payload["state"], "An artist · An album");
        assert_eq!(
            payload["timestamps"],
            json!({"start": 980000, "end": 1080000})
        );
        let mut next = p.clone();
        next.sampled_ms += 250;
        next.position_ms += 250;
        assert!(p.equivalent(&next, &config()));
        next.seek_revision += 1;
        assert!(!p.equivalent(&next, &config()));
        next.paused = true;
        let activity = next.activity(&config());
        assert!(activity.get("timestamps").is_none());
        assert_eq!(activity["state"], "Paused · An artist · An album");
        let mut private = config();
        private.show_album = false;
        assert_eq!(next.activity(&private)["state"], "Paused · An artist");
        private.show_progress = false;
        private.artwork_asset_key = Some("kiyora_logo".into());
        let activity = p.activity(&private);
        assert!(activity.get("timestamps").is_none());
        assert_eq!(activity["assets"]["large_image"], "kiyora_logo");
        assert_eq!(activity["assets"]["large_text"], "Kiyora");
        assert_eq!(activity["buttons"][0]["url"], GITHUB_URL);
        private.show_artwork = false;
        assert!(p.activity(&private).get("assets").is_none());
        let mut changed = p.clone();
        changed.seek_revision += 1;
        changed.album = "Private album".into();
        assert!(p.equivalent(&changed, &private));
        assert!(clean_text(&"界".repeat(100)).len() <= 128);
    }

    #[test]
    fn config_roundtrip_and_invalid_fails_closed() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(CONFIG_FILE);
        save_config(&path, &config()).unwrap();
        assert_eq!(read_config(&path).unwrap(), config());
        save_config(&path, &DiscordPresenceConfig::default()).unwrap();
        assert!(!read_config(&path).unwrap().enabled);
        fs::write(&path, "{broken").unwrap();
        assert!(read_config(&path).is_err());
        let mut bad = config();
        bad.application_id = "invalid".into();
        assert!(save_config(&path, &bad).is_err());
        let mut disabled = config();
        disabled.enabled = false;
        save_config(&path, &disabled).unwrap();
        assert_eq!(read_config(&path).unwrap(), disabled);
        let legacy: DiscordPresenceConfig = serde_json::from_str(
            r#"{"enabled":true,"application_id":"123456789","show_album":false,"show_paused":false}"#,
        ).unwrap();
        assert!(legacy.show_progress);
        assert!(legacy.show_artwork);
        bad = config();
        bad.artwork_asset_key = Some("https://example.com/private.png".into());
        assert!(!bad.valid());
    }

    fn read_frame(stream: &mut UnixStream) -> (u32, Value) {
        let mut header = [0; 8];
        stream.read_exact(&mut header).unwrap();
        let opcode = u32::from_le_bytes(header[..4].try_into().unwrap());
        let len = u32::from_le_bytes(header[4..].try_into().unwrap()) as usize;
        let mut body = vec![0; len];
        stream.read_exact(&mut body).unwrap();
        (opcode, serde_json::from_slice(&body).unwrap())
    }

    fn send_frame(stream: &mut UnixStream, opcode: u32, body: Value) {
        let body = serde_json::to_vec(&body).unwrap();
        stream.write_all(&opcode.to_le_bytes()).unwrap();
        stream
            .write_all(&(body.len() as u32).to_le_bytes())
            .unwrap();
        stream.write_all(&body).unwrap();
    }

    fn ready(server: &mut UnixStream) {
        let (opcode, handshake) = read_frame(server);
        assert_eq!(opcode, 0);
        assert_eq!(handshake, json!({"v": 1, "client_id": "123456789"}));
        send_frame(server, 3, json!({"ping": 42}));
        assert_eq!(read_frame(server), (4, json!({"ping": 42})));
        send_frame(server, 1, json!({"cmd":"DISPATCH", "evt":"READY"}));
    }

    fn ack(server: &mut UnixStream, payload: &Value) {
        send_frame(
            server,
            1,
            json!({"cmd":"SET_ACTIVITY", "nonce":payload["nonce"], "evt":null}),
        );
    }

    #[test]
    fn fake_server_handshake_activity_pause_clear() {
        let (client, mut server) = UnixStream::pair().unwrap();
        server
            .set_read_timeout(Some(Duration::from_secs(3)))
            .unwrap();
        let mock = thread::spawn(move || {
            ready(&mut server);
            for (paused, clear) in [(false, false), (true, false), (false, true)] {
                let (opcode, payload) = read_frame(&mut server);
                assert_eq!(opcode, 1);
                assert_eq!(payload["cmd"], "SET_ACTIVITY");
                assert_eq!(payload["args"]["pid"], std::process::id());
                let activity = &payload["args"]["activity"];
                if clear {
                    assert!(activity.is_null());
                } else {
                    assert_eq!(activity["type"], 2);
                    assert_eq!(activity.get("timestamps").is_none(), paused);
                }
                ack(&mut server, &payload);
            }
        });
        let mut conn = Connection::new(client, "123456789").unwrap();
        conn.set_activity(Some(presence(false).activity(&config())))
            .unwrap();
        conn.set_activity(Some(presence(true).activity(&config())))
            .unwrap();
        conn.set_activity(None).unwrap();
        mock.join().unwrap();
    }

    #[test]
    fn fake_server_reconnect_and_disable_clear() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(CONFIG_FILE);
        save_config(&path, &config()).unwrap();
        let listener =
            std::os::unix::net::UnixListener::bind(dir.path().join("discord-ipc-0")).unwrap();
        listener.set_nonblocking(true).unwrap();
        let socket = dir.path().join("discord-ipc-0");
        let (tx, rx) = watch::channel(Some(presence(false)));
        let cancel = CancellationToken::new();
        let worker_cancel = cancel.clone();
        let worker_path = path.clone();
        let worker = thread::spawn(move || {
            let (status, _) =
                watch::channel(DiscordPresenceStatus::new(DiscordConnectionState::Idle));
            let (enabled, _) = watch::channel(false);
            run_worker(&worker_path, rx, &worker_cancel, &status, &enabled, || {
                UnixStream::connect(&socket)
            })
        });
        let accept = || {
            let deadline = Instant::now() + Duration::from_secs(8);
            loop {
                match listener.accept() {
                    Ok((stream, _)) => {
                        stream
                            .set_read_timeout(Some(Duration::from_secs(6)))
                            .unwrap();
                        break stream;
                    }
                    Err(err)
                        if err.kind() == io::ErrorKind::WouldBlock && Instant::now() < deadline =>
                    {
                        thread::sleep(Duration::from_millis(20))
                    }
                    Err(err) => panic!("accept failed: {err}"),
                }
            }
        };
        let mut first = accept();
        ready(&mut first);
        let (_, payload) = read_frame(&mut first);
        assert_eq!(payload["args"]["activity"]["type"], 2);
        ack(&mut first, &payload);
        drop(first);
        let mut second = accept();
        ready(&mut second);
        let (_, payload) = read_frame(&mut second);
        assert_eq!(payload["args"]["activity"]["type"], 2);
        ack(&mut second, &payload);
        save_config(&path, &DiscordPresenceConfig::default()).unwrap();
        let (_, payload) = read_frame(&mut second);
        assert!(payload["args"]["activity"].is_null());
        ack(&mut second, &payload);
        cancel.cancel();
        drop(tx);
        worker.join().unwrap();
    }

    #[test]
    fn fake_server_refilters_after_handshake_and_privacy_changes() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(CONFIG_FILE);
        save_config(&path, &config()).unwrap();
        let (client, mut server) = UnixStream::pair().unwrap();
        server
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        let (tx, rx) = watch::channel(Some(presence(false)));
        let (status_tx, status_rx) =
            watch::channel(DiscordPresenceStatus::new(DiscordConnectionState::Idle));
        let (enabled, _) = watch::channel(false);
        let cancel = CancellationToken::new();
        let worker_cancel = cancel.clone();
        let worker_path = path.clone();
        let worker = thread::spawn(move || {
            let client = std::sync::Mutex::new(Some(client));
            run_worker(
                &worker_path,
                rx,
                &worker_cancel,
                &status_tx,
                &enabled,
                || {
                    client
                        .lock()
                        .unwrap()
                        .take()
                        .ok_or(io::ErrorKind::NotFound.into())
                },
            )
        });
        let (opcode, _) = read_frame(&mut server);
        assert_eq!(opcode, 0);
        let mut latest = presence(false);
        latest.title = "Latest track".into();
        tx.send_replace(Some(latest.clone()));
        send_frame(&mut server, 1, json!({"cmd":"DISPATCH", "evt":"READY"}));
        let (_, first) = read_frame(&mut server);
        assert_eq!(first["args"]["activity"]["details"], "Latest track");
        ack(&mut server, &first);
        let deadline = Instant::now() + Duration::from_secs(2);
        while status_rx.borrow().preview.is_none() {
            assert!(Instant::now() < deadline);
            thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(
            status_rx.borrow().preview.as_ref().unwrap().details,
            "Latest track"
        );
        let mut private = config();
        private.show_album = false;
        private.show_progress = false;
        private.show_paused = false;
        save_config(&path, &private).unwrap();
        let (_, filtered) = read_frame(&mut server);
        assert_eq!(filtered["args"]["activity"]["state"], "An artist");
        assert!(filtered["args"]["activity"].get("timestamps").is_none());
        ack(&mut server, &filtered);
        latest.paused = true;
        tx.send_replace(Some(latest));
        let (_, clear) = read_frame(&mut server);
        assert!(clear["args"]["activity"].is_null());
        ack(&mut server, &clear);
        cancel.cancel();
        drop(tx);
        worker.join().unwrap();
    }

    #[test]
    fn real_unix_socket_discovery_accepts_same_user_peer() {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("discord-ipc-3");
        let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .unwrap();
        let cancel = CancellationToken::new();
        let stream = connect_paths(
            runtime.handle(),
            &cancel,
            vec![dir.path().join("missing"), socket],
        )
        .unwrap();
        let (_peer, _) = listener.accept().unwrap();
        drop(stream);
    }
}
