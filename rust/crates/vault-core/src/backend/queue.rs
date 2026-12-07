use super::*;

/// Deduplicate only the membership request, never the occurrence list.
fn unique_track_ids(tracks: &[Uuid]) -> Vec<Uuid> {
    let mut seen = std::collections::HashSet::new();
    let mut unique = Vec::new();
    let mut previous = None;
    for &id in tracks {
        // Repeated occurrences often come in runs (including Repeat-like
        // playlists). Avoid hashing the same ID for each adjacent occurrence.
        if previous != Some(id) && seen.insert(id) {
            unique.push(id);
        }
        previous = Some(id);
    }
    unique
}

/// Validate the persisted occurrence permutation in linear time without
/// cloning and sorting the entire rank array.
fn valid_occurrence_ranks(ranks: &[usize]) -> bool {
    let mut seen = vec![false; ranks.len()];
    ranks.iter().all(|&rank| {
        seen.get_mut(rank)
            .is_some_and(|entry| !std::mem::replace(entry, true))
    })
}

/// Seeded Fisher–Yates over paired occurrence ranks and IDs. One random
/// seed per shuffle, rather than one OS-generated UUID per occurrence.
fn shuffle_occurrences(tracks: &mut [Uuid], ranks: &mut [usize], mut seed: u64) {
    debug_assert_eq!(tracks.len(), ranks.len());
    for i in (1..tracks.len()).rev() {
        let bound = (i + 1) as u64;
        // Rejection avoids modulo bias. SplitMix64 is sufficient for a
        // playback permutation; it is not used for security or identity.
        let threshold = bound.wrapping_neg() % bound;
        let j = loop {
            seed = seed.wrapping_add(0x9e3779b97f4a7c15);
            let mut z = seed;
            z = (z ^ (z >> 30)).wrapping_mul(0xbf58476d1ce4e5b9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94d049bb133111eb);
            z ^= z >> 31;
            if z >= threshold {
                break (z % bound) as usize;
            }
        };
        tracks.swap(i, j);
        ranks.swap(i, j);
    }
}

#[derive(Default)]
pub(super) struct Queue {
    id: Uuid,
    tracks: Arc<Vec<Uuid>>,
    // Stable occurrence ranks restore the remaining sequence, including duplicates.
    order: Arc<Vec<usize>>,
    position: Option<usize>,
    revision: u64,
    repeat: RepeatMode,
    shuffle: bool,
    crossfade_ms: u32,
    normalization: bool,
    persistence: Option<QueuePersistence>,
    resume_token: Uuid,
    progress: PlaybackProgress,
}
#[derive(Clone, Copy)]
pub(super) struct QueueReplacementFence {
    ticket: Uuid,
    queue_id: Uuid,
    revision: u64,
}

/// A candidate is valid for one particular transition, even if the two
/// occurrences refer to the same track (or Repeat One selects itself).
#[derive(Clone, PartialEq, Eq)]
struct SuccessorFence {
    context: Context,
    ticket: Uuid,
    playback_id: Uuid,
    queue_id: Uuid,
    revision: u64,
    from: usize,
    to: usize,
    track_id: Uuid,
}

impl SuccessorFence {
    fn for_session(session: &Session) -> Option<Self> {
        let from = session.queue.position?;
        let to = navigation_candidate(
            session.queue.tracks.len(),
            Some(from),
            session.queue.repeat,
            true,
            session.queue.repeat == RepeatMode::Track,
            0,
        )?;
        Some(Self {
            context: session.context.clone(),
            ticket: session.playback_ticket,
            playback_id: session.playback_id?,
            queue_id: session.queue.id,
            revision: session.queue.revision,
            from,
            to,
            track_id: *session.queue.tracks.get(to)?,
        })
    }

    fn matches(&self, session: &Session) -> bool {
        Self::for_session(session).as_ref() == Some(self)
    }
}

struct PreparedSuccessor {
    track: vault_domain::Track,
    decoder: vault_media::PreparedPlayback,
}

pub(super) struct StagedSuccessor {
    fence: SuccessorFence,
    cancel: CancellationToken,
    prepared: Option<PreparedSuccessor>,
    armed: Option<ArmedSuccessor>,
    projection_cursor: Option<String>,
}

struct ArmedSuccessor {
    track: vault_domain::Track,
    transition: vault_media::GaplessTransition,
}

pub(super) struct AdoptedSuccessor {
    track: vault_domain::Track,
}

impl Drop for StagedSuccessor {
    fn drop(&mut self) {
        if let Some(armed) = &self.armed {
            armed.transition.cancel();
        }
        self.cancel.cancel();
    }
}

impl Session {
    pub(super) fn staged_projection_changed(&self, cursor: Option<&str>) -> bool {
        self.staged_successor
            .as_ref()
            .is_some_and(|slot| cursor.is_none() || slot.projection_cursor.as_deref() != cursor)
    }

    /// The session lock serializes all queue mutations with this decision.
    /// Cancellation and the audio boundary compete for the same CAS: when
    /// the mixer wins, the new occurrence becomes authoritative first.
    pub(super) fn settle_staged_successor(
        &mut self,
        cancel_pending: bool,
    ) -> Option<AdoptedSuccessor> {
        let slot = self.staged_successor.as_ref()?;
        if cancel_pending && let Some(armed) = &slot.armed {
            armed.transition.cancel();
        }
        if !slot
            .armed
            .as_ref()
            .is_some_and(|armed| armed.transition.is_adopted())
        {
            if cancel_pending
                || slot
                    .armed
                    .as_ref()
                    .is_some_and(|armed| armed.transition.is_cancelled())
            {
                self.staged_successor = None;
            }
            return None;
        }
        let mut slot = self.staged_successor.take()?;
        let armed = slot.armed.take()?;
        if !slot.fence.matches(self) {
            // Defensive fail-closed: a missed mutation hook must never
            // publish or continue playing a stale queue occurrence.
            if let Some(engine) = &self.playback {
                let _ = engine.stop();
            }
            self.invalidate_playback();
            return None;
        }
        self.queue.position = Some(slot.fence.to);
        self.queue.reset_progress();
        self.queue.revision = self.queue.revision.wrapping_add(1);
        self.queue.checkpoint(&self.lease);
        self.playback_cancel.cancel();
        self.playback_cancel = CancellationToken::new();
        self.playback_ticket = Uuid::new_v4();
        self.playback_id = Some(armed.transition.playback_id());
        self.restore_pending = false;
        self.checkpoint_playback_progress();
        Some(AdoptedSuccessor { track: armed.track })
    }
}

/// Speculation is limited to a verified complete local file. Never compete
/// with current playback for Telegram transport or open another audio device.
fn prepare_cached_successor(
    track: vault_domain::Track,
    cache: &vault_media::CacheManager,
    cancel: &CancellationToken,
) -> Option<PreparedSuccessor> {
    let mut sources: Vec<_> = track.sources.values().collect();
    if let Some(index) = sources
        .iter()
        .position(|source| Some(source.source_id) == track.preferred_source_id)
    {
        let preferred = sources.remove(index);
        sources.insert(0, preferred);
    }
    for source in sources {
        if cancel.is_cancelled() {
            return None;
        }
        let Ok(Some(lease)) =
            cache.acquire_for_playback(&media_cache_key(track.track_id, source.source_id))
        else {
            continue;
        };
        if source
            .sha256
            .as_ref()
            .is_some_and(|sha| !sha.eq_ignore_ascii_case(&lease.entry.sha256))
            || source
                .size_bytes
                .is_some_and(|size| size != lease.entry.size_bytes)
        {
            continue;
        }
        if cancel.is_cancelled() {
            return None;
        }
        let metadata = vault_media::PlaybackMetadata {
            track_id: track.track_id,
            title: track.metadata.title.clone(),
            performer: track.metadata.performer.clone(),
            duration_ms: track.metadata.duration_ms,
        };
        if let Ok(decoder) = vault_media::PreparedPlayback::start(
            metadata,
            vault_media::PlaybackInput::Cached(lease),
            0,
        ) {
            return Some(PreparedSuccessor { track, decoder });
        }
    }
    None
}

#[derive(Debug, Clone, Serialize, Deserialize, schemars::JsonSchema)]
pub struct QueueInfo {
    pub queue_id: Uuid,
    pub total: usize,
    pub position: Option<usize>,
    pub current_track_id: Option<Uuid>,
    pub revision: u64,
    pub repeat: RepeatMode,
    pub shuffle: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize, schemars::JsonSchema)]
pub struct QueuePage {
    pub info: QueueInfo,
    pub offset: u32,
    pub track_ids: Vec<Uuid>,
}
impl Queue {
    pub(super) fn info(&self) -> QueueInfo {
        QueueInfo {
            queue_id: self.id,
            revision: self.revision,
            repeat: self.repeat,
            shuffle: self.shuffle,
            total: self.tracks.len(),
            position: self.position,
            current_track_id: self.position.and_then(|i| self.tracks.get(i)).copied(),
        }
    }
}
#[derive(Default, Clone, Copy, Serialize, Deserialize)]
#[serde(default)]
struct PlaybackPreferences {
    repeat: RepeatMode,
    shuffle: bool,
    crossfade_ms: u32,
    normalization: bool,
}
#[derive(Serialize, Deserialize)]
struct QueueCheckpoint {
    tracks: Vec<Uuid>,
    order: Vec<usize>,
    position: Option<usize>,
    #[serde(default)]
    preferences: Option<PlaybackPreferences>,
    #[serde(default)]
    resume_token: Uuid,
}
struct QueueSave {
    checkpoint: QueueCheckpointSnapshot,
    preferences: PlaybackPreferences,
}
struct QueueCheckpointSnapshot {
    tracks: Arc<Vec<Uuid>>,
    order: Arc<Vec<usize>>,
    position: Option<usize>,
    resume_token: Uuid,
}
#[derive(Serialize)]
struct QueueCheckpointRef<'a> {
    tracks: &'a [Uuid],
    order: &'a [usize],
    position: Option<usize>,
    preferences: PlaybackPreferences,
    resume_token: Uuid,
}

#[derive(Clone, Copy, Serialize, Deserialize)]
struct PlaybackProgress {
    token: Uuid,
    track_id: Option<Uuid>,
    position_ms: u64,
    duration_ms: u64,
    volume: f32,
}
impl Default for PlaybackProgress {
    fn default() -> Self {
        Self {
            token: Uuid::nil(),
            track_id: None,
            position_ms: 0,
            duration_ms: 0,
            volume: 1.0,
        }
    }
}
#[derive(Default)]
struct PendingSave {
    queue: Option<QueueSave>,
    progress: Option<PlaybackProgress>,
}

/// One bounded, independently owned disk writer per active profile. The queue
/// publisher only replaces the latest snapshot and sends a one-slot wakeup.
/// Disk serialization, fsync, and rename never run under the session mutex.
struct QueuePersistence {
    pending: Arc<std::sync::Mutex<PendingSave>>,
    notify: Option<std::sync::mpsc::SyncSender<()>>,
    worker: Option<std::thread::JoinHandle<Result<(), ApiError>>>,
}

impl QueuePersistence {
    fn start(directory: std::path::PathBuf) -> Result<Self, ApiError> {
        let pending = Arc::new(std::sync::Mutex::new(PendingSave::default()));
        let shared = pending.clone();
        let (sender, receiver) = std::sync::mpsc::sync_channel::<()>(1);
        let worker = std::thread::Builder::new()
            .name("kiyora-queue-checkpoint".to_string())
            .spawn(move || {
                let mut last_error = None;
                while receiver.recv().is_ok() {
                    // Merge a rapid burst of Next/Previous or queue edits.
                    // A closing profile needs its final snapshot immediately,
                    // so interrupt the debounce when its sender disconnects.
                    let deadline =
                        std::time::Instant::now() + std::time::Duration::from_millis(120);
                    loop {
                        let remaining =
                            deadline.saturating_duration_since(std::time::Instant::now());
                        if remaining.is_zero() || receiver.recv_timeout(remaining).is_err() {
                            break;
                        }
                    }
                    let save = std::mem::take(
                        &mut *shared
                            .lock()
                            .map_err(|_| ApiError::new(ErrorCode::Internal))?,
                    );
                    if save.queue.is_none() && save.progress.is_none() {
                        continue;
                    }
                    if let Err(error) = persist_pending(&directory, save) {
                        last_error = Some(error);
                        tracing::warn!("could not checkpoint playback state");
                    } else {
                        last_error = None;
                    }
                }
                // A shutdown may race a producer that had just replaced the
                // pending snapshot. Persist it before acknowledging close.
                let save = std::mem::take(
                    &mut *shared
                        .lock()
                        .map_err(|_| ApiError::new(ErrorCode::Internal))?,
                );
                if save.queue.is_some() || save.progress.is_some() {
                    persist_pending(&directory, save)?;
                    last_error = None;
                }
                last_error.map_or(Ok(()), Err)
            })?;
        Ok(Self {
            pending,
            notify: Some(sender),
            worker: Some(worker),
        })
    }

    fn publish(&self, save: QueueSave) -> Result<(), ApiError> {
        self.pending
            .lock()
            .map_err(|_| ApiError::new(ErrorCode::Internal))?
            .queue = Some(save);
        self.wake()
    }
    fn publish_progress(&self, progress: PlaybackProgress) -> Result<(), ApiError> {
        self.pending
            .lock()
            .map_err(|_| ApiError::new(ErrorCode::Internal))?
            .progress = Some(progress);
        self.wake()
    }
    fn wake(&self) -> Result<(), ApiError> {
        if let Some(sender) = &self.notify {
            match sender.try_send(()) {
                Ok(()) | Err(std::sync::mpsc::TrySendError::Full(())) => Ok(()),
                Err(std::sync::mpsc::TrySendError::Disconnected(())) => {
                    Err(ApiError::new(ErrorCode::Closed))
                }
            }
        } else {
            Err(ApiError::new(ErrorCode::Closed))
        }
    }

    fn finish(mut self) -> Result<(), ApiError> {
        self.notify.take();
        self.worker
            .take()
            .ok_or_else(|| ApiError::new(ErrorCode::Closed))?
            .join()
            .map_err(|_| ApiError::new(ErrorCode::Internal))?
    }
}

fn persist_pending(directory: &std::path::Path, save: PendingSave) -> Result<(), ApiError> {
    if let Some(queue) = save.queue {
        persist_queue_save(directory, &queue)?;
    }
    if let Some(progress) = save.progress {
        persist_local_directory(directory, "playback-progress.v1.json", &progress)?;
    }
    Ok(())
}

fn persist_queue_save(directory: &std::path::Path, save: &QueueSave) -> Result<(), ApiError> {
    persist_local_directory(
        directory,
        "playback-queue.v1.json",
        &QueueCheckpointRef {
            tracks: save.checkpoint.tracks.as_slice(),
            order: save.checkpoint.order.as_slice(),
            position: save.checkpoint.position,
            preferences: save.preferences,
            resume_token: save.checkpoint.resume_token,
        },
    )?;
    persist_local_directory(directory, "playback-preferences.v1.json", &save.preferences)
}

fn persist_local_directory(
    directory: &std::path::Path,
    name: &str,
    value: &impl Serialize,
) -> Result<(), ApiError> {
    use std::io::Write;
    let mut file = tempfile::NamedTempFile::new_in(directory)?;
    {
        // Serde emits many tiny writes for large UUID arrays. Buffer them
        // before the atomic checkpoint's single file sync.
        let mut buffered = std::io::BufWriter::with_capacity(64 * 1024, &mut file);
        serde_json::to_writer(&mut buffered, value)
            .map_err(|_| ApiError::new(ErrorCode::Internal))?;
        buffered.flush()?;
    }
    file.as_file().sync_all()?;
    file.persist(directory.join(name))
        .map_err(|e| ApiError::from(e.error))?;
    #[cfg(unix)]
    std::fs::File::open(directory)?.sync_all()?;
    Ok(())
}
#[cfg(test)]
fn persist_local(lease: &ProfileLease, name: &str, value: &impl Serialize) -> Result<(), ApiError> {
    persist_local_directory(lease.directory(), name, value)
}
#[cfg(test)]
impl PlaybackPreferences {
    fn save(&self, lease: &ProfileLease) -> Result<(), ApiError> {
        persist_local(lease, "playback-preferences.v1.json", self)
    }
}
impl Queue {
    #[cfg(test)]
    fn save_checkpoint(&self, lease: &ProfileLease) -> Result<(), ApiError> {
        persist_local(
            lease,
            "playback-queue.v1.json",
            &QueueCheckpoint {
                tracks: self.tracks.as_ref().clone(),
                order: self.order.as_ref().clone(),
                position: self.position,
                preferences: None,
                resume_token: self.resume_token,
            },
        )
    }
    pub(super) fn checkpoint(&self, lease: &ProfileLease) {
        let snapshot = QueueSave {
            checkpoint: QueueCheckpointSnapshot {
                tracks: self.tracks.clone(),
                order: self.order.clone(),
                position: self.position,
                resume_token: self.resume_token,
            },
            preferences: PlaybackPreferences {
                repeat: self.repeat,
                shuffle: self.shuffle,
                crossfade_ms: self.crossfade_ms,
                normalization: self.normalization,
            },
        };
        if let Some(writer) = &self.persistence {
            if writer.publish(snapshot).is_err() {
                tracing::warn!("could not schedule playback checkpoint");
            }
        } else {
            let _ = lease;
            tracing::warn!("playback checkpoint writer unavailable");
        }
    }

    pub(super) fn volume(&self) -> f32 {
        self.progress.volume
    }
    pub(super) fn audio_effects(&self) -> (u32, bool) {
        (self.crossfade_ms, self.normalization)
    }
    pub(super) fn set_audio_effects(&mut self, crossfade_ms: u32, normalization: bool) {
        self.crossfade_ms = crossfade_ms;
        self.normalization = normalization;
    }
    pub(super) fn set_volume(&mut self, volume: f32) {
        self.progress.volume = volume;
        self.publish_progress();
    }
    pub(super) fn resume_position(&self) -> (u64, u64) {
        if self.progress.token == self.resume_token
            && self.progress.track_id == self.info().current_track_id
        {
            (self.progress.position_ms, self.progress.duration_ms)
        } else {
            (0, 0)
        }
    }
    pub(super) fn reset_progress(&mut self) {
        self.resume_token = Uuid::new_v4();
        self.progress.token = self.resume_token;
        self.progress.track_id = self.info().current_track_id;
        self.progress.position_ms = 0;
        self.progress.duration_ms = 0;
        self.publish_progress();
    }
    pub(super) fn record_progress(&mut self, position_ms: u64, duration_ms: u64) {
        self.progress.token = self.resume_token;
        self.progress.track_id = self.info().current_track_id;
        self.progress.duration_ms = duration_ms;
        self.progress.position_ms = if duration_ms == 0 {
            position_ms.min(86_400_000)
        } else {
            position_ms.min(duration_ms)
        };
        self.publish_progress();
    }
    fn publish_progress(&self) {
        if let Some(writer) = &self.persistence
            && writer.publish_progress(self.progress).is_err()
        {
            tracing::warn!("could not schedule playback progress");
        }
    }

    pub(super) async fn finish_checkpoint(&mut self) -> Result<(), ApiError> {
        if let Some(writer) = self.persistence.take() {
            tokio::task::spawn_blocking(move || writer.finish())
                .await
                .map_err(|_| ApiError::new(ErrorCode::Internal))??;
        }
        Ok(())
    }
    pub(super) fn load_preferences(lease: &ProfileLease) -> Self {
        let path = lease.directory().join("playback-preferences.v1.json");
        // Optional preferences must never prevent opening a valid library.
        let preferences = std::fs::symlink_metadata(&path)
            .ok()
            .filter(|m| m.is_file() && !m.file_type().is_symlink() && m.len() <= 4096)
            .and_then(|_| std::fs::read(path).ok())
            .and_then(|bytes| serde_json::from_slice::<PlaybackPreferences>(&bytes).ok())
            .unwrap_or_default();
        let mut queue = Self {
            id: Uuid::new_v4(),
            repeat: preferences.repeat,
            shuffle: preferences.shuffle,
            crossfade_ms: preferences.crossfade_ms.min(5000),
            normalization: preferences.normalization,
            ..Self::default()
        };
        let path = lease.directory().join("playback-queue.v1.json");
        let checkpoint = std::fs::symlink_metadata(&path)
            .ok()
            .filter(|m| m.is_file() && !m.file_type().is_symlink() && m.len() <= 8 * 1024 * 1024)
            .and_then(|_| std::fs::read(path).ok())
            .and_then(|bytes| serde_json::from_slice::<QueueCheckpoint>(&bytes).ok());
        if let Some(saved) = checkpoint {
            let count = saved.tracks.len();
            let valid_position = saved.position.is_none_or(|p| p < count);
            if count <= 100_000
                && valid_position
                && saved.order.len() == count
                && valid_occurrence_ranks(&saved.order)
            {
                if let Some(preferences) = saved.preferences {
                    queue.repeat = preferences.repeat;
                    queue.shuffle = preferences.shuffle;
                    queue.crossfade_ms = preferences.crossfade_ms.min(5000);
                    queue.normalization = preferences.normalization;
                }
                queue.tracks = Arc::new(saved.tracks);
                queue.order = Arc::new(saved.order);
                queue.position = saved.position;
                queue.resume_token = saved.resume_token;
            }
        }
        let path = lease.directory().join("playback-progress.v1.json");
        if let Some(progress) = std::fs::symlink_metadata(&path)
            .ok()
            .filter(|m| m.is_file() && !m.file_type().is_symlink() && m.len() <= 4096)
            .and_then(|_| std::fs::read(path).ok())
            .and_then(|bytes| serde_json::from_slice::<PlaybackProgress>(&bytes).ok())
        {
            if progress.volume.is_finite() && (0.0..=1.0).contains(&progress.volume) {
                queue.progress.volume = progress.volume;
            }
            if !queue.resume_token.is_nil()
                && progress.token == queue.resume_token
                && progress.track_id == queue.info().current_track_id
                && progress.position_ms <= 86_400_000
                && (progress.duration_ms == 0 || progress.position_ms <= progress.duration_ms)
            {
                let volume = queue.progress.volume;
                queue.progress = progress;
                queue.progress.volume = volume;
            }
        }
        if queue.resume_token.is_nil() {
            queue.resume_token = Uuid::new_v4();
        }
        queue.persistence = match QueuePersistence::start(lease.directory().to_path_buf()) {
            Ok(writer) => Some(writer),
            Err(error) => {
                tracing::warn!(?error, "could not start playback queue writer");
                None
            }
        };
        queue
    }
}
impl Backend {
    pub(super) fn reconcile_staged_successor(&self, session: &mut Session, cancel_pending: bool) {
        if let Some(adopted) = session.settle_staged_successor(cancel_pending) {
            self.events
                .emit(&session.context, EventData::Queue(session.queue.info()));
            self.publish_playback_artwork(
                session.context.session_id,
                adopted.track.track_id,
                session.playback_ticket,
                &session.playback_cancel,
                adopted.track.metadata.artwork.is_some(),
            );
            if !cancel_pending {
                self.stage_successor(session);
            }
        }
    }

    /// Called with the session lock held, but only snapshots and schedules work.
    /// Cache verification and decoder startup run outside the lock. Replacing
    /// the slot cancels old speculative work without delaying transport calls.
    pub(super) fn stage_successor(&self, session: &mut Session) {
        self.reconcile_staged_successor(session, true);
        let Some(fence) = SuccessorFence::for_session(session) else {
            return;
        };
        let Some(reader) = session.reader.clone() else {
            return;
        };
        let cancel = session.playback_cancel.child_token();
        let cache = session.cache.clone();
        let worker = session.successor_worker.clone();
        let seek_revision = session
            .playback
            .as_ref()
            .and_then(|engine| engine.progress())
            .filter(|sample| sample.playback_id == fence.playback_id)
            .map_or(0, |sample| sample.seek_revision);
        let weak_session = Arc::downgrade(&self.session);
        session.staged_successor = Some(StagedSuccessor {
            fence: fence.clone(),
            cancel: cancel.clone(),
            prepared: None,
            armed: None,
            projection_cursor: None,
        });
        tokio::spawn(async move {
            let _permit = tokio::select! {
                biased;
                _ = cancel.cancelled() => return,
                permit = worker.acquire_owned() => match permit { Ok(permit) => permit, Err(_) => return },
            };
            let mut prepared = if let Ok(Some(track)) = reader.track(fence.track_id).await
                && !cancel.is_cancelled()
            {
                let token = cancel.clone();
                tokio::task::spawn_blocking(move || prepare_cached_successor(track, &cache, &token))
                    .await
                    .ok()
                    .flatten()
            } else {
                None
            };
            let mut projection_cursor = None;
            if let Some(candidate) = &prepared {
                // A ready decoder is required at arming time. Never wait
                // under the session lock or compete with current network IO.
                let ready = tokio::select! {
                    biased;
                    _ = cancel.cancelled() => return,
                    ready = tokio::time::timeout(std::time::Duration::from_secs(3), async {
                        loop {
                            if candidate.decoder.is_ready() { break true; }
                            if candidate.decoder.failure().is_some() { break false; }
                            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
                        }
                    }) => ready.unwrap_or(false),
                };
                if ready {
                    let before = reader.cursor().await.ok();
                    let current = reader.track(fence.track_id).await.ok().flatten();
                    let after = reader.cursor().await.ok();
                    if current.as_ref() != Some(&candidate.track) {
                        prepared = None;
                    } else if before.is_some() && before == after {
                        projection_cursor = after.map(|cursor| cursor.to_string());
                    }
                }
            }
            if cancel.is_cancelled() {
                return;
            }
            let Some(session) = weak_session.upgrade() else {
                return;
            };
            let mut guard = tokio::select! {
                biased;
                _ = cancel.cancelled() => return,
                guard = session.lock() => guard,
            };
            let Some(session) = guard.as_mut().filter(|s| fence.matches(s)) else {
                return;
            };
            if let Some(slot) = session.staged_successor.as_mut().filter(|slot| {
                slot.fence == fence && !slot.cancel.is_cancelled() && !cancel.is_cancelled()
            }) {
                slot.projection_cursor = projection_cursor;
                match (prepared, session.playback.as_ref()) {
                    (Some(PreparedSuccessor { track, decoder }), Some(engine))
                        if slot.projection_cursor.is_some() =>
                    {
                        match engine.arm_successor(fence.playback_id, seek_revision, decoder) {
                            Ok(transition) => {
                                slot.armed = Some(ArmedSuccessor { track, transition })
                            }
                            Err(decoder) => {
                                slot.prepared = Some(PreparedSuccessor { track, decoder })
                            }
                        }
                    }
                    (prepared, _) => slot.prepared = prepared,
                }
            }
        });
    }

    pub(super) async fn queue_replacement_fence(
        &self,
        session_id: Uuid,
    ) -> Result<QueueReplacementFence, ApiError> {
        let mut guard = self.session.lock().await;
        let session = guard
            .as_mut()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(session, session_id)?;
        self.reconcile_staged_successor(session, false);
        Ok(QueueReplacementFence {
            ticket: session.playback_ticket,
            queue_id: session.queue.id,
            revision: session.queue.revision,
        })
    }

    pub async fn queue_library(
        &self,
        session_id: Uuid,
        query: Option<String>,
        downloaded_only: bool,
        sort: vault_db::TrackSort,
        selected: Option<Uuid>,
        autoplay: bool,
    ) -> Result<QueueInfo, ApiError> {
        let expected = self.queue_replacement_fence(session_id).await?;
        let reader = self.local_reader(session_id).await?;
        let keys = if downloaded_only {
            let cache = {
                let guard = self.session.lock().await;
                let session = guard
                    .as_ref()
                    .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
                check_session(session, session_id)?;
                session.cache.clone()
            };
            Some(
                tokio::task::spawn_blocking(move || cache.complete_keys())
                    .await
                    .map_err(|_| ApiError::new(ErrorCode::Internal))??,
            )
        } else {
            None
        };
        let tracks = reader.filtered_library_ids(query, keys, sort).await?;
        self.queue_context_ids(session_id, tracks, selected, autoplay, expected)
            .await
    }

    pub async fn queue_catalog(
        &self,
        session_id: Uuid,
        album: Option<String>,
        artist: String,
        selected: Option<Uuid>,
        autoplay: bool,
    ) -> Result<QueueInfo, ApiError> {
        let expected = self.queue_replacement_fence(session_id).await?;
        let tracks = self
            .local_reader(session_id)
            .await?
            .catalog_track_ids(album, artist)
            .await?;
        self.queue_context_ids(session_id, tracks, selected, autoplay, expected)
            .await
    }

    pub async fn queue_favorites(
        &self,
        session_id: Uuid,
        set_name: String,
        selected: Option<Uuid>,
        autoplay: bool,
    ) -> Result<QueueInfo, ApiError> {
        let expected = self.queue_replacement_fence(session_id).await?;
        let tracks = self
            .local_reader(session_id)
            .await?
            .favorite_track_ids(set_name)
            .await?;
        self.queue_context_ids(session_id, tracks, selected, autoplay, expected)
            .await
    }

    /// Build the playback order from the complete local listening history,
    /// rather than the handful of recent cards rendered on Home. Deleted
    /// tracks are skipped while preserving the recency of live entries.
    pub async fn queue_listening_history(
        &self,
        session_id: Uuid,
        selected: Option<Uuid>,
        autoplay: bool,
    ) -> Result<QueueInfo, ApiError> {
        let expected = self.queue_replacement_fence(session_id).await?;
        let reader = self.local_reader(session_id).await?;
        let history = reader.listening_history().await?;
        let mut tracks = history
            .into_iter()
            .map(|entry| entry.track_id)
            .collect::<Vec<_>>();
        let existing = reader.existing_track_ids(unique_track_ids(&tracks)).await?;
        tracks.retain(|track| existing.contains(track));
        self.queue_context_ids(session_id, tracks, selected, autoplay, expected)
            .await
    }

    async fn queue_context_ids(
        &self,
        session_id: Uuid,
        tracks: Vec<Uuid>,
        selected: Option<Uuid>,
        autoplay: bool,
        expected: QueueReplacementFence,
    ) -> Result<QueueInfo, ApiError> {
        if tracks.is_empty() || tracks.len() > 100_000 {
            return Err(ApiError::new(ErrorCode::InvalidInput));
        }
        let position = match selected {
            Some(id) => tracks
                .iter()
                .position(|track| *track == id)
                .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?,
            None => 0,
        };
        // All callers of this private path obtain IDs from a live-track SQL
        // snapshot (history explicitly intersects it with current membership).
        // A second full membership query adds no durable guarantee: deletion
        // can race either read, and navigation already skips deleted tracks.
        let (info, pending) = self
            .install_queue_snapshot(session_id, tracks, position as u32, autoplay, expected)
            .await?;
        if let Some(pending) = pending {
            self.play_queue_item(session_id, pending).await?;
        }
        Ok(info)
    }

    /// Capture an immutable order. Remote playlist edits do not reorder this
    /// queue; deleted tracks are skipped when navigation selects the next item.
    pub async fn set_queue(
        &self,
        session_id: Uuid,
        tracks: Vec<Uuid>,
        position: u32,
        autoplay: bool,
    ) -> Result<QueueInfo, ApiError> {
        let expected = self.queue_replacement_fence(session_id).await?;
        self.set_queue_fenced(session_id, tracks, position, autoplay, expected)
            .await
    }

    async fn set_queue_fenced(
        &self,
        session_id: Uuid,
        tracks: Vec<Uuid>,
        position: u32,
        autoplay: bool,
        expected: QueueReplacementFence,
    ) -> Result<QueueInfo, ApiError> {
        let (info, pending) = self
            .replace_queue(session_id, tracks, position, autoplay, expected)
            .await?;
        if let Some(pending) = pending {
            self.play_queue_item(session_id, pending).await?;
        }
        Ok(info)
    }

    pub(super) async fn replace_queue(
        &self,
        session_id: Uuid,
        tracks: Vec<Uuid>,
        position: u32,
        autoplay: bool,
        expected: QueueReplacementFence,
    ) -> Result<(QueueInfo, Option<PendingPlayback>), ApiError> {
        if tracks.len() > 100_000
            || (tracks.is_empty() && position != 0)
            || (!tracks.is_empty() && position as usize >= tracks.len())
        {
            return Err(ApiError::new(ErrorCode::InvalidInput));
        }
        let unique = unique_track_ids(&tracks);
        let unique_count = unique.len();
        let existing = self
            .local_reader(session_id)
            .await?
            .existing_track_ids(unique)
            .await?;
        if existing.len() != unique_count {
            return Err(ApiError::new(ErrorCode::InvalidInput));
        }
        self.install_queue_snapshot(session_id, tracks, position, autoplay, expected)
            .await
    }

    /// Install a validated immutable snapshot, still fenced against any
    /// intervening playback command, queue edit, or profile change.
    async fn install_queue_snapshot(
        &self,
        session_id: Uuid,
        tracks: Vec<Uuid>,
        position: u32,
        autoplay: bool,
        expected: QueueReplacementFence,
    ) -> Result<(QueueInfo, Option<PendingPlayback>), ApiError> {
        debug_assert!(tracks.len() <= 100_000);
        debug_assert!(if tracks.is_empty() {
            position == 0
        } else {
            (position as usize) < tracks.len()
        });
        let (info, context, pending) = {
            let mut guard = self.session.lock().await;
            let s = guard
                .as_mut()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(s, session_id)?;
            self.reconcile_staged_successor(s, true);
            s.check_playback_generation(expected.ticket)?;
            if s.queue.id != expected.queue_id || s.queue.revision != expected.revision {
                return Err(ApiError::new(ErrorCode::Conflict));
            }
            s.invalidate_playback();
            if let Some(playback) = &s.playback {
                playback.stop()?;
            }
            let (repeat, shuffle) = (s.queue.repeat, s.queue.shuffle);
            let volume = s.queue.volume();
            let persistence = s.queue.persistence.take();
            s.queue = Queue {
                id: Uuid::new_v4(),
                position: (!tracks.is_empty()).then_some(position as usize),
                order: Arc::new((0..tracks.len()).collect()),
                tracks: Arc::new(tracks),
                repeat,
                progress: PlaybackProgress {
                    volume,
                    ..PlaybackProgress::default()
                },
                persistence,
                ..Queue::default()
            };
            if shuffle && !s.queue.tracks.is_empty() {
                // A newly selected occurrence has no playback history yet.
                // Move it to the front before shuffling all other occurrences.
                let selected = position as usize;
                // Everything after the selected occurrence will be shuffled,
                // so swapping it into place avoids shifting the whole prefix.
                Arc::make_mut(&mut s.queue.tracks).swap(0, selected);
                Arc::make_mut(&mut s.queue.order).swap(0, selected);
                s.queue.position = Some(0);
            }
            if shuffle {
                s.queue.edit(QueueAction::Shuffle { enabled: true })?;
            }
            s.queue.reset_progress();
            s.queue.checkpoint(&s.lease);
            let pending = if autoplay {
                s.reserve_queue_item()
            } else {
                None
            };
            (s.queue.info(), s.context.clone(), pending)
        };
        self.events.emit(&context, EventData::Queue(info.clone()));
        Ok((info, pending))
    }
    pub async fn queue_playlist(
        &self,
        session_id: Uuid,
        playlist_id: Uuid,
        position: u32,
        autoplay: bool,
    ) -> Result<QueueInfo, ApiError> {
        let expected = self.queue_replacement_fence(session_id).await?;
        let tracks = self
            .local_reader(session_id)
            .await?
            .playlist_track_ids(playlist_id)
            .await?
            .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?;
        self.set_queue_fenced(session_id, tracks, position, autoplay, expected)
            .await
    }
    pub async fn playback_queue(
        &self,
        session_id: Uuid,
        offset: u32,
        limit: u32,
    ) -> Result<QueuePage, ApiError> {
        let mut guard = self.session.lock().await;
        let s = guard
            .as_mut()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(s, session_id)?;
        self.reconcile_staged_successor(s, false);
        Ok(QueuePage {
            info: s.queue.info(),
            offset,
            track_ids: s
                .queue
                .tracks
                .iter()
                .skip(offset as usize)
                .take(limit.clamp(1, 500) as usize)
                .copied()
                .collect(),
        })
    }
    pub(super) fn play_queue_item(
        &self,
        session_id: Uuid,
        pending: PendingPlayback,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<(), ApiError>> + Send + '_>>
    {
        // A track may have been deleted since the queue snapshot was created,
        // or every Telegram source for it may have permanently disappeared.
        // Skip those occurrences while keeping the queue/history intact. In
        // particular, don't retry 100,000 duplicate occurrences of one dead
        // media source or spin forever when Repeat::Queue is active.
        Box::pin(async move {
            let mut pending = pending;
            let mut unavailable = std::collections::BTreeSet::new();
            loop {
                let track_id = pending.track_id;
                let ticket = pending.ticket;
                match self.try_play_queue_item(session_id, pending).await {
                    Ok(()) => return Ok(()),
                    Err(error) if error.code == ErrorCode::MediaSourceMissing => {
                        unavailable.insert(track_id);
                        let (_, next) = self
                            .reserve_advance_queue_excluding(
                                session_id,
                                true,
                                None,
                                Some(ticket),
                                &unavailable,
                            )
                            .await?;
                        let Some(next) = next else {
                            return Ok(());
                        };
                        pending = next;
                    }
                    // MediaUnavailable often means a temporary loss of network
                    // or authorization. Keep the current track for a retry.
                    Err(error) => return Err(error),
                }
            }
        })
    }

    fn try_play_queue_item(
        &self,
        session_id: Uuid,
        pending: PendingPlayback,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<(), ApiError>> + Send + '_>>
    {
        // The native observer can start another item without recursively
        // embedding its own future type in the playback engine initialization.
        Box::pin(async move {
            let PendingPlayback {
                track_id,
                ticket,
                cancel,
            } = pending;
            let (reader, cache) = {
                let guard = self.session.lock().await;
                let s = guard
                    .as_ref()
                    .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
                check_session(s, session_id)?;
                s.check_playback_generation(ticket)?;
                (
                    s.reader
                        .clone()
                        .ok_or_else(|| ApiError::new(ErrorCode::NoVault))?,
                    s.cache.clone(),
                )
            };
            let track = reader
                .track(track_id)
                .await?
                .ok_or_else(|| ApiError::new(ErrorCode::MediaSourceMissing))?;
            let mut sources = track.sources.keys().copied().collect::<Vec<_>>();
            if let Some(preferred) = track.preferred_source_id
                && let Some(index) = sources.iter().position(|id| *id == preferred)
            {
                sources.remove(index);
                sources.insert(0, preferred);
            }
            // Prefer any complete local copy before trying the network, then try
            // alternate registered sources when a message is unavailable.
            sources = tokio::task::spawn_blocking(move || -> Result<_, ApiError> {
                let mut cached = Vec::new();
                let mut remote = Vec::new();
                for id in sources {
                    if cache
                        .acquire_for_playback(&media_cache_key(track_id, id))?
                        .is_some()
                    {
                        cached.push(id);
                    } else {
                        remote.push(id);
                    }
                }
                cached.extend(remote);
                Ok(cached)
            })
            .await
            .map_err(|_| ApiError::new(ErrorCode::Internal))??;
            let mut last = ApiError::new(ErrorCode::MediaSourceMissing);
            for source in sources {
                match self
                    .play_track_inner(session_id, track_id, source, ticket, &cancel)
                    .await
                {
                    Ok(()) => return Ok(()),
                    Err(error)
                        if matches!(
                            error.code,
                            ErrorCode::MediaSourceMissing | ErrorCode::MediaUnavailable
                        ) =>
                    {
                        last = error
                    }
                    Err(error) => return Err(error),
                }
            }
            Err(last)
        })
    }
    // Explicit future type breaks the watcher -> advance -> player -> watcher
    // construction cycle while preserving Send on the background observer.
    pub(super) fn advance_queue(
        &self,
        session_id: Uuid,
        forward: bool,
        ended: Option<Uuid>,
        expected_generation: Option<Uuid>,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<QueueInfo, ApiError>> + Send + '_>>
    {
        Box::pin(async move {
            let (info, pending) = self
                .reserve_advance_queue(session_id, forward, ended, expected_generation)
                .await?;
            if let Some(pending) = pending {
                self.play_queue_item(session_id, pending).await?;
            }
            Ok(info)
        })
    }

    pub(super) async fn reserve_advance_queue(
        &self,
        session_id: Uuid,
        forward: bool,
        ended: Option<Uuid>,
        expected_generation: Option<Uuid>,
    ) -> Result<(QueueInfo, Option<PendingPlayback>), ApiError> {
        self.reserve_advance_queue_excluding(
            session_id,
            forward,
            ended,
            expected_generation,
            &std::collections::BTreeSet::new(),
        )
        .await
    }

    async fn reserve_advance_queue_excluding(
        &self,
        session_id: Uuid,
        forward: bool,
        ended: Option<Uuid>,
        expected_generation: Option<Uuid>,
        unavailable: &std::collections::BTreeSet<Uuid>,
    ) -> Result<(QueueInfo, Option<PendingPlayback>), ApiError> {
        let expected = match expected_generation {
            Some(generation) => generation,
            None => self.playback_generation(session_id).await?,
        };
        let (reader, queued_tracks, position, repeat, queue_id, queue_revision, staged) = {
            let mut guard = self.session.lock().await;
            let s = guard
                .as_mut()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(s, session_id)?;
            self.reconcile_staged_successor(s, ended.is_none());
            (
                s.reader
                    .clone()
                    .ok_or_else(|| ApiError::new(ErrorCode::NoVault))?,
                s.queue.tracks.clone(),
                s.queue.position,
                s.queue.repeat,
                s.queue.id,
                s.queue.revision,
                s.staged_successor.as_ref().and_then(|slot| {
                    let prepared = slot.prepared.as_ref()?;
                    (forward
                        && ended == Some(slot.fence.playback_id)
                        && slot.fence.matches(s)
                        && !slot.cancel.is_cancelled()
                        && prepared.decoder.is_ready())
                    .then(|| (slot.fence.clone(), prepared.track.clone()))
                }),
            )
        };
        // Most Next/Previous actions inspect one or two live tracks. Query
        // their membership in small indexed batches rather than cloning and
        // checking an entire 100,000-entry queue on every navigation.
        let count = queued_tracks.len();
        let extra =
            usize::from(ended.is_some() && repeat == RepeatMode::Track && position.is_some());
        let mut next = None;
        for start in (0..count + extra).step_by(32) {
            let candidates = (start..(start + 32).min(count + extra))
                .filter_map(|step| {
                    navigation_candidate(count, position, repeat, forward, extra != 0, step)
                        .map(|index| (index, queued_tracks[index]))
                })
                .collect::<Vec<_>>();
            if candidates.is_empty() {
                break;
            }
            let candidates = candidates
                .into_iter()
                .filter(|(_, id)| !unavailable.contains(id))
                .collect::<Vec<_>>();
            if candidates.is_empty() {
                continue;
            }
            let existing = reader
                .existing_track_ids(candidates.iter().map(|(_, id)| *id).collect())
                .await?;
            if let Some((index, _)) = candidates.iter().find(|(_, id)| existing.contains(id)) {
                next = Some(*index);
                break;
            }
        }
        // Membership alone does not validate a cached decoder: a source or
        // its metadata may have been replaced since speculative preparation.
        // If this lookup fails, continue through normal source resolution.
        let validated_stage = if let Some((fence, track)) = staged
            && next == Some(fence.to)
            && reader.track(fence.track_id).await.ok().flatten().as_ref() == Some(&track)
        {
            Some(fence)
        } else {
            None
        };
        let (info, context, pending) = {
            let mut guard = self.session.lock().await;
            let s = guard
                .as_mut()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(s, session_id)?;
            self.reconcile_staged_successor(s, ended.is_none());
            s.check_playback_generation(expected)?;
            // Queue edits can happen while the indexed lookup is running.
            // Never use membership from an older queue revision.
            if s.queue.id != queue_id || s.queue.revision != queue_revision {
                return Err(ApiError::new(ErrorCode::Conflict));
            }
            if ended.is_some() && s.playback_id != ended {
                return Err(ApiError::new(ErrorCode::Conflict));
            }
            let prepared = if let Some(fence) = validated_stage
                && fence.matches(s)
                && let Some(slot) = s.staged_successor.as_mut()
                && slot.fence == fence
                && !slot.cancel.is_cancelled()
            {
                slot.prepared.take().filter(|item| item.decoder.is_ready())
            } else {
                None
            };
            s.queue.position = next;
            s.queue.reset_progress();
            s.queue.revision = s.queue.revision.wrapping_add(1);
            s.queue.checkpoint(&s.lease);
            s.invalidate_playback();
            if next.is_none()
                && let Some(playback) = &s.playback
            {
                playback.stop()?;
            }
            let mut pending = s.reserve_queue_item();
            if let Some(prepared) = prepared
                && let Some(reserved) = pending.as_ref()
                && let Some(engine) = s.playback.as_ref()
                && let Ok(playback_id) = engine.play_prepared(prepared.decoder)
            {
                s.playback_id = Some(playback_id);
                self.publish_playback_artwork(
                    session_id,
                    reserved.track_id,
                    reserved.ticket,
                    &reserved.cancel,
                    prepared.track.metadata.artwork.is_some(),
                );
                pending = None;
                self.stage_successor(s);
            }
            (s.queue.info(), s.context.clone(), pending)
        };
        self.events.emit(&context, EventData::Queue(info.clone()));
        Ok((info, pending))
    }
}

#[derive(
    Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, schemars::JsonSchema,
)]
#[serde(rename_all = "snake_case")]
pub enum RepeatMode {
    #[default]
    Off,
    Queue,
    Track,
}
#[derive(Debug, Clone, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum QueueAction {
    Append { track_ids: Vec<Uuid>, next: bool },
    Remove { index: usize },
    Move { from: usize, to: usize },
    Jump { index: usize },
    Repeat { mode: RepeatMode },
    Shuffle { enabled: bool },
}
fn navigation_candidate(
    count: usize,
    position: Option<usize>,
    repeat: RepeatMode,
    forward: bool,
    ended_track_repeat: bool,
    step: usize,
) -> Option<usize> {
    if count == 0 {
        return None;
    }
    if ended_track_repeat && step == 0 {
        return position;
    }
    let step = step.checked_sub(usize::from(ended_track_repeat))?;
    let Some(current) = position else {
        return (step < count).then_some(if forward { step } else { count - step - 1 });
    };
    let delta = step + 1;
    if forward {
        let candidate = current.checked_add(delta)?;
        if candidate < count {
            Some(candidate)
        } else if repeat == RepeatMode::Queue {
            Some(candidate % count)
        } else {
            None
        }
    } else if let Some(candidate) = current.checked_sub(delta) {
        Some(candidate)
    } else if repeat == RepeatMode::Queue {
        Some((current + count - delta % count) % count)
    } else {
        None
    }
}
#[cfg(test)]
fn next_position(
    queue: &Queue,
    forward: bool,
    ended: bool,
    exists: impl Fn(&Uuid) -> bool,
) -> Option<usize> {
    let n = queue.tracks.len();
    if n == 0 {
        return None;
    }
    if ended
        && queue.repeat == RepeatMode::Track
        && let Some(i) = queue.position.filter(|i| exists(&queue.tracks[*i]))
    {
        return Some(i);
    }
    let Some(current) = queue.position else {
        return if forward {
            (0..n).find(|i| exists(&queue.tracks[*i]))
        } else {
            (0..n).rev().find(|i| exists(&queue.tracks[*i]))
        };
    };
    for step in 1..=n {
        let candidate = if forward {
            current.checked_add(step)
        } else {
            current.checked_sub(step)
        };
        let index = match candidate.filter(|i| *i < n) {
            Some(i) => i,
            None if queue.repeat == RepeatMode::Queue => {
                if forward {
                    (current + step) % n
                } else {
                    (current + n - step) % n
                }
            }
            _ => return None,
        };
        if exists(&queue.tracks[index]) {
            return Some(index);
        }
    }
    None
}
impl Queue {
    fn edit(&mut self, action: QueueAction) -> Result<bool, ApiError> {
        let invalid = || ApiError::new(ErrorCode::InvalidInput);
        let mut restart = false;
        if self.order.len() != self.tracks.len() {
            self.order = Arc::new((0..self.tracks.len()).collect());
        }
        match action {
            QueueAction::Append { track_ids, next } => {
                if self.tracks.len().saturating_add(track_ids.len()) > 100_000 {
                    return Err(invalid());
                }
                let at = if next {
                    self.position.map_or(self.tracks.len(), |p| p + 1)
                } else {
                    self.tracks.len()
                };
                let rank = if next {
                    self.position
                        .map_or(self.tracks.len(), |p| self.order[p] + 1)
                } else {
                    self.tracks.len()
                };
                for old in Arc::make_mut(&mut self.order).iter_mut() {
                    if *old >= rank {
                        *old += track_ids.len();
                    }
                }
                Arc::make_mut(&mut self.order).splice(at..at, rank..rank + track_ids.len());
                Arc::make_mut(&mut self.tracks).splice(at..at, track_ids);
                if self.position.is_none() && !self.tracks.is_empty() {
                    self.position = Some(0);
                }
            }
            QueueAction::Remove { index } => {
                if index >= self.tracks.len() {
                    return Err(invalid());
                }
                Arc::make_mut(&mut self.tracks).remove(index);
                let removed = Arc::make_mut(&mut self.order).remove(index);
                for rank in Arc::make_mut(&mut self.order).iter_mut() {
                    if *rank > removed {
                        *rank -= 1;
                    }
                }
                if let Some(position) = self.position {
                    if index < position {
                        self.position = Some(position - 1);
                    } else if index == position {
                        self.position = if self.tracks.is_empty() {
                            None
                        } else {
                            Some(position.min(self.tracks.len() - 1))
                        };
                        restart = true;
                    }
                }
            }
            QueueAction::Move { from, to } => {
                if from >= self.tracks.len() || to >= self.tracks.len() {
                    return Err(invalid());
                }
                let track = Arc::make_mut(&mut self.tracks).remove(from);
                Arc::make_mut(&mut self.tracks).insert(to, track);
                // An explicit user reorder becomes the new sequential order.
                self.order = Arc::new((0..self.tracks.len()).collect());
                self.position = self.position.map(|p| {
                    if p == from {
                        to
                    } else if from < p && p <= to {
                        p - 1
                    } else if to <= p && p < from {
                        p + 1
                    } else {
                        p
                    }
                });
            }
            QueueAction::Jump { index } => {
                if index >= self.tracks.len() {
                    return Err(invalid());
                }
                self.position = Some(index);
                restart = true;
            }
            QueueAction::Repeat { mode } => self.repeat = mode,
            QueueAction::Shuffle { enabled } => {
                let start = self.position.map_or(0, |p| p + 1);
                if enabled != self.shuffle {
                    if enabled {
                        let seed = Uuid::new_v4().as_u128() as u64;
                        shuffle_occurrences(
                            &mut Arc::make_mut(&mut self.tracks)[start..],
                            &mut Arc::make_mut(&mut self.order)[start..],
                            seed,
                        );
                    } else {
                        let tracks = Arc::make_mut(&mut self.tracks);
                        let order = Arc::make_mut(&mut self.order);
                        let mut tail: Vec<_> = order[start..]
                            .iter()
                            .copied()
                            .zip(tracks[start..].iter().copied())
                            .collect();
                        tail.sort_unstable_by_key(|(rank, _)| *rank);
                        for (index, (rank, id)) in tail.into_iter().enumerate() {
                            order[start + index] = rank;
                            tracks[start + index] = id;
                        }
                    }
                }
                self.shuffle = enabled;
            }
        }
        self.revision = self.revision.wrapping_add(1);
        Ok(restart)
    }
}
impl Backend {
    pub async fn edit_queue(
        &self,
        session_id: Uuid,
        queue_id: Uuid,
        revision: u64,
        action: QueueAction,
    ) -> Result<QueueInfo, ApiError> {
        if let QueueAction::Append { track_ids, .. } = &action {
            if track_ids.len() > 100_000 {
                return Err(ApiError::new(ErrorCode::InvalidInput));
            }
            let unique = unique_track_ids(track_ids);
            let unique_count = unique.len();
            let existing = self
                .local_reader(session_id)
                .await?
                .existing_track_ids(unique)
                .await?;
            if existing.len() != unique_count {
                return Err(ApiError::new(ErrorCode::InvalidInput));
            }
        }
        let (info, context, pending) = {
            let mut guard = self.session.lock().await;
            let s = guard
                .as_mut()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(s, session_id)?;
            self.reconcile_staged_successor(s, true);
            if s.queue.id != queue_id || s.queue.revision != revision {
                return Err(ApiError::new(ErrorCode::Conflict));
            }
            let restart = s.queue.edit(action)?;
            if restart {
                s.queue.reset_progress();
            }
            s.queue.checkpoint(&s.lease);
            if restart {
                s.invalidate_playback();
                if let Some(playback) = &s.playback {
                    playback.stop()?;
                }
            }
            let pending = if restart {
                s.reserve_queue_item()
            } else {
                self.stage_successor(s);
                None
            };
            (s.queue.info(), s.context.clone(), pending)
        };
        self.events.emit(&context, EventData::Queue(info.clone()));
        if let Some(pending) = pending {
            self.play_queue_item(session_id, pending).await?;
        }
        Ok(info)
    }
}
#[cfg(test)]
#[allow(
    clippy::unwrap_used,
    clippy::expect_used,
    reason = "fixture failures and timeout assertions must fail these queue tests"
)]
mod tests {
    use super::*;
    async fn playback_fixture() -> (tempfile::TempDir, Backend, Uuid, Uuid) {
        let (temp, backend, session_id, tracks) = playback_fixture_with_count(1).await;
        (temp, backend, session_id, tracks[0])
    }

    async fn playback_fixture_with_count(
        count: usize,
    ) -> (tempfile::TempDir, Backend, Uuid, Vec<Uuid>) {
        use vault_domain::{Action, ChatId, Event, MessageId, Metadata, Source, UserId};
        let temp = tempfile::tempdir().unwrap();
        let backend = Backend::new(ProfileStore::at(temp.path()).unwrap(), "missing-tdjson.so");
        let profile = backend.create_profile("Pending playback".into()).unwrap();
        let session_id = backend
            .switch_profile(profile.profile_id)
            .await
            .unwrap()
            .context
            .session_id;
        let binding = Binding {
            vault_id: Uuid::new_v4(),
            owner_id: UserId::new(42).unwrap(),
            chat_id: ChatId::new(-100).unwrap(),
        };
        let tracks: Vec<_> = (0..count).map(|_| Uuid::new_v4()).collect();
        let mut db = Database::open(temp.path().join("fixture.sqlite"), binding).unwrap();
        let records: Vec<_> = tracks
            .iter()
            .enumerate()
            .map(|(index, &track)| {
                (
                    MessageId::new(index as i64 + 1).unwrap(),
                    Record::Event(Box::new(Event {
                        vault_id: binding.vault_id,
                        op_id: Uuid::new_v4(),
                        device_id: "fixture".into(),
                        base_generation: 0,
                        entity_id: track,
                        action: Action::TrackRegister {
                            metadata: Metadata {
                                title: format!("Pending track {index:06}"),
                                performer: "Fixture artist".into(),
                                album: "Fixture album".into(),
                                track_number: index as u32 + 1,
                                duration_ms: 180_000,
                                ..Default::default()
                            },
                            source: Source {
                                source_id: Uuid::new_v4(),
                                chat_id: binding.chat_id,
                                message_id: MessageId::new(index as i64 + 1_000_000).unwrap(),
                                sha256: None,
                                size_bytes: None,
                            },
                        },
                    })),
                )
            })
            .collect();
        db.apply_records(&records).unwrap();
        backend.session.lock().await.as_mut().unwrap().reader = Some(ProjectionReader::new(db));
        (temp, backend, session_id, tracks)
    }

    #[tokio::test]
    async fn home_listening_history_queue_includes_tracks_beyond_loaded_cards() {
        let (_temp, backend, session_id, tracks) = playback_fixture_with_count(85).await;
        let reader = backend.local_reader(session_id).await.unwrap();
        for (index, &track) in tracks.iter().enumerate() {
            reader
                .record_completed_play(track, Uuid::new_v4(), (index as u64 + 1) * 1000)
                .await
                .unwrap();
        }
        let selected = tracks[10]; // More than 12 cards back in recency order.
        let queue = backend
            .queue_listening_history(session_id, Some(selected), false)
            .await
            .unwrap();
        assert_eq!(queue.total, 85);
        assert_eq!(queue.position, Some(74));
        assert_eq!(queue.current_track_id, Some(selected));
        let last_page = backend.playback_queue(session_id, 75, 20).await.unwrap();
        assert_eq!(last_page.track_ids.len(), 10);
        assert_eq!(last_page.track_ids.last(), Some(&tracks[0]));
        backend.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn deleted_track_is_skipped_once_even_with_duplicate_occurrences() {
        use vault_domain::{Action, Event, MessageId};

        let (temp, backend, session_id, tracks) = playback_fixture_with_count(2).await;
        let info = backend
            .set_queue(session_id, vec![tracks[0], tracks[0], tracks[1]], 0, false)
            .await
            .unwrap();
        backend
            .edit_queue(
                session_id,
                info.queue_id,
                info.revision,
                QueueAction::Repeat {
                    mode: RepeatMode::Queue,
                },
            )
            .await
            .unwrap();
        let binding = {
            let guard = backend.session.lock().await;
            guard.as_ref().unwrap().reader.as_ref().unwrap().binding()
        };
        let mut db = Database::open(temp.path().join("fixture.sqlite"), binding).unwrap();
        db.apply_record(
            MessageId::new(10_000).unwrap(),
            &Record::Event(Box::new(Event {
                vault_id: binding.vault_id,
                op_id: Uuid::new_v4(),
                device_id: "fixture".into(),
                base_generation: 0,
                entity_id: tracks[0],
                action: Action::TrackDelete {},
            })),
        )
        .unwrap();
        drop(db);

        let pending = backend
            .session
            .lock()
            .await
            .as_mut()
            .unwrap()
            .reserve_queue_item()
            .unwrap();
        // The surviving track has no Telegram service in this fixture. It
        // remains selected for retry instead of cycling back to the deleted ID.
        let error = backend
            .play_queue_item(session_id, pending)
            .await
            .unwrap_err();
        assert_eq!(error.code, ErrorCode::MediaUnavailable);
        let after = backend.playback_queue(session_id, 0, 10).await.unwrap();
        assert_eq!(after.info.position, Some(2));
        assert_eq!(after.info.current_track_id, Some(tracks[1]));
        assert_eq!(after.track_ids, [tracks[0], tracks[0], tracks[1]]);
        backend.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn stop_remains_responsive_while_native_audio_initialization_is_blocked() {
        use sha2::{Digest, Sha256};
        use vault_media::{
            PlatformPlaybackSession, PlaybackControls, PlaybackError, PlaybackPlatform,
        };

        struct SlowConnect {
            entered: std::sync::Mutex<Option<std::sync::mpsc::Sender<()>>>,
            release: std::sync::Mutex<std::sync::mpsc::Receiver<()>>,
        }
        impl PlaybackPlatform for SlowConnect {
            fn connect(
                &self,
                _controls: PlaybackControls,
            ) -> Result<Box<dyn PlatformPlaybackSession>, PlaybackError> {
                if let Some(entered) = self.entered.lock().unwrap().take() {
                    let _ = entered.send(());
                }
                let _ = self.release.lock().unwrap().recv();
                Err(PlaybackError::DeviceUnavailable)
            }
        }

        let (entered_tx, entered_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        struct ReleaseOnDrop(std::sync::mpsc::Sender<()>);
        impl Drop for ReleaseOnDrop {
            fn drop(&mut self) {
                let _ = self.0.send(());
            }
        }
        let release = ReleaseOnDrop(release_tx);
        let (temp, backend, session_id, track_id) = playback_fixture().await;
        let backend = backend.with_playback_platform(Arc::new(SlowConnect {
            entered: std::sync::Mutex::new(Some(entered_tx)),
            release: std::sync::Mutex::new(release_rx),
        }));
        let (reader, cache) = {
            let guard = backend.session.lock().await;
            let session = guard.as_ref().unwrap();
            (session.reader.clone().unwrap(), session.cache.clone())
        };
        let track = reader.track(track_id).await.unwrap().unwrap();
        let source_id = *track.sources.keys().next().unwrap();
        let mut wav = Vec::new();
        wav.extend_from_slice(b"RIFF");
        wav.extend_from_slice(&36u32.to_le_bytes());
        wav.extend_from_slice(b"WAVEfmt ");
        wav.extend_from_slice(&16u32.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes());
        wav.extend_from_slice(&8000u32.to_le_bytes());
        wav.extend_from_slice(&16000u32.to_le_bytes());
        wav.extend_from_slice(&2u16.to_le_bytes());
        wav.extend_from_slice(&16u16.to_le_bytes());
        wav.extend_from_slice(b"data");
        wav.extend_from_slice(&0u32.to_le_bytes());
        let path = temp.path().join("audio.wav");
        std::fs::write(&path, &wav).unwrap();
        cache
            .insert(
                media_cache_key(track_id, source_id),
                &path,
                &hex::encode(Sha256::digest(&wav)),
                false,
            )
            .unwrap();
        let generation = backend.queue_replacement_fence(session_id).await.unwrap();
        let (_, pending) = backend
            .replace_queue(session_id, vec![track_id], 0, true, generation)
            .await
            .unwrap();
        let backend_for_playback = backend.clone();
        let pending = pending.unwrap();
        let playback = tokio::spawn(async move {
            backend_for_playback
                .play_queue_item(session_id, pending)
                .await
        });
        tokio::task::spawn_blocking(move || {
            entered_rx.recv_timeout(std::time::Duration::from_secs(3))
        })
        .await
        .unwrap()
        .unwrap();
        let stopped = tokio::time::timeout(
            std::time::Duration::from_millis(500),
            backend.control_playback(session_id, PlaybackAction::Stop),
        )
        .await
        .expect("Stop cannot wait for native media-session initialization")
        .unwrap();
        assert!(matches!(stopped, vault_media::PlaybackState::Idle));
        let interrupted = tokio::time::timeout(std::time::Duration::from_millis(500), playback)
            .await
            .expect("cancelled playback must not wait for audio initialization")
            .unwrap();
        assert_eq!(interrupted.unwrap_err().code, ErrorCode::Cancelled);
        drop(release);
        let state = backend.playback_state(session_id).await.unwrap();
        assert!(matches!(state, vault_media::PlaybackState::Idle));
        backend.shutdown().await.unwrap();
    }

    #[tokio::test]
    #[ignore = "manual 100k queue performance benchmark"]
    async fn benchmark_large_queue_navigation() {
        let (_temp, backend, session_id, track) = playback_fixture().await;
        let start = std::time::Instant::now();
        backend
            .set_queue(session_id, vec![track; 100_000], 0, false)
            .await
            .unwrap();
        eprintln!("100k queue install: {:?}", start.elapsed());
        for _ in 0..3 {
            let start = std::time::Instant::now();
            backend
                .reserve_advance_queue(session_id, true, None, None)
                .await
                .unwrap();
            eprintln!("100k queue advance: {:?}", start.elapsed());
        }
        let start = std::time::Instant::now();
        backend.shutdown().await.unwrap();
        eprintln!("100k queue shutdown: {:?}", start.elapsed());
    }

    #[test]
    fn membership_dedup_preserves_first_seen_order_across_runs() {
        let a = Uuid::from_u128(1);
        let b = Uuid::from_u128(2);
        let c = Uuid::from_u128(3);
        assert!(unique_track_ids(&[]).is_empty());
        assert_eq!(unique_track_ids(&[a, a, b, a, c, c, b]), vec![a, b, c]);
        assert_eq!(unique_track_ids(&vec![a; 100_000]), vec![a]);
    }

    #[tokio::test]
    #[ignore = "manual distinct-track snapshot performance benchmark"]
    async fn benchmark_distinct_library_queue_snapshot() {
        let (_temp, backend, session_id, tracks) = playback_fixture_with_count(10_000).await;
        let reader = backend.local_reader(session_id).await.unwrap();
        let ids = reader
            .filtered_library_ids(None, None, vault_db::TrackSort::Title)
            .await
            .unwrap();
        assert_eq!(ids, tracks);
        for _ in 0..3 {
            let fence = backend.queue_replacement_fence(session_id).await.unwrap();
            let start = std::time::Instant::now();
            backend
                .set_queue_fenced(session_id, ids.clone(), 9999, false, fence)
                .await
                .unwrap();
            let revalidate = start.elapsed();
            let fence = backend.queue_replacement_fence(session_id).await.unwrap();
            let start = std::time::Instant::now();
            let info = backend
                .queue_context_ids(session_id, ids.clone(), Some(ids[9999]), false, fence)
                .await
                .unwrap();
            assert_eq!(info.position, Some(9999));
            eprintln!(
                "10k distinct snapshot: revalidation {revalidate:?}; validated snapshot {:?}",
                start.elapsed()
            );
        }
        backend.shutdown().await.unwrap();
    }

    #[test]
    fn persisted_ranks_reject_duplicates_and_out_of_range_values() {
        assert!(valid_occurrence_ranks(&[]));
        assert!(valid_occurrence_ranks(&[2, 0, 1]));
        assert!(!valid_occurrence_ranks(&[2, 0, 2]));
        assert!(!valid_occurrence_ranks(&[0, 1, usize::MAX]));
        let mut ranks: Vec<_> = (0..100_000).rev().collect();
        assert!(valid_occurrence_ranks(&ranks));
        ranks[99_999] = ranks[0];
        assert!(!valid_occurrence_ranks(&ranks));
    }

    #[tokio::test]
    async fn audio_effect_preferences_survive_restart_and_legacy_json_defaults_to_disabled() {
        let temp = tempfile::tempdir().unwrap();
        let store = ProfileStore::at(temp.path()).unwrap();
        let profile = store.create("Audio effects".into()).unwrap();
        let lease = store.acquire(profile.profile_id).unwrap();
        let mut queue = Queue::load_preferences(&lease);
        assert_eq!(queue.audio_effects(), (0, false));
        queue.set_audio_effects(3500, true);
        queue.checkpoint(&lease);
        queue.finish_checkpoint().await.unwrap();
        let mut reopened = Queue::load_preferences(&lease);
        assert_eq!(reopened.audio_effects(), (3500, true));
        reopened.finish_checkpoint().await.unwrap();

        let legacy = serde_json::json!({
            "repeat": serde_json::to_value(RepeatMode::Off).unwrap(),
            "shuffle": true,
        });
        let old: PlaybackPreferences = serde_json::from_value(legacy).unwrap();
        assert_eq!((old.crossfade_ms, old.normalization), (0, false));
        assert!(old.shuffle);
    }

    #[tokio::test]
    async fn audio_effect_controls_are_session_fenced_and_do_not_start_a_device() {
        let (_temp, backend, session_id, _) = playback_fixture().await;
        assert_eq!(
            backend.audio_effects(session_id).await.unwrap(),
            AudioEffects {
                crossfade_ms: 0,
                normalization: false,
            }
        );
        assert_eq!(
            backend
                .set_audio_effects(session_id, 2000, true)
                .await
                .unwrap(),
            AudioEffects {
                crossfade_ms: 2000,
                normalization: true,
            }
        );
        assert_eq!(
            backend
                .audio_effects(session_id)
                .await
                .unwrap()
                .crossfade_ms,
            2000
        );
        assert_eq!(
            backend
                .set_audio_effects(session_id, 5001, true)
                .await
                .unwrap_err()
                .code,
            ErrorCode::InvalidInput
        );
        assert_eq!(
            backend
                .audio_effects(Uuid::new_v4())
                .await
                .unwrap_err()
                .code,
            ErrorCode::Conflict
        );
        assert!(matches!(
            backend.playback_state(session_id).await.unwrap(),
            vault_media::PlaybackState::Idle
        ));
        backend.shutdown().await.unwrap();
    }

    #[test]
    fn seeded_shuffle_preserves_duplicate_occurrences_and_is_reproducible() {
        let original: Vec<_> = (0..100_000).map(|i| Uuid::from_u128(i % 31)).collect();
        let mut tracks = original.clone();
        let mut ranks: Vec<_> = (0..tracks.len()).collect();
        let mut second = tracks.clone();
        let mut second_ranks = ranks.clone();
        shuffle_occurrences(&mut tracks[17..], &mut ranks[17..], 42);
        shuffle_occurrences(&mut second[17..], &mut second_ranks[17..], 42);
        assert_eq!(tracks, second);
        assert_eq!(ranks, second_ranks);
        assert!(ranks[..17].iter().copied().eq(0..17));
        assert!(
            tracks
                .iter()
                .zip(&ranks)
                .all(|(id, rank)| *id == original[*rank])
        );
        assert_ne!(ranks[17], 17);
        ranks.sort_unstable();
        assert!(ranks.into_iter().eq(0..original.len()));
        assert_eq!(unique_track_ids(&original).len(), 31);
    }

    #[tokio::test]
    async fn dedup_membership_preserves_occurrences_and_rejects_missing_ids() {
        let (_temp, backend, session_id, tracks) = playback_fixture_with_count(2).await;
        let (a, b) = (tracks[0], tracks[1]);
        let missing = Uuid::new_v4();
        let initial = backend
            .set_queue(session_id, vec![a, a, b], 0, false)
            .await
            .unwrap();
        assert_eq!(
            backend
                .set_queue(session_id, vec![a, a, missing, missing], 0, false)
                .await
                .unwrap_err()
                .code,
            ErrorCode::InvalidInput
        );
        assert_eq!(
            backend
                .edit_queue(
                    session_id,
                    initial.queue_id,
                    initial.revision,
                    QueueAction::Append {
                        track_ids: vec![b, missing, missing],
                        next: false
                    }
                )
                .await
                .unwrap_err()
                .code,
            ErrorCode::InvalidInput
        );
        let appended = backend
            .edit_queue(
                session_id,
                initial.queue_id,
                initial.revision,
                QueueAction::Append {
                    track_ids: vec![a, b, b],
                    next: false,
                },
            )
            .await
            .unwrap();
        assert_eq!(appended.total, 6);
        assert_eq!(appended.revision, initial.revision + 1);
        let (next, _) = backend
            .reserve_advance_queue(session_id, true, None, None)
            .await
            .unwrap();
        assert_eq!((next.position, next.current_track_id), (Some(1), Some(a)));
        let (next, _) = backend
            .reserve_advance_queue(session_id, true, None, None)
            .await
            .unwrap();
        assert_eq!((next.position, next.current_track_id), (Some(2), Some(b)));
        let (previous, _) = backend
            .reserve_advance_queue(session_id, false, None, None)
            .await
            .unwrap();
        assert_eq!(
            (previous.position, previous.current_track_id),
            (Some(1), Some(a))
        );
        {
            let guard = backend.session.lock().await;
            let queue = &guard.as_ref().unwrap().queue;
            assert_eq!(queue.tracks.as_slice(), &[a, a, b, a, b, b]);
            assert!(queue.order.iter().copied().eq(0..6));
        }
        backend.shutdown().await.unwrap();
    }

    #[test]
    #[ignore = "manual 100k shuffle comparison"]
    fn benchmark_large_queue_shuffle() {
        let original: Vec<_> = (0..100_000).map(|i| Uuid::from_u128(i % 31)).collect();
        for _ in 0..3 {
            let mut tracks = original.clone();
            let mut ranks: Vec<_> = (0..tracks.len()).collect();
            let start = std::time::Instant::now();
            let mut tail: Vec<_> = tracks
                .drain(..)
                .zip(ranks.drain(..))
                .map(|(id, rank)| (Uuid::new_v4(), rank, id))
                .collect();
            tail.sort_unstable_by_key(|(random, _, _)| *random);
            for (_, rank, id) in tail {
                tracks.push(id);
                ranks.push(rank);
            }
            let old = start.elapsed();
            let mut tracks = original.clone();
            let mut ranks: Vec<_> = (0..tracks.len()).collect();
            let start = std::time::Instant::now();
            shuffle_occurrences(&mut tracks, &mut ranks, 42);
            let new = start.elapsed();
            assert!(
                tracks
                    .iter()
                    .zip(&ranks)
                    .all(|(id, rank)| *id == original[*rank])
            );
            eprintln!("100k shuffle old: {old:?}; new: {new:?}");
        }
    }

    #[tokio::test]
    async fn playback_progress_and_muted_volume_survive_profile_switch_without_engine() {
        let (temp, backend, session_id, track) = playback_fixture().await;
        let (profile_id, binding) = {
            let guard = backend.session.lock().await;
            let s = guard.as_ref().unwrap();
            (s.context.profile_id, s.reader.as_ref().unwrap().binding())
        };
        backend
            .set_queue(session_id, vec![track, track], 1, false)
            .await
            .unwrap();
        {
            let mut guard = backend.session.lock().await;
            let s = guard.as_mut().unwrap();
            s.queue.record_progress(43_250, 180_000);
        }
        backend
            .control_playback(session_id, PlaybackAction::SetVolume(0.0))
            .await
            .unwrap();
        assert!(
            backend
                .control_playback(session_id, PlaybackAction::SetVolume(f32::NAN))
                .await
                .is_err()
        );
        assert!(
            backend
                .control_playback(session_id, PlaybackAction::SetVolume(1.01))
                .await
                .is_err()
        );
        let other = backend.create_profile("Other".into()).unwrap();
        let other_session = backend
            .switch_profile(other.profile_id)
            .await
            .unwrap()
            .context
            .session_id;
        assert_eq!(backend.playback_volume(other_session).await.unwrap(), 1.0);
        assert!(matches!(
            backend.playback_state(other_session).await.unwrap(),
            vault_media::PlaybackState::Idle
        ));
        let restored = backend
            .switch_profile(profile_id)
            .await
            .unwrap()
            .context
            .session_id;
        {
            let mut guard = backend.session.lock().await;
            let s = guard.as_mut().unwrap();
            s.reader = Some(ProjectionReader::new(
                Database::open(temp.path().join("fixture.sqlite"), binding).unwrap(),
            ));
            assert!(s.playback.is_none());
            assert_eq!(s.queue.info().position, Some(1));
        }
        assert_eq!(backend.playback_volume(restored).await.unwrap(), 0.0);
        assert_eq!(
            backend.playback_state(restored).await.unwrap(),
            vault_media::PlaybackState::Paused {
                track_id: track,
                position_ms: 43_250,
                duration_ms: 180_000
            }
        );
        assert_eq!(
            backend
                .control_playback(restored, PlaybackAction::Seek(12_345))
                .await
                .unwrap(),
            vault_media::PlaybackState::Paused {
                track_id: track,
                position_ms: 12_345,
                duration_ms: 180_000
            }
        );
        assert!(
            backend
                .control_playback(restored, PlaybackAction::Seek(180_001))
                .await
                .is_err()
        );
        assert_eq!(
            backend
                .control_playback(restored, PlaybackAction::Pause)
                .await
                .unwrap(),
            vault_media::PlaybackState::Paused {
                track_id: track,
                position_ms: 12_345,
                duration_ms: 180_000
            }
        );
        // No cache or Telegram service: Resume must attempt playback of the
        // saved occurrence, not advance or fail with a null-engine Conflict.
        let previous_ticket = backend.playback_generation(restored).await.unwrap();
        assert_eq!(
            backend
                .control_playback(restored, PlaybackAction::Resume)
                .await
                .unwrap_err()
                .code,
            ErrorCode::MediaUnavailable
        );
        assert_ne!(
            backend.playback_generation(restored).await.unwrap(),
            previous_ticket
        );
        assert_eq!(
            backend.playback_state(restored).await.unwrap(),
            vault_media::PlaybackState::Paused {
                track_id: track,
                position_ms: 12_345,
                duration_ms: 180_000
            }
        );
        backend.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn progress_checkpoint_rejects_stale_occurrence_and_invalid_position() {
        let temp = tempfile::tempdir().unwrap();
        let store = ProfileStore::at(temp.path()).unwrap();
        let profile = store.create("Progress".into()).unwrap();
        let lease = store.acquire(profile.profile_id).unwrap();
        let mut queue = Queue::load_preferences(&lease);
        let duplicate = Uuid::new_v4();
        queue.tracks = Arc::new(vec![duplicate, duplicate]);
        queue.order = Arc::new(vec![0, 1]);
        queue.position = Some(0);
        queue.reset_progress();
        queue.checkpoint(&lease);
        queue.record_progress(17_123, 100_000);
        queue.set_volume(0.35);
        queue.finish_checkpoint().await.unwrap();
        let mut restored = Queue::load_preferences(&lease);
        assert_eq!(restored.resume_position(), (17_123, 100_000));
        assert_eq!(restored.volume(), 0.35);
        let old = restored.progress;
        restored.position = Some(1);
        restored.reset_progress();
        restored.checkpoint(&lease);
        restored.finish_checkpoint().await.unwrap();
        // Simulate interrupted cross-file publication: new queue with old
        // progress for an identical track UUID at another occurrence.
        persist_local(&lease, "playback-progress.v1.json", &old).unwrap();
        let mut restored = Queue::load_preferences(&lease);
        assert_eq!(restored.resume_position(), (0, 0));
        assert_eq!(restored.volume(), 0.35);
        let invalid = PlaybackProgress {
            token: restored.resume_token,
            track_id: Some(duplicate),
            position_ms: 100_001,
            duration_ms: 100_000,
            volume: 9.0,
        };
        restored.finish_checkpoint().await.unwrap();
        persist_local(&lease, "playback-progress.v1.json", &invalid).unwrap();
        let mut restored = Queue::load_preferences(&lease);
        assert_eq!(restored.resume_position(), (0, 0));
        assert_eq!(restored.volume(), 1.0);
        restored.finish_checkpoint().await.unwrap();
    }

    #[tokio::test]
    async fn full_library_context_installs_selected_track_and_rejects_stale_selection() {
        let (_temp, backend, session_id, tracks) = playback_fixture_with_count(100).await;
        let track = tracks[90];
        let queue = backend
            .queue_library(
                session_id,
                Some("Pending".into()),
                false,
                vault_db::TrackSort::Title,
                Some(track),
                false,
            )
            .await
            .unwrap();
        assert_eq!(queue.total, 100);
        assert_eq!(queue.position, Some(90));
        assert_eq!(queue.current_track_id, Some(track));
        assert_eq!(
            backend
                .playback_queue(session_id, 80, 20)
                .await
                .unwrap()
                .track_ids,
            tracks[80..]
        );
        assert!(
            backend
                .queue_library(
                    session_id,
                    None,
                    false,
                    vault_db::TrackSort::Existing,
                    Some(Uuid::new_v4()),
                    false,
                )
                .await
                .is_err()
        );
        assert_eq!(
            backend
                .playback_queue(session_id, 0, 1)
                .await
                .unwrap()
                .info
                .queue_id,
            queue.queue_id
        );
        let album = backend
            .queue_catalog(
                session_id,
                Some("Fixture album".into()),
                "Fixture artist".into(),
                Some(track),
                false,
            )
            .await
            .unwrap();
        assert_eq!(album.total, 100);
        assert_eq!(album.position, Some(90));
        let artist = backend
            .queue_catalog(session_id, None, "Fixture artist".into(), None, false)
            .await
            .unwrap();
        assert_eq!(artist.current_track_id, Some(tracks[0]));
        assert_eq!(artist.total, 100);
        backend.shutdown().await.unwrap();
    }

    async fn cache_successor_tone(
        backend: &Backend,
        root: &std::path::Path,
        id: Uuid,
    ) -> (vault_media::CacheManager, String) {
        use sha2::{Digest, Sha256};
        let (reader, cache) = {
            let guard = backend.session.lock().await;
            let session = guard.as_ref().unwrap();
            (session.reader.clone().unwrap(), session.cache.clone())
        };
        let track = reader.track(id).await.unwrap().unwrap();
        let key = media_cache_key(id, *track.sources.keys().next().unwrap());
        let frames = 48_000u32;
        let mut wav = Vec::new();
        wav.extend(b"RIFF");
        wav.extend((36 + frames * 2).to_le_bytes());
        wav.extend(b"WAVEfmt ");
        wav.extend(16u32.to_le_bytes());
        wav.extend(1u16.to_le_bytes());
        wav.extend(1u16.to_le_bytes());
        wav.extend(48_000u32.to_le_bytes());
        wav.extend(96_000u32.to_le_bytes());
        wav.extend(2u16.to_le_bytes());
        wav.extend(16u16.to_le_bytes());
        wav.extend(b"data");
        wav.extend((frames * 2).to_le_bytes());
        for _ in 0..frames {
            wav.extend(8192i16.to_le_bytes());
        }
        let path = root.join(format!("{id}.wav"));
        std::fs::write(&path, &wav).unwrap();
        cache
            .insert(
                key.clone(),
                &path,
                &hex::encode(Sha256::digest(&wav)),
                false,
            )
            .unwrap();
        (cache, key)
    }

    async fn stage_for_test(backend: &Backend) -> (SuccessorFence, CancellationToken) {
        let mut guard = backend.session.lock().await;
        let session = guard.as_mut().unwrap();
        session.reserve_queue_item().unwrap();
        session.playback_id = Some(Uuid::new_v4());
        backend.stage_successor(session);
        let slot = session.staged_successor.as_ref().unwrap();
        (slot.fence.clone(), slot.cancel.clone())
    }

    async fn wait_staged(backend: &Backend, fence: &SuccessorFence) {
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            loop {
                {
                    let guard = backend.session.lock().await;
                    let slot = guard.as_ref().unwrap().staged_successor.as_ref().unwrap();
                    assert!(slot.fence == *fence);
                    if let Some(armed) = &slot.armed {
                        assert!(!armed.transition.is_cancelled());
                        break;
                    }
                    if let Some(prepared) = &slot.prepared {
                        assert_eq!(prepared.decoder.failure(), None);
                        if prepared.decoder.is_ready() {
                            break;
                        }
                    }
                }
                tokio::time::sleep(std::time::Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("cached successor must become ready");
    }

    #[tokio::test]
    async fn prestage_duplicate_occurrence_fences_edits_repeat_and_shuffle() {
        let (temp, backend, session_id, tracks) = playback_fixture_with_count(2).await;
        let (cache, _) = cache_successor_tone(&backend, temp.path(), tracks[0]).await;
        cache_successor_tone(&backend, temp.path(), tracks[1]).await;
        let queue = backend
            .set_queue(session_id, vec![tracks[0], tracks[0], tracks[1]], 0, false)
            .await
            .unwrap();
        let (fence, cancel) = stage_for_test(&backend).await;
        wait_staged(&backend, &fence).await;
        assert_eq!((fence.from, fence.to, fence.track_id), (0, 1, tracks[0]));
        assert_eq!(cache.clear_unpinned().unwrap(), 96_044); // only unrelated cached track
        let repeated = backend
            .edit_queue(
                session_id,
                queue.queue_id,
                queue.revision,
                QueueAction::Repeat {
                    mode: RepeatMode::Track,
                },
            )
            .await
            .unwrap();
        assert!(cancel.is_cancelled());
        let (repeat_fence, repeat_cancel) = {
            let guard = backend.session.lock().await;
            let session = guard.as_ref().unwrap();
            assert!(!fence.matches(session));
            let slot = session.staged_successor.as_ref().unwrap();
            (slot.fence.clone(), slot.cancel.clone())
        };
        assert_eq!((repeat_fence.from, repeat_fence.to), (0, 0));
        backend
            .edit_queue(
                session_id,
                repeated.queue_id,
                repeated.revision,
                QueueAction::Shuffle { enabled: true },
            )
            .await
            .unwrap();
        assert!(repeat_cancel.is_cancelled());
        let page = backend.playback_queue(session_id, 0, 10).await.unwrap();
        assert_eq!(page.info.position, Some(0));
        assert_eq!(page.info.total, 3);
        assert_eq!(
            page.track_ids.iter().filter(|&&id| id == tracks[0]).count(),
            2
        );
        backend.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn prestage_fast_next_previous_never_adopts_old_occurrence() {
        let (temp, backend, session_id, track) = playback_fixture().await;
        cache_successor_tone(&backend, temp.path(), track).await;
        backend
            .set_queue(session_id, vec![track; 4], 0, false)
            .await
            .unwrap();
        let (fence, cancel) = stage_for_test(&backend).await;
        wait_staged(&backend, &fence).await;
        let first = backend
            .reserve_navigation(session_id, PlaybackAction::Next, None)
            .await
            .unwrap()
            .unwrap();
        assert!(cancel.is_cancelled());
        let second = backend
            .reserve_navigation(session_id, PlaybackAction::Next, None)
            .await
            .unwrap()
            .unwrap();
        let third = backend
            .reserve_navigation(session_id, PlaybackAction::Previous, None)
            .await
            .unwrap()
            .unwrap();
        assert!(first.cancel.is_cancelled());
        assert!(second.cancel.is_cancelled());
        assert!(!third.cancel.is_cancelled());
        let guard = backend.session.lock().await;
        let session = guard.as_ref().unwrap();
        assert!(!fence.matches(session));
        assert!(session.staged_successor.is_none());
        assert_eq!(session.queue.position, Some(1));
        drop(guard);
        backend.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn prestage_switch_and_close_cancel_and_drain_worker() {
        let (temp, backend, session_id, track) = playback_fixture().await;
        let (cache, _) = cache_successor_tone(&backend, temp.path(), track).await;
        backend
            .set_queue(session_id, vec![track; 2], 0, false)
            .await
            .unwrap();
        let (fence, cancel) = stage_for_test(&backend).await;
        wait_staged(&backend, &fence).await;
        let worker = backend
            .session
            .lock()
            .await
            .as_ref()
            .unwrap()
            .successor_worker
            .clone();
        let permit = worker.clone().acquire_owned().await.unwrap();
        // Emulate an in-flight cache verification; switching must cancel the slot
        // and wait for the worker before releasing the old profile lock.
        let next = backend.create_profile("Other profile".into()).unwrap();
        let switching = tokio::spawn({
            let backend = backend.clone();
            async move { backend.switch_profile(next.profile_id).await }
        });
        tokio::time::timeout(std::time::Duration::from_secs(5), cancel.cancelled())
            .await
            .unwrap();
        assert!(!switching.is_finished());
        drop(permit);
        let switched = tokio::time::timeout(std::time::Duration::from_secs(5), switching)
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_ne!(switched.context.session_id, session_id);
        assert!(
            backend
                .session
                .lock()
                .await
                .as_ref()
                .unwrap()
                .staged_successor
                .is_none()
        );
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            while cache.clear_unpinned().unwrap() == 0 {
                tokio::time::sleep(std::time::Duration::from_millis(5)).await;
            }
        })
        .await
        .unwrap();
        backend.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn prestage_close_while_worker_waits_for_session_lock() {
        let (temp, backend, session_id, track) = playback_fixture().await;
        cache_successor_tone(&backend, temp.path(), track).await;
        backend
            .set_queue(session_id, vec![track; 2], 0, false)
            .await
            .unwrap();
        let mut guard = backend.session.lock().await;
        let session = guard.as_mut().unwrap();
        session.reserve_queue_item().unwrap();
        session.playback_id = Some(Uuid::new_v4());
        backend.stage_successor(session);
        let cancel = session.staged_successor.as_ref().unwrap().cancel.clone();
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            while session.successor_worker.available_permits() != 0 {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        tokio::time::timeout(std::time::Duration::from_secs(5), session.close_playback())
            .await
            .unwrap()
            .unwrap();
        assert!(cancel.is_cancelled());

        assert!(session.staged_successor.is_none());
        drop(guard);
        backend.shutdown().await.unwrap();
    }

    #[cfg(not(target_os = "android"))]
    #[tokio::test]
    #[ignore = "requires explicitly configured audio output; run with isolated ALSA null device"]
    async fn prestage_real_engine_adopts_ready_duplicate_without_predecessor_end() {
        let (temp, backend, session_id, track) = playback_fixture().await;
        let (cache, key) = cache_successor_tone(&backend, temp.path(), track).await;
        backend
            .set_queue(session_id, vec![track; 2], 0, false)
            .await
            .unwrap();
        let engine = vault_media::PlaybackEngine::open().unwrap();
        let (fence, mut states) = {
            let mut guard = backend.session.lock().await;
            let session = guard.as_mut().unwrap();
            session.reserve_queue_item().unwrap();
            let lease = cache.acquire_for_playback(&key).unwrap().unwrap();
            let states = engine.state_changes();
            let playback_id = engine
                .play_input_identified(
                    vault_media::PlaybackMetadata {
                        track_id: track,
                        title: "Tone".into(),
                        performer: String::new(),
                        duration_ms: 1000,
                    },
                    vault_media::PlaybackInput::Cached(lease),
                )
                .unwrap();
            session.playback = Some(engine);
            session.playback_id = Some(playback_id);
            backend.stage_successor(session);
            (
                session.staged_successor.as_ref().unwrap().fence.clone(),
                states,
            )
        };
        wait_staged(&backend, &fence).await;
        let transition = backend
            .session
            .lock()
            .await
            .as_ref()
            .unwrap()
            .staged_successor
            .as_ref()
            .unwrap()
            .armed
            .as_ref()
            .unwrap()
            .transition
            .clone();
        let new_playback_id = transition.playback_id();
        assert_ne!(new_playback_id, fence.playback_id);
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            loop {
                let state = states.borrow_and_update().clone();
                assert!(!matches!(state, vault_media::PlaybackState::Ended { playback_id, .. } if playback_id == fence.playback_id));
                assert!(!transition.is_cancelled());
                if transition.is_adopted() {
                    let page = backend.playback_queue(session_id, 0, 10).await.unwrap();
                    assert_eq!(page.info.position, Some(1));
                    assert_eq!(backend.session.lock().await.as_ref().unwrap().playback_id, Some(new_playback_id));
                }
                if matches!(state, vault_media::PlaybackState::Ended { playback_id, .. } if playback_id == new_playback_id) { break; }
                states.changed().await.unwrap();
            }
        }).await.unwrap();
        assert!(transition.is_adopted());
        assert!(
            backend
                .session
                .lock()
                .await
                .as_ref()
                .unwrap()
                .staged_successor
                .is_none()
        );
        backend.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn replacement_rejects_queue_edit_during_context_lookup() {
        let (_temp, backend, session_id, track) = playback_fixture().await;
        let queue = backend
            .set_queue(session_id, vec![track], 0, false)
            .await
            .unwrap();
        let fence = backend.queue_replacement_fence(session_id).await.unwrap();
        let edited = backend
            .edit_queue(
                session_id,
                queue.queue_id,
                queue.revision,
                QueueAction::Append {
                    track_ids: vec![track],
                    next: false,
                },
            )
            .await
            .unwrap();
        let error = backend
            .set_queue_fenced(session_id, vec![track], 0, false, fence)
            .await
            .unwrap_err();
        assert_eq!(error.code, ErrorCode::Conflict);
        let error = backend
            .queue_context_ids(session_id, vec![track], Some(track), false, fence)
            .await
            .unwrap_err();
        assert_eq!(error.code, ErrorCode::Conflict);
        let page = backend.playback_queue(session_id, 0, 10).await.unwrap();
        assert_eq!(page.info.revision, edited.revision);
        assert_eq!(page.track_ids, vec![track, track]);
        backend.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn fresh_shuffled_queue_keeps_all_occurrences_after_selected() {
        let (_temp, backend, session_id, tracks) = playback_fixture_with_count(3).await;
        let initial = backend
            .set_queue(session_id, tracks.clone(), 0, false)
            .await
            .unwrap();
        let shuffled = backend
            .edit_queue(
                session_id,
                initial.queue_id,
                initial.revision,
                QueueAction::Shuffle { enabled: true },
            )
            .await
            .unwrap();
        backend
            .edit_queue(
                session_id,
                shuffled.queue_id,
                shuffled.revision,
                QueueAction::Repeat {
                    mode: RepeatMode::Queue,
                },
            )
            .await
            .unwrap();
        for count in [100, 10_000, 100_000] {
            let ids: Vec<_> = (0..count).map(|i| tracks[i % tracks.len()]).collect();
            let selected = count - 1;
            let queue = backend
                .set_queue(session_id, ids.clone(), selected as u32, false)
                .await
                .unwrap();
            assert_eq!(queue.total, count);
            assert_eq!(queue.position, Some(0));
            assert_eq!(queue.current_track_id, Some(ids[selected]));
            assert_eq!(queue.repeat, RepeatMode::Queue);
            let guard = backend.session.lock().await;
            let q = &guard.as_ref().unwrap().queue;
            assert_eq!(q.order[0], selected);
            let mut ranks = q.order.as_ref().clone();
            ranks.sort_unstable();
            assert!(ranks.into_iter().eq(0..count));
            assert!(
                q.tracks
                    .iter()
                    .zip(q.order.iter())
                    .all(|(id, rank)| *id == ids[*rank])
            );
        }
        backend.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn stop_before_decoder_creation_cancels_reserved_and_delayed_playback() {
        let (_temp, backend, session_id, track) = playback_fixture().await;
        let generation = backend.queue_replacement_fence(session_id).await.unwrap();
        // Hold the continuation at the exact boundary between queue publication
        // and source resolution; no hardware or scheduling sleeps are needed.
        let (queue, pending) = backend
            .replace_queue(session_id, vec![track], 0, true, generation)
            .await
            .unwrap();
        let pending = pending.unwrap();
        let delayed = backend.queue_replacement_fence(session_id).await.unwrap();
        assert!(!pending.cancel.is_cancelled());
        assert!(matches!(
            backend
                .control_playback(session_id, PlaybackAction::Stop)
                .await
                .unwrap(),
            vault_media::PlaybackState::Idle
        ));
        assert!(pending.cancel.is_cancelled());
        assert_eq!(
            backend
                .play_queue_item(session_id, pending)
                .await
                .unwrap_err()
                .code,
            ErrorCode::Cancelled
        );
        // A queue lookup started before Stop must not allocate a new ticket.
        assert_eq!(
            backend
                .replace_queue(session_id, vec![track], 0, true, delayed)
                .await
                .err()
                .unwrap()
                .code,
            ErrorCode::Cancelled
        );
        let stopped = backend.playback_queue(session_id, 0, 10).await.unwrap();
        assert_eq!(stopped.info.queue_id, queue.queue_id);
        assert_eq!(stopped.info.current_track_id, Some(track));
        // A new explicit request made after Stop can reserve the same track.
        let generation = backend.queue_replacement_fence(session_id).await.unwrap();
        let (_, fresh) = backend
            .replace_queue(session_id, vec![track], 0, true, generation)
            .await
            .unwrap();
        assert!(!fresh.unwrap().cancel.is_cancelled());
        backend.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn disconnect_fences_pending_navigation_and_late_natural_end() {
        let (_temp, backend, session_id, track) = playback_fixture().await;
        let generation = backend.queue_replacement_fence(session_id).await.unwrap();
        let (_, pending) = backend
            .replace_queue(session_id, vec![track, track], 0, true, generation)
            .await
            .unwrap();
        let pending = pending.unwrap();
        let playback_id = Uuid::new_v4();
        backend.session.lock().await.as_mut().unwrap().playback_id = Some(playback_id);
        backend.disconnect(session_id).await.unwrap();
        assert!(pending.cancel.is_cancelled());
        assert_eq!(
            backend
                .advance_queue(session_id, true, None, Some(pending.ticket))
                .await
                .unwrap_err()
                .code,
            ErrorCode::Cancelled
        );
        assert_eq!(
            backend
                .advance_queue(session_id, true, Some(playback_id), None)
                .await
                .unwrap_err()
                .code,
            ErrorCode::Conflict
        );
        assert_eq!(
            backend
                .playback_queue(session_id, 0, 10)
                .await
                .unwrap()
                .info
                .position,
            Some(0)
        );
        backend.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn repeated_navigation_reserves_each_occurrence_before_resolution() {
        let (_temp, backend, session_id, track) = playback_fixture().await;
        backend
            .set_queue(session_id, vec![track, track, track], 0, false)
            .await
            .unwrap();
        let first = backend
            .reserve_navigation(session_id, PlaybackAction::Next, None)
            .await
            .unwrap()
            .unwrap();
        let second = backend
            .reserve_navigation(session_id, PlaybackAction::Next, None)
            .await
            .unwrap()
            .unwrap();
        assert!(first.cancel.is_cancelled());
        assert!(!second.cancel.is_cancelled());
        assert_eq!(
            backend
                .playback_queue(session_id, 0, 10)
                .await
                .unwrap()
                .info
                .position,
            Some(2)
        );
        backend
            .control_playback(session_id, PlaybackAction::Stop)
            .await
            .unwrap();
        assert!(second.cancel.is_cancelled());
        backend.shutdown().await.unwrap();
    }

    #[test]
    fn checkpoint_restores_occurrences_and_history_without_starting_audio() {
        let temp = tempfile::tempdir().unwrap();
        let profiles = ProfileStore::at(temp.path()).unwrap();
        let profile = profiles.create("Listening".into()).unwrap();
        let lease = profiles.acquire(profile.profile_id).unwrap();
        let duplicate = Uuid::new_v4();
        let mut queue = Queue {
            id: Uuid::new_v4(),
            tracks: Arc::new(vec![duplicate, Uuid::new_v4(), duplicate, Uuid::new_v4()]),
            position: Some(1),
            ..Queue::default()
        };
        queue.edit(QueueAction::Shuffle { enabled: true }).unwrap();
        PlaybackPreferences {
            repeat: RepeatMode::Queue,
            shuffle: true,
            crossfade_ms: 0,
            normalization: false,
        }
        .save(&lease)
        .unwrap();
        queue.save_checkpoint(&lease).unwrap();
        let mut restored = Queue::load_preferences(&lease);
        assert_eq!(restored.tracks, queue.tracks);
        assert_eq!(restored.position, queue.position);
        assert_eq!(restored.repeat, RepeatMode::Queue);
        assert!(restored.shuffle);
        assert_ne!(restored.id, queue.id);
        restored
            .edit(QueueAction::Shuffle { enabled: false })
            .unwrap();
        assert_eq!(restored.tracks[0], duplicate);
        assert_eq!(restored.tracks[2], duplicate);
        // Invalid occurrence indexes must not prevent opening the profile.
        std::fs::write(
            lease.directory().join("playback-queue.v1.json"),
            br#"{"tracks":[],"order":[],"position":9}"#,
        )
        .unwrap();
        assert!(Queue::load_preferences(&lease).tracks.is_empty());
        std::fs::write(
            lease.directory().join("playback-preferences.v1.json"),
            b"interrupted",
        )
        .unwrap();
        assert_eq!(Queue::load_preferences(&lease).repeat, RepeatMode::Off);
    }
    #[test]
    fn shuffle_roundtrip_preserves_history_and_duplicate_occurrences() {
        let mut ids: Vec<_> = (0..20).map(|_| Uuid::new_v4()).collect();
        ids[7] = ids[6];
        let mut q = Queue {
            tracks: Arc::new(ids.clone()),
            position: Some(3),
            ..Queue::default()
        };
        q.edit(QueueAction::Shuffle { enabled: true }).unwrap();
        assert_eq!(&q.tracks[..4], &ids[..4]);
        let mut sorted = q.tracks.as_ref().clone();
        sorted.sort();
        let mut original = ids.clone();
        original.sort();
        assert_eq!(sorted, original);
        q.edit(QueueAction::Shuffle { enabled: false }).unwrap();
        assert_eq!(q.tracks.as_ref(), &ids);
        assert_eq!(q.position, Some(3));
    }
    #[test]
    fn toggling_after_navigation_preserves_history_and_restores_only_unplayed_occurrences() {
        let ids: Vec<_> = (0..24).map(|_| Uuid::new_v4()).collect();
        let mut q = Queue {
            tracks: Arc::new(ids),
            position: Some(2),
            ..Queue::default()
        };
        q.edit(QueueAction::Shuffle { enabled: true }).unwrap();
        q.position = Some(9);
        let history = q.tracks[..10].to_vec();
        q.edit(QueueAction::Remove { index: 15 }).unwrap();
        q.edit(QueueAction::Append {
            track_ids: vec![Uuid::new_v4()],
            next: true,
        })
        .unwrap();
        q.edit(QueueAction::Shuffle { enabled: false }).unwrap();
        assert_eq!(&q.tracks[..10], history);
        assert!(q.order[10..].windows(2).all(|pair| pair[0] < pair[1]));
        let ranks: std::collections::BTreeSet<_> = q.order.iter().copied().collect();
        assert_eq!(ranks.len(), q.tracks.len());
        assert_eq!(ranks.last(), Some(&(q.tracks.len() - 1)));
    }
    #[test]
    fn empty_and_finished_queue_can_start_again() {
        let mut q = Queue::default();
        assert_eq!(next_position(&q, true, false, |_| true), None);
        q.tracks = Arc::new(vec![Uuid::new_v4(), Uuid::new_v4()]);
        assert_eq!(next_position(&q, true, false, |_| true), Some(0));
    }
    #[test]
    fn reorder_preserves_current_occurrence_and_rejects_stale_indices() {
        let ids = vec![Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4()];
        let mut queue = Queue {
            tracks: Arc::new(ids.clone()),
            position: Some(1),
            ..Queue::default()
        };
        assert!(!queue.edit(QueueAction::Move { from: 0, to: 2 }).unwrap());
        assert_eq!(queue.info().current_track_id, Some(ids[1]));
        assert_eq!(queue.position, Some(0));
        assert!(queue.edit(QueueAction::Remove { index: 9 }).is_err());
        assert!(queue.edit(QueueAction::Remove { index: 0 }).unwrap());
        assert_eq!(queue.info().current_track_id, Some(ids[2]));
    }
    #[test]
    fn repeat_skips_deleted_and_track_repeat_only_applies_at_end() {
        let ids = vec![Uuid::new_v4(), Uuid::new_v4()];
        let mut q = Queue {
            tracks: Arc::new(ids.clone()),
            position: Some(1),
            repeat: RepeatMode::Queue,
            ..Queue::default()
        };
        assert_eq!(next_position(&q, true, true, |_| true), Some(0));
        assert_eq!(next_position(&q, true, true, |_| false), None);
        q.repeat = RepeatMode::Track;
        assert_eq!(next_position(&q, true, true, |_| true), Some(1));
        assert_eq!(next_position(&q, true, false, |_| true), None);
        q.position = Some(0);
        q.repeat = RepeatMode::Off;
        assert_eq!(next_position(&q, false, false, |_| true), None);
    }

    #[test]
    fn batched_navigation_preserves_legacy_order_for_all_small_queues() {
        for count in 0..=8 {
            let tracks = (0..count)
                .map(|i| Uuid::from_u128(1 + i as u128))
                .collect::<Vec<_>>();
            for mask in 0..(1usize << count) {
                for p in 0..=count {
                    for repeat in [RepeatMode::Off, RepeatMode::Queue, RepeatMode::Track] {
                        for forward in [false, true] {
                            for ended in [false, true] {
                                let position = (p < count).then_some(p);
                                let queue = Queue {
                                    tracks: Arc::new(tracks.clone()),
                                    position,
                                    repeat,
                                    ..Queue::default()
                                };
                                let exists =
                                    |id: &Uuid| (mask & (1 << (id.as_u128() as usize - 1))) != 0;
                                let reference = next_position(&queue, forward, ended, exists);
                                let extra =
                                    ended && repeat == RepeatMode::Track && position.is_some();
                                let observed = (0..count + usize::from(extra))
                                    .filter_map(|step| {
                                        navigation_candidate(
                                            count, position, repeat, forward, extra, step,
                                        )
                                    })
                                    .find(|index| exists(&tracks[*index]));
                                assert_eq!(
                                    observed, reference,
                                    "count={count} mask={mask} position={position:?} repeat={repeat:?} forward={forward} ended={ended}",
                                );
                            }
                        }
                    }
                }
            }
        }
    }

    #[tokio::test]
    async fn deferred_checkpoint_flushes_latest_snapshot_and_preferences() {
        let temp = tempfile::tempdir().unwrap();
        let store = ProfileStore::at(temp.path()).unwrap();
        let id = store.create("Queue checkpoint".into()).unwrap().profile_id;
        let lease = store.acquire(id).unwrap();
        let mut queue = Queue::load_preferences(&lease);
        let duplicate = Uuid::new_v4();
        queue.tracks = Arc::new(vec![duplicate; 100_000]);
        queue.order = Arc::new((0..100_000).collect());
        queue.repeat = RepeatMode::Queue;
        queue.shuffle = true;
        for position in 0..128 {
            queue.position = Some(position);
            queue.checkpoint(&lease);
        }
        queue.finish_checkpoint().await.unwrap();
        let saved: QueueCheckpoint = serde_json::from_slice(
            &std::fs::read(lease.directory().join("playback-queue.v1.json")).unwrap(),
        )
        .unwrap();
        assert_eq!(saved.position, Some(127));
        assert_eq!(saved.tracks.len(), 100_000);
        assert_eq!(saved.tracks[99_999], duplicate);
        assert!(saved.order.iter().copied().eq(0..100_000));
        let prefs: PlaybackPreferences = serde_json::from_slice(
            &std::fs::read(lease.directory().join("playback-preferences.v1.json")).unwrap(),
        )
        .unwrap();
        assert_eq!(prefs.repeat, RepeatMode::Queue);
        assert!(prefs.shuffle);
        assert!(saved.preferences.unwrap().shuffle);
        // The checkpoint is authoritative even when the old preferences file
        // was not updated before an interruption.
        PlaybackPreferences::default().save(&lease).unwrap();
        let restored = Queue::load_preferences(&lease);
        assert!(restored.shuffle);
        assert_eq!(restored.repeat, RepeatMode::Queue);
        assert_eq!(restored.position, Some(127));
    }
}
