use crate::service::{durable_local_edit, media_cache_key};
use crate::*;
use serde::{Deserialize, Serialize};
use std::{path::PathBuf, sync::Arc};
use tokio::sync::Mutex;
use tokio_util::sync::CancellationToken;
use uuid::Uuid;
use vault_db::{Binding, Database};
use vault_protocol::{Record, VaultInit, encode_text};
use vault_security::{OsSecrets, Profile, ProfileLease, ProfileStore, SecretStore};
use vault_sync::{ProjectionReader, RuntimeMode, SyncEngine};
use vault_telegram::{
    AuthInput, AuthStatus, ChannelInfo, TdClient, TdParameters, TdTransport, Telegram,
};
use zeroize::Zeroizing;
mod artwork;
mod audio_controls;
pub use audio_controls::EqualizerStatus;
mod intelligence_stats;
mod lyrics;
pub use intelligence_stats::SmartPlaylistResult;
mod queue;
mod runtime;
mod storage;
mod thumbnail_disk;
mod waveform;
pub use artwork::{ArtworkData, ArtworkFile};
pub use queue::{QueueAction, QueueInfo, QueuePage, RepeatMode};
pub use runtime::{CreationInfo, SessionInfo};
pub use storage::StorageUsage;

#[derive(Debug, Clone, Serialize, Deserialize, schemars::JsonSchema)]
pub struct AccountInfo {
    #[schemars(with = "String")]
    pub user_id: vault_domain::UserId,
    pub display_name: String,
}
/// Per-profile playback effects. These are device-local presentation settings,
/// not shared vault state. Zero crossfade preserves sample-exact gapless.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AudioEffects {
    pub crossfade_ms: u32,
    pub normalization: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, schemars::JsonSchema)]
pub struct ProjectionSnapshot {
    pub context: Context,
    /// Subscribe before requesting. Ignore events <= this sequence; later
    /// invalidations may overlap the snapshot and must be applied idempotently.
    pub event_sequence: String,
    pub cursor: String,
    pub state: vault_domain::State,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct ProfileConfig {
    schema: u32,
    device_id: String,
    api_id: Option<i32>,
    binding: Option<Binding>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    init_message_id: Option<vault_domain::MessageId>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    discovery_hints: Vec<vault_telegram::SavedVault>,
    creation: Option<CreateIntent>,
    #[serde(default = "default_cache_quota")]
    cache_quota_bytes: u64,
}
fn default_cache_quota() -> u64 {
    10 * 1024 * 1024 * 1024
}
impl ProfileConfig {
    fn saved_discovery_hint(
        &self,
        owner: vault_domain::UserId,
    ) -> Option<vault_telegram::SavedVault> {
        self.binding
            .filter(|binding| binding.owner_id == owner)
            .map(|binding| vault_telegram::SavedVault {
                chat_id: binding.chat_id,
                owner_id: binding.owner_id,
                vault_id: binding.vault_id,
                init_message_id: self.init_message_id,
            })
            .or_else(|| {
                self.discovery_hints
                    .iter()
                    .rev()
                    .find(|hint| hint.owner_id == owner)
                    .copied()
            })
    }
    fn remember_discovered_vault(&mut self, candidate: &vault_telegram::VaultCandidate) {
        self.discovery_hints
            .retain(|hint| hint.chat_id != candidate.channel.chat_id);
        self.discovery_hints.push(vault_telegram::SavedVault {
            chat_id: candidate.channel.chat_id,
            owner_id: candidate.channel.owner_id,
            vault_id: candidate.init.vault_id,
            init_message_id: Some(candidate.init_message_id),
        });
        // backend.json has a 16 KiB read limit. Keep this optional lookup cache
        // small; the selected binding's marker is stored independently.
        if self.discovery_hints.len() > 40 {
            self.discovery_hints.remove(0);
        }
        if self.binding.is_some_and(|b| {
            b.chat_id == candidate.channel.chat_id
                && b.vault_id == candidate.init.vault_id
                && b.owner_id == candidate.channel.owner_id
        }) {
            self.init_message_id = Some(candidate.init_message_id);
        }
    }
    fn fresh() -> Self {
        Self {
            schema: 2,
            device_id: Uuid::new_v4().to_string(),
            api_id: None,
            binding: None,
            init_message_id: None,
            discovery_hints: Vec::new(),
            creation: None,
            cache_quota_bytes: default_cache_quota(),
        }
    }
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
enum CreateStage {
    CreatingUnknown,
    ChannelCreated,
    InitUnknown,
    Initialized,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct CreateIntent {
    vault_id: Uuid,
    stage: CreateStage,
    chat_id: Option<vault_domain::ChatId>,
}
struct NativeSession {
    epoch: Uuid,
    client: TdClient,
    transport: TdTransport,
    activated: bool,
    cancel: CancellationToken,
    watcher: Option<tokio::task::JoinHandle<()>>,
}
impl Drop for NativeSession {
    fn drop(&mut self) {
        self.cancel.cancel();
        if let Some(watcher) = self.watcher.take() {
            watcher.abort();
        }
    }
}
struct Session {
    queue: queue::Queue,
    staged_successor: Option<queue::StagedSuccessor>,
    successor_worker: Arc<tokio::sync::Semaphore>,
    playback_id: Option<Uuid>,
    playback_ticket: Uuid,
    playback_cancel: CancellationToken,
    jobs: crate::jobs::JobRegistry,
    lease: ProfileLease,
    config: ProfileConfig,
    native: Option<NativeSession>,
    service: Option<VaultService>,
    reader: Option<ProjectionReader>,
    repair_required: bool,
    transport_closing: bool,
    cache: vault_media::CacheManager,
    waveform_cache: Arc<std::sync::Mutex<waveform::WaveformCache>>,
    playback: Option<vault_media::PlaybackEngine>,
    listening_writer: Option<tokio::task::JoinHandle<()>>,
    playback_volume: f32,
    equalizer_config: vault_media::EqualizerConfig,
    restore_pending: bool,
    context: Context,
}
struct PendingPlayback {
    track_id: Uuid,
    ticket: Uuid,
    cancel: CancellationToken,
}
struct ClosingPlayback {
    engine: Option<vault_media::PlaybackEngine>,
    writer: Option<tokio::task::JoinHandle<()>>,
}
impl ClosingPlayback {
    async fn close(self) -> Result<(), ApiError> {
        let playback_result = if let Some(engine) = self.engine {
            tokio::task::spawn_blocking(move || drop(engine))
                .await
                .map_err(|_| ApiError::new(ErrorCode::Internal))
        } else {
            Ok(())
        };
        // The writer drains the final occurrence before the profile lease is released.
        let writer_result = if let Some(writer) = self.writer {
            writer.await.map_err(|_| ApiError::new(ErrorCode::Internal))
        } else {
            Ok(())
        };
        playback_result.and(writer_result)
    }
}
impl Session {
    fn take_playback(&mut self) -> ClosingPlayback {
        self.settle_staged_successor(true);
        ClosingPlayback {
            engine: self.playback.take(),
            writer: self.listening_writer.take(),
        }
    }
    async fn close_playback(&mut self) -> Result<(), ApiError> {
        self.take_playback().close().await
    }
    fn invalidate_playback(&mut self) {
        self.settle_staged_successor(true);
        if let Some(engine) = &self.playback {
            engine.cancel_end_of_track_timer();
        }
        self.playback_cancel.cancel();
        self.staged_successor = None;
        self.playback_ticket = Uuid::new_v4();
        self.playback_id = None;
        self.restore_pending = false;
    }
    fn checkpoint_playback_progress(&mut self) {
        if let Some(sample) = self.playback.as_ref().and_then(|engine| engine.progress())
            && self.playback_id == Some(sample.playback_id)
        {
            self.queue
                .record_progress(sample.position_ms, sample.duration_ms);
        }
    }
    fn check_playback_generation(&self, expected: Uuid) -> Result<(), ApiError> {
        if self.playback_ticket != expected {
            return Err(ApiError::new(ErrorCode::Cancelled));
        }
        Ok(())
    }
    fn reserve_queue_item(&mut self) -> Option<PendingPlayback> {
        let track_id = self.queue.info().current_track_id?;
        self.invalidate_playback();
        self.playback_cancel = CancellationToken::new();
        Some(PendingPlayback {
            track_id,
            ticket: self.playback_ticket,
            cancel: self.playback_cancel.clone(),
        })
    }
}
#[derive(Clone)]
pub struct Backend {
    job_access: Arc<std::sync::Mutex<Option<(Context, crate::jobs::JobRegistry)>>>,
    import_resolver: Option<Arc<dyn crate::ImportResolver>>,
    store: Arc<ProfileStore>,
    secrets: Arc<dyn SecretStore + Send + Sync>,
    playback_platform: Option<Arc<dyn vault_media::PlaybackPlatform>>,
    native_path: PathBuf,
    events: EventBus,
    session: Arc<Mutex<Option<Session>>>,
    // Separate from session: closing jobs must let their stale calls acquire
    // session and fail, while another switch/shutdown waits for the full close.
    session_transition: Arc<Mutex<()>>,
    waveform_worker: Arc<tokio::sync::Semaphore>,
}
impl Backend {
    pub fn new(store: ProfileStore, native_path: impl Into<PathBuf>) -> Self {
        Self::with_secrets(store, native_path, Arc::new(OsSecrets))
    }
    /// Supply the native platform's secure storage. The provider runs on blocking
    /// workers, never on a Tokio executor or the Android UI thread.
    pub fn with_secrets(
        store: ProfileStore,
        native_path: impl Into<PathBuf>,
        secrets: Arc<dyn SecretStore + Send + Sync>,
    ) -> Self {
        Self {
            job_access: Arc::new(std::sync::Mutex::new(None)),
            import_resolver: None,
            store: Arc::new(store),
            secrets,
            playback_platform: None,
            native_path: native_path.into(),
            events: EventBus::default(),
            session: Arc::new(Mutex::new(None)),
            session_transition: Arc::new(Mutex::new(())),
            waveform_worker: Arc::new(tokio::sync::Semaphore::new(1)),
        }
    }
    pub fn default_backend() -> Result<Self, ApiError> {
        Self::default_backend_with_resources(None)
    }
    pub fn default_backend_with_resources(
        resources: Option<&std::path::Path>,
    ) -> Result<Self, ApiError> {
        let store = match std::env::var_os("KIYORA_DATA_DIR") {
            Some(path) => ProfileStore::at(path)?,
            None => ProfileStore::default_location()?,
        };
        Ok(Self::new(
            store,
            crate::native_location::resolve(resources)?,
        ))
    }
    pub fn with_playback_platform(
        mut self,
        platform: Arc<dyn vault_media::PlaybackPlatform>,
    ) -> Self {
        self.playback_platform = Some(platform);
        self
    }
    pub fn events(&self) -> EventBus {
        self.events.clone()
    }
    pub fn with_import_resolver(mut self, resolver: Arc<dyn crate::ImportResolver>) -> Self {
        self.import_resolver = Some(resolver);
        self
    }
    pub fn subscribe_events(&self) -> tokio::sync::broadcast::Receiver<BackendEvent> {
        self.events.subscribe()
    }
    pub fn profiles(&self) -> Result<Vec<Profile>, ApiError> {
        self.store.list().map_err(Into::into)
    }
    pub fn active_profile_id(&self) -> Result<Option<Uuid>, ApiError> {
        self.store.active_profile().map_err(Into::into)
    }
    pub fn create_profile(&self, label: String) -> Result<Profile, ApiError> {
        self.store.create(label).map_err(Into::into)
    }
    pub async fn rename_profile(&self, id: Uuid, label: String) -> Result<Profile, ApiError> {
        let _transition = self.session_transition.lock().await;
        let mut guard = self.session.lock().await;
        if let Some(session) = guard.as_mut().filter(|s| s.context.profile_id == id) {
            return Ok(session.lease.rename(label)?);
        }
        drop(guard);
        Ok(self.store.acquire(id)?.rename(label)?)
    }
    pub async fn delete_profile(&self, id: Uuid) -> Result<Option<Status>, ApiError> {
        let transition = self.session_transition.clone().lock_owned().await;
        let backend = self.clone();
        tokio::spawn(async move {
            let _transition = transition;
            if backend.context().await.is_some_and(|c| c.profile_id == id) {
                backend.shutdown_inner().await?;
            }
            let store = backend.store.clone();
            let secrets = backend.secrets.clone();
            tokio::task::spawn_blocking(move || store.delete(id, secrets.as_ref()))
                .await
                .map_err(|_| ApiError::new(ErrorCode::Internal))??;
            if backend.context().await.is_some() {
                return backend.runtime_status().await.map(Some);
            }
            match backend.store.list()?.first() {
                Some(profile) => backend
                    .switch_profile_inner(profile.profile_id)
                    .await
                    .map(Some),
                None => Ok(None),
            }
        })
        .await
        .map_err(|_| ApiError::new(ErrorCode::Internal))?
    }
    pub async fn context(&self) -> Option<Context> {
        self.session
            .lock()
            .await
            .as_ref()
            .map(|s| s.context.clone())
    }
    pub async fn switch_profile(&self, id: Uuid) -> Result<Status, ApiError> {
        let transition = self.session_transition.clone().lock_owned().await;
        let backend = self.clone();
        // Once accepted, finish closing/publishing even if the IPC waiter goes
        // away. The transition lock belongs to the worker until it is complete.
        tokio::spawn(async move {
            let _transition = transition;
            backend.switch_profile_inner(id).await
        })
        .await
        .map_err(|_| ApiError::new(ErrorCode::Internal))?
    }
    async fn switch_profile_inner(&self, id: Uuid) -> Result<Status, ApiError> {
        if self
            .context()
            .await
            .is_some_and(|context| context.profile_id == id)
        {
            return self.runtime_status().await;
        }
        // Acquire the new process lock and validate its durable binding before closing
        // the current account, so a failed switch leaves the old session usable.
        let store = self.store.clone();
        let (lease, config, reader, cache, repair_required, jobs, equalizer_config) =
            tokio::task::spawn_blocking(move || {
                let lease = store.acquire(id)?;
                vault_media::CacheManager::recover_profile_quota(
                    &lease.cache_path(),
                    &lease.directory().join("backend.json"),
                )?;
                let config = load_config(&lease)?;
                save_config(&lease, &config)?;
                crate::recovery::resume_install(&lease.database_path())?;
                let mut repair_required = false;
                let reader = match config.binding {
                    Some(binding) => {
                        match Database::open(lease.database_path(), binding).and_then(|db| {
                            db.validate()?;
                            Ok(db)
                        }) {
                            Ok(db) => Some(ProjectionReader::new(db)),
                            Err(error) if error.is_corruption() => {
                                repair_required = true;
                                None
                            }
                            Err(error) => return Err(error.into()),
                        }
                    }
                    None => None,
                };
                let cache =
                    vault_media::CacheManager::open(lease.cache_path(), config.cache_quota_bytes)
                        .map_err(ApiError::from)?;
                let jobs = crate::jobs::JobRegistry::open(lease.directory().join("jobs"))?;
                let equalizer_config = audio_controls::load_equalizer(&lease);
                Ok::<_, ApiError>((
                    lease,
                    config,
                    reader,
                    cache,
                    repair_required,
                    jobs,
                    equalizer_config,
                ))
            })
            .await
            .map_err(|_| ApiError::new(ErrorCode::Internal))??;
        let old = {
            let mut guard = self.session.lock().await;
            if let Some(session) = guard.as_mut() {
                session.settle_staged_successor(true);
            }
            guard.take()
        };
        *self
            .job_access
            .lock()
            .map_err(|_| ApiError::new(ErrorCode::Internal))? = None;
        if let Some(old) = old {
            close_session(old).await?;
        }
        self.store.set_active_profile(id)?;
        let context = Context {
            profile_id: id,
            session_id: Uuid::new_v4(),
            vault_id: config.binding.map(|b| b.vault_id),
        };
        let api_id = config.api_id;
        let status = Status {
            context: context.clone(),
            mode: RuntimeMode::AuthRequired,
            vault: None,
        };
        let queue = queue::Queue::load_preferences(&lease);
        let playback_volume = queue.volume();
        let restore_pending = queue.info().current_track_id.is_some();
        let session = Session {
            queue,
            staged_successor: None,
            successor_worker: Arc::new(tokio::sync::Semaphore::new(1)),
            playback_id: None,
            playback_ticket: Uuid::nil(),
            playback_cancel: CancellationToken::new(),
            jobs,
            lease,
            config,
            native: None,
            service: None,
            reader,
            repair_required,
            transport_closing: false,
            cache,
            waveform_cache: Arc::new(std::sync::Mutex::new(waveform::WaveformCache::default())),
            playback: None,
            listening_writer: None,
            playback_volume,
            equalizer_config,
            restore_pending,
            context: context.clone(),
        };
        *self
            .job_access
            .lock()
            .map_err(|_| ApiError::new(ErrorCode::Internal))? =
            Some((context.clone(), session.jobs.clone()));
        *self.session.lock().await = Some(session);
        self.events
            .emit(&context, EventData::Runtime(status.clone()));
        if repair_required {
            self.events.emit(
                &context,
                EventData::Warning(ApiError::new(ErrorCode::DatabaseCorrupt)),
            );
        }
        // Restore TDLib only when this profile already has an OS-protected API hash.
        // A missing key keeps SQLite readable and asks for explicit authentication.
        if let Some(api_id) = api_id {
            let item = format!("{id}:api-hash");
            let secrets = self.secrets.clone();
            let hash = tokio::task::spawn_blocking(move || secrets.get(&item))
                .await
                .map_err(|_| ApiError::new(ErrorCode::Internal))
                .and_then(|value| value.map_err(ApiError::from));
            match hash {
                Ok(Some(hash)) => {
                    let auth = self
                        .connect_native(
                            context.session_id,
                            api_id,
                            Zeroizing::new(String::from_utf8_lossy(&hash).into_owned()),
                        )
                        .await;
                    if let Err(error) = auth {
                        // Native or secure-storage restoration failures must not
                        // hide the already opened local projection and cache.
                        self.events.emit(&context, EventData::Warning(error));
                    }
                }
                Ok(None) => self.events.emit(
                    &context,
                    EventData::Warning(ApiError::new(ErrorCode::SecureStorageUnavailable)),
                ),
                Err(error) => self.events.emit(&context, EventData::Warning(error)),
            }
        }
        self.runtime_status().await
    }
    pub async fn restore_active_profile(&self) -> Result<Option<Status>, ApiError> {
        let transition = self.session_transition.clone().lock_owned().await;
        let backend = self.clone();
        tokio::spawn(async move {
            let _transition = transition;
            // Resolve selection under the same gate as profile switching. A late
            // WebView bootstrap must not restore an earlier selected profile.
            if backend.context().await.is_some() {
                return backend.runtime_status().await.map(Some);
            }
            let store = backend.store.clone();
            let secrets = backend.secrets.clone();
            // Retry any interrupted local removal without preventing other profiles from opening.
            let _ =
                tokio::task::spawn_blocking(move || store.resume_deletions(secrets.as_ref())).await;
            match backend.store.active_profile()? {
                Some(id) => backend.switch_profile_inner(id).await.map(Some),
                None => Ok(None),
            }
        })
        .await
        .map_err(|_| ApiError::new(ErrorCode::Internal))?
    }
    pub async fn runtime_status(&self) -> Result<Status, ApiError> {
        let mut guard = self.session.lock().await;
        let s = guard
            .as_mut()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        if let Err(error) = finalize_verified_creation(s) {
            self.events.emit(&s.context, EventData::Warning(error));
        }
        Ok(s.service
            .as_ref()
            .map(VaultService::status)
            .unwrap_or(Status {
                context: s.context.clone(),
                mode: if s.repair_required {
                    RuntimeMode::DegradedReadonly
                } else if s.native.as_ref().is_some_and(|n| n.activated) {
                    RuntimeMode::Discovering
                } else {
                    RuntimeMode::AuthRequired
                },
                vault: None,
            }))
    }
    pub async fn local_reader(&self, session_id: Uuid) -> Result<ProjectionReader, ApiError> {
        let guard = self.session.lock().await;
        let s = guard
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(s, session_id)?;
        s.service
            .as_ref()
            .map(VaultService::reader)
            .or_else(|| s.reader.clone())
            .ok_or_else(|| {
                ApiError::new(if s.repair_required {
                    ErrorCode::DatabaseCorrupt
                } else {
                    ErrorCode::NoVault
                })
            })
    }
    /// Run user-authored lyrics SQLite I/O under the same transition gate as
    /// switching or deleting profiles. The captured lease keeps the selected
    /// profile alive through the blocking transaction, including if the caller
    /// drops its future midway through the operation.
    pub async fn user_lyrics_io<T, F>(&self, session_id: Uuid, operation: F) -> Result<T, ApiError>
    where
        T: Send + 'static,
        F: FnOnce(std::path::PathBuf) -> Result<T, ApiError> + Send + 'static,
    {
        let transition = self.session_transition.clone().lock_owned().await;
        let path = {
            let guard = self.session.lock().await;
            let session = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(session, session_id)?;
            session.lease.directory().join("user-lyrics.sqlite")
        };
        tokio::task::spawn_blocking(move || {
            let _transition = transition;
            operation(path)
        })
        .await
        .map_err(|_| ApiError::new(ErrorCode::Internal))?
    }
    /// Scoped local import-recovery writes. The profile transition lock is
    /// owned by the blocking transaction so cancellation of the FRB waiter
    /// cannot release the profile lease while SQLite is still committing.
    pub async fn import_drafts_io<T, F>(
        &self,
        session_id: Uuid,
        vault_id: Uuid,
        operation: F,
    ) -> Result<T, ApiError>
    where
        T: Send + 'static,
        F: FnOnce(PathBuf, Uuid) -> Result<T, ApiError> + Send + 'static,
    {
        let transition = self.session_transition.clone().lock_owned().await;
        let path = {
            let guard = self.session.lock().await;
            let session = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(session, session_id)?;
            if session.context.vault_id != Some(vault_id)
                || session.config.binding.map(|binding| binding.vault_id) != Some(vault_id)
            {
                return Err(ApiError::new(ErrorCode::Conflict));
            }
            session.lease.directory().join("user-import-drafts.sqlite")
        };
        tokio::task::spawn_blocking(move || {
            let _transition = transition;
            operation(path, vault_id)
        })
        .await
        .map_err(|_| ApiError::new(ErrorCode::Internal))?
    }
    /// Local-only recovery for a late or lagging IPC subscriber. Hold the session
    /// gate while reading so a profile switch cannot mix contexts or projections.
    pub async fn state_snapshot(&self, session_id: Uuid) -> Result<ProjectionSnapshot, ApiError> {
        let guard = self.session.lock().await;
        let s = guard
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(s, session_id)?;
        let reader = s
            .service
            .as_ref()
            .map(VaultService::reader)
            .or_else(|| s.reader.clone())
            .ok_or_else(|| {
                ApiError::new(if s.repair_required {
                    ErrorCode::DatabaseCorrupt
                } else {
                    ErrorCode::NoVault
                })
            })?;
        let event_sequence = self.events.sequence()?;
        let (state, cursor) = reader.snapshot().await?;
        Ok(ProjectionSnapshot {
            context: s.context.clone(),
            event_sequence,
            state,
            cursor,
        })
    }
    /// The owned session lock survives dropped IPC callers until replacement
    /// ends, preventing another profile operation from racing the installer.
    pub async fn repair_local_database(
        &self,
        session_id: Uuid,
        cancel: &CancellationToken,
    ) -> Result<SnapshotInfo, ApiError> {
        self.repair_database(session_id, None, cancel).await
    }
    pub async fn recover_database_from_backup(
        &self,
        session_id: Uuid,
        archive: PathBuf,
        cancel: &CancellationToken,
    ) -> Result<SnapshotInfo, ApiError> {
        self.repair_database(session_id, Some(archive), cancel)
            .await
    }
    async fn repair_database(
        &self,
        session_id: Uuid,
        archive: Option<PathBuf>,
        cancel: &CancellationToken,
    ) -> Result<SnapshotInfo, ApiError> {
        let sessions = self.session.clone();
        let events = self.events.clone();
        let cancel = cancel.clone();
        tokio::spawn(async move {
            let mut guard = sessions.lock_owned().await;
            let s = guard
                .as_mut()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(s, session_id)?;
            if !s.repair_required
                && (archive.is_none()
                    || s.service.as_ref().is_none_or(|service| {
                        service.status().mode != RuntimeMode::DegradedReadonly
                    }))
            {
                return Err(ApiError::new(ErrorCode::Conflict));
            }
            let binding = s
                .config
                .binding
                .ok_or_else(|| ApiError::new(ErrorCode::NoVault))?;
            let native = s
                .native
                .as_ref()
                .filter(|n| n.activated && n.client.auth_status() == AuthStatus::Ready)
                .ok_or_else(|| ApiError::new(ErrorCode::AuthRequired))?;
            let transport = native.transport.clone();
            s.repair_required = true;
            s.invalidate_playback();
            s.close_playback().await?;
            if let Some(service) = s.service.take() {
                service.shutdown().await?;
            }
            s.reader.take();
            let result = crate::recovery::rebuild_from_backup(
                transport,
                s.lease.database_path(),
                binding,
                s.config.device_id.clone(),
                archive,
                &cancel,
            )
            .await?;
            let path = s.lease.database_path();
            let db = tokio::task::spawn_blocking(move || Database::open(path, binding))
                .await
                .map_err(|_| ApiError::new(ErrorCode::Internal))??;
            s.reader = Some(ProjectionReader::new(db));
            s.repair_required = false;
            start_session_service(s, s.context.clone(), &events, false);
            Ok(result)
        })
        .await
        .map_err(|_| ApiError::new(ErrorCode::Internal))?
    }
    pub(crate) async fn job_registry(
        &self,
        session_id: Uuid,
    ) -> Result<crate::jobs::JobRegistry, ApiError> {
        Ok(self.job_access(session_id)?.1)
    }
    pub(crate) fn job_access(
        &self,
        session_id: Uuid,
    ) -> Result<(Context, crate::jobs::JobRegistry), ApiError> {
        let guard = self
            .job_access
            .lock()
            .map_err(|_| ApiError::new(ErrorCode::Internal))?;
        let (context, jobs) = guard
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        if context.session_id != session_id {
            return Err(ApiError::new(ErrorCode::Conflict));
        }
        Ok((context.clone(), jobs.clone()))
    }
    /// Local projections remain readable before authorization and after disconnect.
    pub async fn query(
        &self,
        session_id: Uuid,
        query: LocalQuery,
    ) -> Result<LocalResponse, ApiError> {
        if matches!(query, LocalQuery::Device) {
            let guard = self.session.lock().await;
            let s = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(s, session_id)?;
            return Ok(LocalResponse::Device(DeviceInfo {
                context: s.context.clone(),
                device_id: s.config.device_id.clone(),
                cache_quota_bytes: s.config.cache_quota_bytes,
            }));
        }
        let reader = self.local_reader(session_id).await?;
        Ok(match query {
            LocalQuery::SourceHealth { track_id } => {
                LocalResponse::Sources(reader.source_health(track_id).await?)
            }
            LocalQuery::Imports { offset, limit } => {
                LocalResponse::Imports(crate::imports::list(&reader, offset, limit).await?)
            }
            LocalQuery::Playlist {
                playlist_id,
                offset,
                limit,
            } => LocalResponse::Playlist(reader.playlist_detail(playlist_id, offset, limit).await?),
            LocalQuery::PlaylistSearch {
                playlist_id,
                query,
                offset,
                limit,
            } => {
                if query.len() > 4096 {
                    return Err(ApiError::new(ErrorCode::InvalidInput));
                }
                LocalResponse::Playlist(
                    reader
                        .playlist_search(playlist_id, query, offset, limit)
                        .await?,
                )
            }
            LocalQuery::CommandStatus { op_id } => {
                LocalResponse::CommandStatus(reader.command(op_id).await?.map(Box::new))
            }
            LocalQuery::FavoriteSets { offset, limit } => {
                LocalResponse::FavoriteSets(reader.favorite_sets(offset, limit).await?)
            }
            LocalQuery::Favorites {
                set_name,
                offset,
                limit,
            } => {
                if set_name.len() > 1024 {
                    return Err(ApiError::new(ErrorCode::InvalidInput));
                }
                LocalResponse::Favorites(reader.favorites(set_name, offset, limit).await?)
            }
            LocalQuery::Settings => LocalResponse::Settings(reader.shared_settings().await?),
            LocalQuery::Albums {
                query,
                offset,
                limit,
            } => {
                if query.len() > 1024 {
                    return Err(ApiError::new(ErrorCode::InvalidInput));
                }
                LocalResponse::Albums(reader.albums(query, offset, limit).await?)
            }
            LocalQuery::Artists {
                query,
                offset,
                limit,
            } => {
                if query.len() > 1024 {
                    return Err(ApiError::new(ErrorCode::InvalidInput));
                }
                LocalResponse::Artists(reader.artists(query, offset, limit).await?)
            }
            LocalQuery::Device => return Err(ApiError::new(ErrorCode::Internal)),
        })
    }
    pub async fn play_track(
        &self,
        session_id: Uuid,
        track_id: Uuid,
        source_id: Uuid,
    ) -> Result<(), ApiError> {
        let expected = self.queue_replacement_fence(session_id).await?;
        let (_, pending) = self
            .replace_queue(session_id, vec![track_id], 0, true, expected)
            .await?;
        let PendingPlayback { ticket, cancel, .. } =
            pending.ok_or_else(|| ApiError::new(ErrorCode::Internal))?;
        self.play_track_inner(session_id, track_id, source_id, ticket, &cancel)
            .await
    }
    async fn playback_generation(&self, session_id: Uuid) -> Result<Uuid, ApiError> {
        let mut guard = self.session.lock().await;
        let session = guard
            .as_mut()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(session, session_id)?;
        self.reconcile_staged_successor(session, false);
        Ok(session.playback_ticket)
    }
    async fn play_track_inner(
        &self,
        session_id: Uuid,
        track_id: Uuid,
        source_id: Uuid,
        ticket: Uuid,
        cancel: &CancellationToken,
    ) -> Result<(), ApiError> {
        let (reader, cache, service) = {
            let guard = self.session.lock().await;
            let session = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(session, session_id)?;
            session.check_playback_generation(ticket)?;
            if cancel.is_cancelled() {
                return Err(ApiError::new(ErrorCode::Cancelled));
            }
            (
                session
                    .reader
                    .clone()
                    .ok_or_else(|| ApiError::new(ErrorCode::NoVault))?,
                session.cache.clone(),
                session.service.clone(),
            )
        };
        // Playback only needs one track. Rebuilding the full SQLite projection
        // on every Next/Previous stalls the player on large mobile libraries.
        let track = reader
            .track(track_id)
            .await?
            .filter(|track| track.sources.contains_key(&source_id))
            .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?;
        let key = format!("{track_id}:{source_id}");
        let lease = tokio::task::spawn_blocking(move || cache.acquire_for_playback(&key))
            .await
            .map_err(|_| ApiError::new(ErrorCode::Internal))??;
        let needs_cache = lease.is_none();
        let input = match lease {
            Some(lease) => vault_media::PlaybackInput::Cached(lease),
            None => {
                service
                    .as_ref()
                    .ok_or_else(|| ApiError::new(ErrorCode::MediaUnavailable))?
                    .playback_input(track_id, source_id, cancel)
                    .await?
            }
        };
        let metadata = vault_media::PlaybackMetadata {
            track_id,
            title: track.metadata.title.clone(),
            performer: track.metadata.performer.clone(),
            duration_ms: track.metadata.duration_ms,
        };
        // Opening the audio device and native media session may block while
        // Android starts its service or the OS negotiates a new output route.
        // Leave the session mutex free so Stop, profile switches and other
        // controls can invalidate this ticket immediately during that work.
        let needs_engine = {
            let guard = self.session.lock().await;
            let session = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(session, session_id)?;
            session.check_playback_generation(ticket)?;
            if cancel.is_cancelled() {
                return Err(ApiError::new(ErrorCode::Cancelled));
            }
            session.playback.is_none()
        };
        let mut prepared_engine = if needs_engine {
            let platform = self.playback_platform.clone();
            let open = tokio::task::spawn_blocking(move || match platform {
                Some(platform) => vault_media::PlaybackEngine::open_with_managed_platform(platform),
                None => vault_media::PlaybackEngine::open(),
            });
            Some(tokio::select! {
                biased;
                _ = cancel.cancelled() => return Err(ApiError::new(ErrorCode::Cancelled)),
                result = open => result.map_err(|_| ApiError::new(ErrorCode::Internal))??,
            })
        } else {
            None
        };
        let mut guard = self.session.lock().await;
        let session = guard
            .as_mut()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(session, session_id)?;
        if session.playback_ticket != ticket || cancel.is_cancelled() {
            return Err(ApiError::new(ErrorCode::Cancelled));
        }
        if session.playback.is_none() {
            // Defensive: never detach a prior writer on engine replacement.
            session.close_playback().await?;
            let mut engine = prepared_engine
                .take()
                .ok_or_else(|| ApiError::new(ErrorCode::Internal))?;
            engine.set_volume(session.playback_volume)?;
            let (crossfade_ms, normalization) = session.queue.audio_effects();
            engine.set_audio_effects(crossfade_ms, normalization)?;
            engine.set_equalizer(session.equalizer_config)?;
            let listening = engine
                .take_listening()
                .ok_or_else(|| ApiError::new(ErrorCode::Internal))?;
            let mut changes = engine.state_changes();
            let progress_changes = engine.progress_changes();
            let mut navigation = engine
                .take_navigation()
                .ok_or_else(|| ApiError::new(ErrorCode::Internal))?;
            session.listening_writer = Some(spawn_listening_writer(
                reader.clone(),
                session.context.clone(),
                self.events.clone(),
                listening,
            ));
            let events = self.events.clone();
            let mut library_events = events.subscribe();
            let context = session.context.clone();
            let weak_session = Arc::downgrade(&self.session);
            let session_transition = self.session_transition.clone();
            let waveform_worker = self.waveform_worker.clone();
            let job_access = self.job_access.clone();
            let import_resolver = self.import_resolver.clone();
            let store = self.store.clone();
            let secrets = self.secrets.clone();
            let playback_platform = self.playback_platform.clone();
            let native_path = self.native_path.clone();
            tokio::spawn(async move {
                // A network source can take a long time to resolve. Keep
                // consuming media-session controls while that future is pending.
                type NavigationJob =
                    std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>>;
                let mut pending: Option<NavigationJob> = None;
                let mut deferred_end: Option<NavigationJob> = None;
                let mut navigation_open = true;
                let mut last_progress: Option<(
                    vault_media::PlaybackProgressSample,
                    std::time::Instant,
                )> = None;
                loop {
                    let mut projection_change = None;
                    let action = tokio::select! {
                        biased;
                        direction = navigation.recv(), if navigation_open => {
                            if direction.is_none() { navigation_open = false; continue; }
                            direction
                        },
                        changed = changes.changed() => {
                            if changed.is_err() { break; }
                            None
                        },
                        _ = async { if let Some(job) = &mut pending { job.await } }, if pending.is_some() => {
                            pending = deferred_end.take();
                            continue;
                        },
                        event = library_events.recv() => {
                            match event {
                                Ok(event) if event.context.session_id == context.session_id => {
                                    if let EventData::Library { cursor } = event.data {
                                        projection_change = Some(Some(cursor));
                                    } else { continue; }
                                }
                                Ok(_) => continue,
                                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => projection_change = Some(None),
                                Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                            }
                            None
                        },
                    };
                    let Some(session) = weak_session.upgrade() else {
                        break;
                    };
                    let backend = Backend {
                        store: store.clone(),
                        secrets: secrets.clone(),
                        playback_platform: playback_platform.clone(),
                        native_path: native_path.clone(),
                        events: events.clone(),
                        session,
                        session_transition: session_transition.clone(),
                        waveform_worker: waveform_worker.clone(),
                        job_access: job_access.clone(),
                        import_resolver: import_resolver.clone(),
                    };
                    if let Some(cursor) = projection_change {
                        let mut guard = backend.session.lock().await;
                        if let Some(s) = guard.as_mut().filter(|s| {
                            s.context.session_id == context.session_id
                                && s.playback.as_ref().is_some_and(|engine| {
                                    engine.state_changes().same_channel(&changes)
                                })
                        }) && s.staged_projection_changed(cursor.as_deref())
                        {
                            backend.reconcile_staged_successor(s, true);
                        }
                        continue;
                    }
                    if let Some(action) = action {
                        use vault_media::PlaybackNavigation;
                        let action = match action {
                            PlaybackNavigation::Next => PlaybackAction::Next,
                            PlaybackNavigation::Previous => PlaybackAction::Previous,
                            PlaybackNavigation::Stop => PlaybackAction::Stop,
                        };
                        let context = context.clone();
                        let events = events.clone();
                        let engine = changes.clone();
                        // Stop invalidates the outstanding ticket under the
                        // session lock before any later navigation is received.
                        if action == PlaybackAction::Stop {
                            pending = None;
                            deferred_end = None;
                            if let Err(error) = backend
                                .control_playback_inner(context.session_id, action, Some(&engine))
                                .await
                                && !matches!(
                                    error.code,
                                    ErrorCode::Cancelled
                                        | ErrorCode::Conflict
                                        | ErrorCode::NoProfile
                                )
                            {
                                events.emit(&context, EventData::Warning(error));
                            }
                        } else {
                            // Reserve each skip in order, but leave potentially
                            // slow media resolution interruptible by Stop.
                            match backend
                                .reserve_navigation(context.session_id, action, Some(&engine))
                                .await
                            {
                                Ok(reserved) => {
                                    deferred_end = None;
                                    pending = reserved.map(|reserved| {
                                        let job: NavigationJob = Box::pin(async move {
                                            if let Err(error) = backend
                                                .play_queue_item(context.session_id, reserved)
                                                .await
                                                && !matches!(
                                                    error.code,
                                                    ErrorCode::Cancelled
                                                        | ErrorCode::Conflict
                                                        | ErrorCode::NoProfile
                                                )
                                            {
                                                events.emit(&context, EventData::Warning(error));
                                            }
                                        });
                                        job
                                    });
                                }
                                Err(error)
                                    if !matches!(
                                        error.code,
                                        ErrorCode::Cancelled
                                            | ErrorCode::Conflict
                                            | ErrorCode::NoProfile
                                    ) =>
                                {
                                    events.emit(&context, EventData::Warning(error));
                                }
                                Err(_) => {}
                            }
                        }
                        continue;
                    }
                    let value = changes.borrow_and_update().clone();
                    // Reconcile the mixer CAS before publishing state or
                    // interpreting Ended. The queue position and playback ID
                    // must follow an adopted duplicate occurrence as well.
                    let event_context = {
                        let mut guard = backend.session.lock().await;
                        let Some(s) = guard.as_mut().filter(|s| {
                            s.context.session_id == context.session_id
                                && s.playback.as_ref().is_some_and(|engine| {
                                    engine.state_changes().same_channel(&changes)
                                })
                        }) else {
                            break;
                        };
                        backend.reconcile_staged_successor(s, false);
                        if matches!(&value, vault_media::PlaybackState::Ended { playback_id, .. } if s.playback_id != Some(*playback_id))
                        {
                            continue;
                        }
                        s.context.clone()
                    };
                    events.emit(&event_context, EventData::Playback(value.clone()));
                    // Sample progress outside the callback. A short lock is
                    // taken only for periodic checkpoints or pause/seek changes.
                    let sample = *progress_changes.borrow();
                    if let Some(sample) = sample {
                        let should_save = last_progress.is_none_or(|(old, at)| {
                            old.playback_id != sample.playback_id
                                || old.paused != sample.paused
                                || old.seek_revision != sample.seek_revision
                                || (sample.paused && old.position_ms != sample.position_ms)
                                || (sample.position_ms != old.position_ms
                                    && at.elapsed() >= std::time::Duration::from_secs(5))
                        });
                        if should_save {
                            let mut guard = backend.session.lock().await;
                            if let Some(s) = guard.as_mut().filter(|s| {
                                s.context.session_id == context.session_id
                                    && s.playback.as_ref().is_some_and(|engine| {
                                        engine.state_changes().same_channel(&changes)
                                    })
                            }) {
                                s.checkpoint_playback_progress();
                            }
                            last_progress = Some((sample, std::time::Instant::now()));
                        }
                    } else {
                        last_progress = None;
                    }
                    if let vault_media::PlaybackState::Ended { playback_id, .. } = value {
                        let context = context.clone();
                        let events = events.clone();
                        let job: NavigationJob = Box::pin(async move {
                            if let Err(error) = backend
                                .advance_queue(context.session_id, true, Some(playback_id), None)
                                .await
                                && !matches!(
                                    error.code,
                                    ErrorCode::Conflict
                                        | ErrorCode::Cancelled
                                        | ErrorCode::NoProfile
                                )
                            {
                                events.emit(&context, EventData::Warning(error));
                            }
                        });
                        if pending.is_none() {
                            pending = Some(job);
                        } else {
                            // If a very short track ends before a navigation
                            // future returns, process it after that future. The
                            // playback ID fence rejects ends from old tracks.
                            deferred_end = Some(job);
                        }
                    }
                }
            });
            session.playback = Some(engine);
        }
        let playback = session
            .playback
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::Internal))?;
        let cache_playback = needs_cache.then(|| playback.state_changes());
        let (position_ms, _) = session.queue.resume_position();
        let position_ms = if metadata.duration_ms > 0 {
            position_ms.min(metadata.duration_ms.saturating_sub(1))
        } else {
            position_ms
        };
        session.playback_id = Some(
            playback
                .play_input_identified_at(metadata, input, position_ms)
                .map_err(ApiError::from)?,
        );
        self.stage_successor(session);
        drop(guard);
        if let (Some(service), Some(mut changes)) = (service, cache_playback) {
            let playback_cancel = cancel.clone();
            // Wait for actual audio playback, not just a queued decoder.
            // Rapid skips do not start jobs. Once started, the service owns
            // the download and cancels it when the profile closes.
            tokio::spawn(async move {
                let ready = async {
                    loop {
                        let state = changes.borrow_and_update().clone();
                        match state {
                            vault_media::PlaybackState::Playing { track_id: id, .. }
                                if id == track_id =>
                            {
                                return true;
                            }
                            vault_media::PlaybackState::Failed {
                                track_id: Some(id), ..
                            } if id == track_id => {
                                return false;
                            }
                            _ => {}
                        }
                        if changes.changed().await.is_err() {
                            return false;
                        }
                    }
                };
                let playing = tokio::select! {
                    biased;
                    _ = playback_cancel.cancelled() => false,
                    result = tokio::time::timeout(std::time::Duration::from_secs(60), ready) => result.unwrap_or(false),
                };
                if !playing {
                    return;
                }
                tokio::select! {
                    biased;
                    _ = playback_cancel.cancelled() => return,
                    _ = tokio::time::sleep(std::time::Duration::from_secs(2)) => {}
                }
                let _ = service
                    .request(
                        VaultRequest::DownloadForOffline {
                            download_id: Uuid::new_v4(),
                            track_id,
                            source_id,
                            pinned: false,
                        },
                        &CancellationToken::new(),
                    )
                    .await;
            });
        }
        self.publish_playback_artwork(
            session_id,
            track_id,
            ticket,
            cancel,
            track.metadata.artwork.is_some(),
        );
        Ok(())
    }

    fn publish_playback_artwork(
        &self,
        session_id: Uuid,
        track_id: Uuid,
        ticket: Uuid,
        cancel: &CancellationToken,
        has_artwork: bool,
    ) {
        if self.playback_platform.is_some() && has_artwork {
            let backend = self.clone();
            let cancel = cancel.clone();
            tokio::spawn(async move {
                let artwork = tokio::time::timeout(
                    std::time::Duration::from_secs(8),
                    backend.artwork(session_id, track_id, &cancel),
                )
                .await;
                if let Ok(Ok(Some(artwork))) = artwork {
                    let thumbnail = tokio::task::spawn_blocking(move || {
                        vault_media::playback_thumbnail(&artwork.bytes)
                    })
                    .await;
                    if let Ok(Ok(bytes)) = thumbnail {
                        let guard = backend.session.lock().await;
                        if let Some(s) = guard.as_ref().filter(|s| {
                            s.context.session_id == session_id
                                && s.playback_ticket == ticket
                                && !cancel.is_cancelled()
                        }) && let Some(engine) = &s.playback
                        {
                            let _ =
                                engine.set_artwork_for_occurrence(track_id, s.playback_id, bytes);
                        }
                    }
                }
            });
        }
    }
    pub async fn playback_state(
        &self,
        session_id: Uuid,
    ) -> Result<vault_media::PlaybackState, ApiError> {
        let mut guard = self.session.lock().await;
        let session = guard
            .as_mut()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(session, session_id)?;
        self.reconcile_staged_successor(session, false);
        if let Some(engine) = &session.playback {
            return Ok(engine.state());
        }
        if !session.restore_pending {
            return Ok(vault_media::PlaybackState::Idle);
        }
        let track_id = session.queue.info().current_track_id;
        let reader = session.reader.clone();
        drop(guard);
        if let (Some(track_id), Some(reader)) = (track_id, reader)
            && let Some(track) = reader.track(track_id).await?
        {
            let duration_ms = track.metadata.duration_ms;
            let guard = self.session.lock().await;
            let s = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(s, session_id)?;
            if s.restore_pending && s.queue.info().current_track_id == Some(track_id) {
                let (position_ms, _) = s.queue.resume_position();
                return Ok(vault_media::PlaybackState::Paused {
                    track_id,
                    position_ms: if duration_ms > 0 {
                        position_ms.min(duration_ms)
                    } else {
                        position_ms
                    },
                    duration_ms,
                });
            }
            return Ok(s
                .playback
                .as_ref()
                .map(vault_media::PlaybackEngine::state)
                .unwrap_or(vault_media::PlaybackState::Idle));
        }
        Ok(vault_media::PlaybackState::Idle)
    }
    pub async fn playback_volume(&self, session_id: Uuid) -> Result<f32, ApiError> {
        let guard = self.session.lock().await;
        let session = guard
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(session, session_id)?;
        Ok(session.playback_volume)
    }
    pub async fn audio_effects(&self, session_id: Uuid) -> Result<AudioEffects, ApiError> {
        let guard = self.session.lock().await;
        let session = guard
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(session, session_id)?;
        let (crossfade_ms, normalization) = session.queue.audio_effects();
        Ok(AudioEffects {
            crossfade_ms,
            normalization,
        })
    }

    pub async fn set_audio_effects(
        &self,
        session_id: Uuid,
        crossfade_ms: u32,
        normalization: bool,
    ) -> Result<AudioEffects, ApiError> {
        if crossfade_ms > 5000 {
            return Err(ApiError::new(ErrorCode::InvalidInput));
        }
        let mut guard = self.session.lock().await;
        let session = guard
            .as_mut()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(session, session_id)?;
        // Do not change durable preferences if runtime admission rejects the
        // command. Dispatch to the current engine without reopening the device.
        if let Some(engine) = &session.playback {
            engine.set_audio_effects(crossfade_ms, normalization)?;
        }
        session.queue.set_audio_effects(crossfade_ms, normalization);
        session.queue.checkpoint(&session.lease);
        Ok(AudioEffects {
            crossfade_ms,
            normalization,
        })
    }
    pub async fn control_playback(
        &self,
        session_id: Uuid,
        action: PlaybackAction,
    ) -> Result<vault_media::PlaybackState, ApiError> {
        self.control_playback_inner(session_id, action, None).await
    }
    async fn reserve_navigation(
        &self,
        session_id: Uuid,
        action: PlaybackAction,
        expected_engine: Option<&tokio::sync::watch::Receiver<vault_media::PlaybackState>>,
    ) -> Result<Option<PendingPlayback>, ApiError> {
        let mut guard = self.session.lock().await;
        let session = guard
            .as_mut()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(session, session_id)?;
        if let Some(expected) = expected_engine
            && !session
                .playback
                .as_ref()
                .is_some_and(|engine| engine.state_changes().same_channel(expected))
        {
            return Err(ApiError::new(ErrorCode::Conflict));
        }
        self.reconcile_staged_successor(session, true);
        if let Some(engine) = &session.playback {
            engine.cancel_end_of_track_timer();
        }
        if action == PlaybackAction::Previous
            && session.playback_id.is_some()
            && let Some(engine) = &session.playback
        {
            let position_ms = engine
                .progress()
                .filter(|sample| Some(sample.playback_id) == session.playback_id)
                .map_or(0, |sample| sample.position_ms);
            if matches!(
                engine.state(),
                vault_media::PlaybackState::Playing { .. }
                    | vault_media::PlaybackState::Paused { .. }
                    | vault_media::PlaybackState::Buffering { .. }
            ) && (position_ms > 3000
                || (session.queue.info().position == Some(0)
                    && session.queue.info().repeat != RepeatMode::Queue))
            {
                engine.seek(0)?;
                return Ok(None);
            }
        }
        let expected = session.playback_ticket;
        drop(guard);
        let (_, reserved) = self
            .reserve_advance_queue(
                session_id,
                action == PlaybackAction::Next,
                None,
                Some(expected),
            )
            .await?;
        Ok(reserved)
    }
    async fn control_playback_inner(
        &self,
        session_id: Uuid,
        action: PlaybackAction,
        expected_engine: Option<&tokio::sync::watch::Receiver<vault_media::PlaybackState>>,
    ) -> Result<vault_media::PlaybackState, ApiError> {
        if matches!(action, PlaybackAction::Next | PlaybackAction::Previous) {
            if let Some(reserved) = self
                .reserve_navigation(session_id, action, expected_engine)
                .await?
            {
                self.play_queue_item(session_id, reserved).await?;
            }
            return self.playback_state(session_id).await;
        }
        let mut guard = self.session.lock().await;
        let session = guard
            .as_mut()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(session, session_id)?;
        if let Some(expected) = expected_engine
            && !session
                .playback
                .as_ref()
                .is_some_and(|engine| engine.state_changes().same_channel(expected))
        {
            return Err(ApiError::new(ErrorCode::Conflict));
        }
        self.reconcile_staged_successor(
            session,
            matches!(action, PlaybackAction::Stop | PlaybackAction::Seek(_)),
        );
        if action == PlaybackAction::Stop {
            session.invalidate_playback();
            session.queue.reset_progress();
            session.queue.checkpoint(&session.lease);
            // Stop also succeeds while the first track is still resolving and
            // no decoder has been created yet.
            if session.playback.is_none() {
                return Ok(vault_media::PlaybackState::Idle);
            }
        }
        if let PlaybackAction::SetVolume(volume) = action {
            if !volume.is_finite() || !(0.0..=1.0).contains(&volume) {
                return Err(ApiError::new(ErrorCode::InvalidInput));
            }
            if let Some(engine) = &session.playback {
                engine.set_volume(volume)?;
            }
            session.playback_volume = volume;
            session.queue.set_volume(volume);
            drop(guard);
            return self.playback_state(session_id).await;
        }
        if let PlaybackAction::Seek(position_ms) = action
            && session.playback.is_none()
            && session.restore_pending
        {
            let track_id = session
                .queue
                .info()
                .current_track_id
                .ok_or_else(|| ApiError::new(ErrorCode::Conflict))?;
            let reader = session
                .reader
                .clone()
                .ok_or_else(|| ApiError::new(ErrorCode::NoVault))?;
            let generation = session.playback_ticket;
            drop(guard);
            let track = reader
                .track(track_id)
                .await?
                .ok_or_else(|| ApiError::new(ErrorCode::MediaSourceMissing))?;
            let duration = track.metadata.duration_ms;
            if position_ms > 86_400_000 || (duration != 0 && position_ms > duration) {
                return Err(ApiError::new(ErrorCode::InvalidInput));
            }
            let mut guard = self.session.lock().await;
            let s = guard
                .as_mut()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(s, session_id)?;
            s.check_playback_generation(generation)?;
            if !s.restore_pending || s.queue.info().current_track_id != Some(track_id) {
                return Err(ApiError::new(ErrorCode::Conflict));
            }
            s.queue.record_progress(position_ms, duration);
            s.queue.checkpoint(&s.lease);
            let state = vault_media::PlaybackState::Paused {
                track_id,
                position_ms,
                duration_ms: duration,
            };
            self.events
                .emit(&s.context, EventData::Playback(state.clone()));
            return Ok(state);
        }
        if action == PlaybackAction::Pause && session.playback.is_none() && session.restore_pending
        {
            drop(guard);
            return self.playback_state(session_id).await;
        }
        if action == PlaybackAction::Resume
            && session.playback.is_none()
            && let Some(pending) = session.reserve_queue_item()
        {
            session.queue.checkpoint(&session.lease);
            let ticket = pending.ticket;
            drop(guard);
            if let Err(error) = self.play_queue_item(session_id, pending).await {
                let mut guard = self.session.lock().await;
                if let Some(s) = guard.as_mut()
                    && s.context.session_id == session_id
                    && s.playback_ticket == ticket
                    && s.playback.is_none()
                {
                    s.restore_pending = true;
                }
                return Err(error);
            }
            return self.playback_state(session_id).await;
        }
        let playback = session
            .playback
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::Conflict))?;
        match action {
            PlaybackAction::Pause => playback.pause(),
            PlaybackAction::Resume => playback.resume(),
            PlaybackAction::Stop => playback.stop(),
            PlaybackAction::Seek(position_ms) => playback.seek(position_ms),
            PlaybackAction::SetVolume(_) => unreachable!("handled above"),
            PlaybackAction::Next | PlaybackAction::Previous => {
                return Err(ApiError::new(ErrorCode::Internal));
            }
        }
        .map_err(ApiError::from)?;
        let state = playback.state();
        Ok(state)
    }
    pub async fn export_backup(
        &self,
        session_id: Uuid,
        destination: PathBuf,
        kind: vault_snapshot::backup::BackupKind,
    ) -> Result<vault_snapshot::backup::Manifest, ApiError> {
        self.export_backup_cancellable(session_id, destination, kind, &CancellationToken::new())
            .await
    }
    pub async fn export_backup_cancellable(
        &self,
        session_id: Uuid,
        destination: PathBuf,
        kind: vault_snapshot::backup::BackupKind,
        cancel: &CancellationToken,
    ) -> Result<vault_snapshot::backup::Manifest, ApiError> {
        let (reader, cache, owner, transport, lifetime) = {
            let guard = self.session.lock().await;
            let session = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(session, session_id)?;
            let owner = session
                .lease
                .profile()
                .owner_id
                .ok_or_else(|| ApiError::new(ErrorCode::AuthRequired))?;
            (
                session
                    .reader
                    .clone()
                    .ok_or_else(|| ApiError::new(ErrorCode::NoVault))?,
                session.cache.clone(),
                owner,
                session
                    .native
                    .as_ref()
                    .filter(|n| n.activated)
                    .map(|n| n.transport.clone()),
                session.native.as_ref().map(|n| n.cancel.clone()),
            )
        };
        let state = reader.state().await.map_err(ApiError::from)?;
        let mut leases = Vec::new();
        let mut media = std::collections::BTreeMap::new();
        let mut artwork = std::collections::BTreeMap::new();
        let mut lyrics = std::collections::BTreeMap::new();
        let mut covers = Vec::new();
        let mut playlist_artwork = std::collections::BTreeMap::new();
        if kind == vault_snapshot::backup::BackupKind::Full {
            for (track_id, track) in &state.tracks {
                if cancel.is_cancelled()
                    || lifetime
                        .as_ref()
                        .is_some_and(CancellationToken::is_cancelled)
                {
                    return Err(ApiError::new(ErrorCode::Cancelled));
                }
                let mut found = None;
                for source_id in track.sources.keys().filter(|id| {
                    track
                        .preferred_source_id
                        .is_none_or(|preferred| preferred == **id)
                }) {
                    let key = format!("{track_id}:{source_id}");
                    if let Some(lease) = cache.acquire(&key).map_err(ApiError::from)? {
                        found = Some(lease);
                        break;
                    }
                }
                let lease = match found {
                    Some(lease) => lease,
                    None => {
                        let transport = transport
                            .as_ref()
                            .ok_or_else(|| ApiError::new(ErrorCode::MediaUnavailable))?;
                        let operation = crate::backups::download_source(
                            transport, track, owner, &cache, cancel,
                        );
                        match &lifetime {
                            Some(lifetime) => tokio::select! {
                                _ = lifetime.cancelled() => return Err(ApiError::new(ErrorCode::Cancelled)),
                                result = operation => result?.0,
                            },
                            None => operation.await?.0,
                        }
                    }
                };
                media.insert(*track_id, lease.path.clone());
                if let Some(reference) = &track.metadata.lyrics {
                    self.lyrics(session_id, *track_id, cancel)
                        .await?
                        .ok_or_else(|| ApiError::new(ErrorCode::MediaSourceMissing))?;
                    // Keep the original validated document bytes, not a JSON
                    // reserialization that could change its published digest.
                    let document = cache
                        .acquire(&format!("lyrics:{}", reference.sha256))?
                        .ok_or_else(|| ApiError::new(ErrorCode::MediaSourceMissing))?;
                    lyrics.insert(*track_id, document.path.clone());
                    leases.push(document);
                }
                if let Some(art) = &track.metadata.artwork {
                    let bytes = if art.source.is_some() {
                        self.artwork(session_id, *track_id, cancel)
                            .await?
                            .ok_or_else(|| ApiError::new(ErrorCode::MediaSourceMissing))?
                            .bytes
                    } else {
                        let path = lease.path.clone();
                        let asset = tokio::task::spawn_blocking(move || {
                            vault_media::embedded_artwork(&path)
                        })
                        .await
                        .map_err(|_| ApiError::new(ErrorCode::Internal))??
                        .ok_or_else(|| ApiError::new(ErrorCode::MediaSourceMissing))?;
                        if asset.sha256 != art.sha256 {
                            return Err(ApiError::new(ErrorCode::Integrity));
                        }
                        asset.bytes
                    };
                    let file = tokio::task::spawn_blocking(move || -> Result<_, ApiError> {
                        use std::io::Write;
                        let mut file = tempfile::NamedTempFile::new()?;
                        file.write_all(&bytes)?;
                        Ok(file)
                    })
                    .await
                    .map_err(|_| ApiError::new(ErrorCode::Internal))??;
                    artwork.insert(*track_id, file.path().to_owned());
                    covers.push(file);
                }
                leases.push(lease);
            }
        }
        if kind == vault_snapshot::backup::BackupKind::Full {
            for playlist in state.playlists.values() {
                if let Some(art) = &playlist.artwork {
                    self.load_artwork(
                        session_id,
                        reader.binding().chat_id,
                        Some(art.clone()),
                        cancel,
                    )
                    .await?
                    .ok_or_else(|| ApiError::new(ErrorCode::MediaSourceMissing))?;
                    let lease = cache
                        .acquire(&format!("artwork:{}", art.sha256))?
                        .ok_or_else(|| ApiError::new(ErrorCode::MediaSourceMissing))?;
                    playlist_artwork.insert(playlist.playlist_id, lease.path.clone());
                    leases.push(lease);
                }
            }
        }
        if cancel.is_cancelled() {
            return Err(ApiError::new(ErrorCode::Cancelled));
        }
        tokio::task::spawn_blocking(move || {
            let _leases = leases;
            let _covers = covers;
            vault_snapshot::backup::export_with_playlist_artwork(
                &destination,
                &state,
                owner,
                None,
                kind,
                &media,
                &artwork,
                &lyrics,
                &playlist_artwork,
                Default::default(),
            )
        })
        .await
        .map_err(|_| ApiError::new(ErrorCode::Internal))?
        .map_err(|_| ApiError::new(ErrorCode::Storage))
    }
    pub async fn connect_native(
        &self,
        session_id: Uuid,
        api_id: i32,
        api_hash: zeroize::Zeroizing<String>,
    ) -> Result<AuthStatus, ApiError> {
        let mut guard = self.session.clone().lock_owned().await;
        let s = guard
            .as_mut()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(s, session_id)?;
        if let Some(native) = &s.native
            && !matches!(
                native.client.auth_status(),
                AuthStatus::Closed | AuthStatus::Closing
            )
        {
            return Ok(native.client.auth_status());
        }
        if let Some(native) = s.native.take() {
            native.cancel.cancel();
            native.client.close().await?;
            if let Some(service) = s.service.take() {
                service.shutdown().await?;
            }
        }
        if s.config.api_id.is_some_and(|saved| saved != api_id) {
            return Err(ApiError::new(ErrorCode::Conflict));
        }
        if !vault_telegram::valid_api_credentials(api_id, &api_hash) {
            return Err(ApiError::new(ErrorCode::InvalidInput));
        }
        let secrets = self.secrets.clone();
        // Carry the owned session lock into the worker so a concurrent profile
        // switch cannot interleave key/config persistence with TDLib startup.
        let (mut guard, api_hash, key) = tokio::task::spawn_blocking(move || {
            let s = guard
                .as_mut()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            let item = format!("{}:api-hash", s.lease.profile().profile_id);
            secrets.set(&item, api_hash.as_bytes())?;
            let saved = secrets
                .get(&item)?
                .ok_or_else(|| ApiError::new(ErrorCode::SecureStorageUnavailable))?;
            if saved.as_slice() != api_hash.as_bytes() {
                return Err(ApiError::new(ErrorCode::SecureStorageUnavailable));
            }
            let key = s.lease.database_key(secrets.as_ref())?;
            s.config.api_id = Some(api_id);
            save_config(&s.lease, &s.config)?;
            Ok::<_, ApiError>((guard, api_hash, key))
        })
        .await
        .map_err(|_| ApiError::new(ErrorCode::Internal))??;
        let s = guard
            .as_mut()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        let client = TdClient::open(&self.native_path).await?;
        if client.auth_status() != AuthStatus::ParametersRequired {
            client.close().await.map_err(ApiError::from)?;
            return Err(ApiError::new(ErrorCode::Conflict));
        }
        let parameters = TdParameters {
            api_id,
            api_hash,
            database_key: key,
            database_directory: s.lease.tdlib_path(),
            files_directory: s.lease.files_path(),
        };
        if let Err(error) = parameters.initialize(&client).await {
            let _ = client.close().await;
            return Err(error.into());
        }
        let transport = TdTransport::new(client.clone());
        let state = match client
            .read(
                serde_json::json!({"@type":"getAuthorizationState"}),
                &CancellationToken::new(),
            )
            .await
        {
            Ok(state) => state,
            Err(error) => {
                let _ = client.close().await;
                return Err(error.into());
            }
        };
        let status = AuthStatus::from_td(&state);
        s.native = Some(NativeSession {
            epoch: Uuid::new_v4(),
            client,
            transport,
            activated: false,
            cancel: CancellationToken::new(),
            watcher: None,
        });
        self.events
            .emit(&s.context, EventData::Auth(status.clone()));
        self.watch_authorization(s);
        if status == AuthStatus::Ready {
            activate_session(s, &self.events, &CancellationToken::new()).await?;
        }
        Ok(status)
    }
    fn watch_authorization(&self, session: &mut Session) {
        let Some(native) = &mut session.native else {
            return;
        };
        let mut changes = native.client.auth_updates();
        let epoch = native.epoch;
        let cancel = native.cancel.clone();
        let context = session.context.clone();
        let sessions = Arc::downgrade(&self.session);
        let events = self.events.clone();
        native.watcher = Some(tokio::spawn(async move {
            let mut previous = None;
            let mut previous_connection = None;
            let mut retry = false;
            let mut backoff = std::time::Duration::from_secs(1);
            loop {
                let update = changes.current();
                let auth = update.status;
                if retry
                    || previous.as_ref() != Some(&auth)
                    || previous_connection != Some(update.connected)
                {
                    previous_connection = Some(update.connected);
                    retry = false;
                    previous = Some(auth.clone());
                    let Some(sessions) = sessions.upgrade() else {
                        break;
                    };
                    let mut guard = tokio::select! {
                        _ = cancel.cancelled() => break,
                        guard = sessions.lock() => guard,
                    };
                    let Some(session) = guard.as_mut().filter(|s| {
                        s.context.session_id == context.session_id
                            && s.native.as_ref().is_some_and(|n| n.epoch == epoch)
                    }) else {
                        break;
                    };
                    // An auth transition may supersede this value while waiting
                    // for a session operation. Never activate from a stale Ready.
                    if session
                        .native
                        .as_ref()
                        .is_some_and(|n| n.client.auth_status() == auth)
                    {
                        events.emit(&session.context, EventData::Auth(auth.clone()));
                        let result = if auth == AuthStatus::Ready {
                            activate_session(session, &events, &cancel).await
                        } else {
                            if let Some(native) = &mut session.native {
                                native.activated = false;
                            }
                            let result = if let Some(service) = session.service.take() {
                                service.shutdown().await
                            } else {
                                Ok(())
                            };
                            events.emit(
                                &session.context,
                                EventData::Runtime(Status {
                                    context: session.context.clone(),
                                    mode: RuntimeMode::AuthRequired,
                                    vault: None,
                                }),
                            );
                            result
                        };
                        if let Err(error) = result {
                            // Keep the first activation attempt for offline
                            // local profiles, but do not repeatedly retry a
                            // network-dependent failure while TDLib itself
                            // reports no connection. Its readiness watch
                            // wakes this loop immediately when connectivity
                            // returns.
                            retry = auth == AuthStatus::Ready
                                && update.connected
                                && (error.retryable
                                    || matches!(
                                        error.code,
                                        ErrorCode::Timeout | ErrorCode::Backpressure
                                    ));
                            events.emit(&session.context, EventData::Warning(error));
                        } else {
                            backoff = std::time::Duration::from_secs(1);
                        }
                    }
                }
                tokio::select! {
                    _ = cancel.cancelled() => break,
                    _ = tokio::time::sleep(backoff), if retry => { backoff = (backoff * 2).min(std::time::Duration::from_secs(30)); },
                    changed = changes.changed(&cancel) => if changed.is_err() { break; },
                }
            }
        }));
    }
    pub async fn authenticate(
        &self,
        session_id: Uuid,
        input: AuthInput,
        cancel: &CancellationToken,
    ) -> Result<AuthStatus, ApiError> {
        if cancel.is_cancelled() {
            return Err(ApiError::new(ErrorCode::Cancelled));
        }
        let (client, context, epoch) = {
            let guard = self.session.lock().await;
            let s = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(s, session_id)?;
            let native = s
                .native
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::AuthRequired))?;
            (native.client.clone(), s.context.clone(), native.epoch)
        };
        let status = client.authenticate_cancellable(input, cancel).await?;
        {
            let guard = self.session.lock().await;
            let session = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(session, session_id)?;
            if !session
                .native
                .as_ref()
                .is_some_and(|native| native.epoch == epoch)
            {
                return Err(ApiError::new(ErrorCode::Closed));
            }
        }
        self.events.emit(&context, EventData::Auth(status.clone()));
        if status == AuthStatus::Ready {
            self.activate_account(session_id, cancel).await?;
        }
        Ok(status)
    }
    async fn activate_account(
        &self,
        session_id: Uuid,
        cancel: &CancellationToken,
    ) -> Result<(), ApiError> {
        let mut guard = self.session.lock().await;
        let s = guard
            .as_mut()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(s, session_id)?;
        activate_session(s, &self.events, cancel).await
    }
    pub async fn auth_status(&self, session_id: Uuid) -> Result<AuthStatus, ApiError> {
        let guard = self.session.lock().await;
        let s = guard
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(s, session_id)?;
        let status = s
            .native
            .as_ref()
            .map(|n| n.client.auth_status())
            .unwrap_or(AuthStatus::ParametersRequired);
        let ready = status == AuthStatus::Ready;
        drop(guard);
        if ready {
            self.activate_account(session_id, &CancellationToken::new())
                .await?;
        }
        Ok(status)
    }
    /// Subscribe after native initialization and before requesting QR authentication.
    /// The stream coalesces updates and is scoped to this native session.
    pub async fn auth_updates(
        &self,
        session_id: Uuid,
    ) -> Result<vault_telegram::AuthUpdates, ApiError> {
        let guard = self.session.lock().await;
        let session = guard
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(session, session_id)?;
        Ok(session
            .native
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::AuthRequired))?
            .client
            .auth_updates())
    }
    /// Account identity is read only after Ready and the profile owner check.
    pub async fn authorized_account(
        &self,
        session_id: Uuid,
        cancel: &CancellationToken,
    ) -> Result<AccountInfo, ApiError> {
        let mut guard = self.session.lock().await;
        let session = guard
            .as_mut()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(session, session_id)?;
        activate_session(session, &self.events, cancel).await?;
        let native = session
            .native
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::AuthRequired))?;
        let me = native
            .client
            .read(serde_json::json!({"@type":"getMe"}), cancel)
            .await?;
        if native.client.auth_status() != AuthStatus::Ready {
            return Err(ApiError::new(ErrorCode::AuthRequired));
        }
        let user_id = vault_domain::UserId::new(td_integer(&me["id"])?)
            .map_err(|_| ApiError::new(ErrorCode::Integrity))?;
        if session.lease.profile().owner_id != Some(user_id) {
            return Err(ApiError::new(ErrorCode::Conflict));
        }
        let display_name = [
            me["first_name"].as_str().unwrap_or(""),
            me["last_name"].as_str().unwrap_or(""),
        ]
        .join(" ")
        .trim()
        .to_owned();
        Ok(AccountInfo {
            user_id,
            display_name,
        })
    }
    pub async fn discover_vaults(
        &self,
        session_id: Uuid,
        cancel: &CancellationToken,
    ) -> Result<Vec<vault_telegram::VaultCandidate>, ApiError> {
        let report = self
            .discover_vaults_with_options(session_id, false, None, cancel)
            .await?;
        if let Some(error) = report.failure {
            return Err(error.into());
        }
        if !report.complete {
            return Err(vault_telegram::TelegramError::IncompleteHistory.into());
        }
        Ok(report.candidates)
    }

    pub async fn discover_vaults_with_options(
        &self,
        session_id: Uuid,
        deep: bool,
        progress: Option<&tokio::sync::watch::Sender<vault_telegram::DiscoveryProgress>>,
        cancel: &CancellationToken,
    ) -> Result<vault_telegram::DiscoveryReport, ApiError> {
        self.discover_vaults_scoped(session_id, deep, false, progress, cancel)
            .await
    }
    pub async fn discover_vaults_scoped(
        &self,
        session_id: Uuid,
        deep: bool,
        bounded: bool,
        progress: Option<&tokio::sync::watch::Sender<vault_telegram::DiscoveryProgress>>,
        cancel: &CancellationToken,
    ) -> Result<vault_telegram::DiscoveryReport, ApiError> {
        let (transport, owner, saved, session_cancel) = {
            let guard = self.session.lock().await;
            let s = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(s, session_id)?;
            let owner = s
                .lease
                .profile()
                .owner_id
                .ok_or_else(|| ApiError::new(ErrorCode::AuthRequired))?;
            let native = s
                .native
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::AuthRequired))?;
            let saved = s.config.saved_discovery_hint(owner);
            (
                native.transport.clone(),
                owner,
                saved,
                native.cancel.clone(),
            )
        };
        let report = tokio::select! {
            biased;
            _ = session_cancel.cancelled() => return Err(ApiError::new(ErrorCode::Cancelled)),
            result = transport.discover_scoped(owner, vault_telegram::DiscoveryOptions { deep, saved }, bounded, progress, cancel) => result?,
        };
        // Save lookup hints, never select or attach a discovered vault. Recheck
        // the session after I/O so results cannot leak into a switched profile.
        let mut guard = self.session.lock().await;
        let s = guard
            .as_mut()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(s, session_id)?;
        for candidate in &report.candidates {
            s.config.remember_discovered_vault(candidate);
        }
        if !report.candidates.is_empty() {
            save_config(&s.lease, &s.config)?;
        }
        Ok(report)
    }
    pub async fn attach_vault(
        &self,
        session_id: Uuid,
        chat_id: vault_domain::ChatId,
        cancel: &CancellationToken,
    ) -> Result<Status, ApiError> {
        let _transition = self.session_transition.lock().await;
        let operation = self.operation_cancellation(session_id, cancel).await?;
        let cancel = &operation.token;
        self.ensure_authorized(session_id, cancel).await?;
        let (transport, owner, context, hint) = {
            let g = self.session.lock().await;
            let s = g
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(s, session_id)?;
            (
                s.native
                    .as_ref()
                    .ok_or_else(|| ApiError::new(ErrorCode::AuthRequired))?
                    .transport
                    .clone(),
                s.lease
                    .profile()
                    .owner_id
                    .ok_or_else(|| ApiError::new(ErrorCode::AuthRequired))?,
                s.context.clone(),
                s.config
                    .discovery_hints
                    .iter()
                    .find(|hint| {
                        hint.chat_id == chat_id && Some(hint.owner_id) == s.lease.profile().owner_id
                    })
                    .copied(),
            )
        };
        let candidate = vault_telegram::inspect_vault_with_hint(
            &transport,
            chat_id,
            owner,
            hint.map(|h| h.vault_id),
            hint.and_then(|h| h.init_message_id),
            cancel,
        )
        .await?;
        let binding = Binding {
            vault_id: candidate.init.vault_id,
            owner_id: owner,
            chat_id,
        };
        let mut g = self.session.lock().await;
        let s = g
            .as_mut()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(s, session_id)?;
        if s.config.binding.is_some_and(|existing| existing != binding) {
            return Err(ApiError::new(ErrorCode::Conflict));
        }
        s.config.binding = Some(binding);
        s.config.init_message_id = Some(candidate.init_message_id);
        save_config(&s.lease, &s.config)?;
        if s.reader.is_none() {
            let db = Database::open(s.lease.database_path(), binding)?;
            s.reader = Some(ProjectionReader::new(db));
        }
        self.start_service(s, context);
        drop(g);
        // CLI must not report an attachment and close before the first audit.
        if let Err(error) = self
            .service_request(session_id, VaultRequest::Sync, cancel)
            .await
            && error.code != ErrorCode::NoVault
        {
            return Err(error);
        }
        self.runtime_status().await
    }
    pub async fn create_vault(
        &self,
        session_id: Uuid,
        cancel: &CancellationToken,
    ) -> Result<Status, ApiError> {
        self.create_vault_named(session_id, None, cancel).await
    }
    pub async fn create_vault_named(
        &self,
        session_id: Uuid,
        title: Option<String>,
        cancel: &CancellationToken,
    ) -> Result<Status, ApiError> {
        if title.as_ref().is_some_and(|title| {
            title.trim().is_empty() || title.chars().count() > 128 || title.contains('\0')
        }) {
            return Err(ApiError::new(ErrorCode::InvalidInput));
        }
        let _transition = self.session_transition.lock().await;
        let operation = self.operation_cancellation(session_id, cancel).await?;
        let cancel = &operation.token;
        self.ensure_authorized(session_id, cancel).await?;
        let (transport, owner) = {
            let mut g = self.session.lock().await;
            let s = g
                .as_mut()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(s, session_id)?;
            if s.config.creation.is_some() || s.config.binding.is_some() {
                return Err(ApiError::diagnostic(
                    ErrorCode::Conflict,
                    "a vault binding or creation intent already exists; resume the existing channel instead of creating another",
                ));
            }
            self.creation_progress(&s.context, vault_sync::Phase::CreatingChannel);
            let owner = s
                .lease
                .profile()
                .owner_id
                .ok_or_else(|| ApiError::new(ErrorCode::AuthRequired))?;
            s.config.creation = Some(CreateIntent {
                vault_id: Uuid::new_v4(),
                stage: CreateStage::CreatingUnknown,
                chat_id: None,
            });
            save_config(&s.lease, &s.config)?;
            (
                s.native
                    .as_ref()
                    .ok_or_else(|| ApiError::new(ErrorCode::AuthRequired))?
                    .transport
                    .clone(),
                owner,
            )
        };
        // A lost create response cannot safely be retried; retain the durable intent
        // until the user explicitly resumes by selecting the resulting channel.
        let channel = transport
            .create_channel_named(owner, title, cancel)
            .await
            .map_err(ApiError::from)?;
        self.resume_created_channel(session_id, channel, cancel)
            .await?;
        let context = self
            .context()
            .await
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        self.events
            .emit(&context, EventData::Runtime(self.runtime_status().await?));
        let _ = self
            .service_request(session_id, VaultRequest::Initialize, cancel)
            .await?;
        self.complete_vault_creation(session_id).await?;
        self.runtime_status().await
    }
    pub async fn resume_vault_creation(
        &self,
        session_id: Uuid,
        chat_id: vault_domain::ChatId,
        cancel: &CancellationToken,
    ) -> Result<Status, ApiError> {
        let _transition = self.session_transition.lock().await;
        let operation = self.operation_cancellation(session_id, cancel).await?;
        let cancel = &operation.token;
        self.ensure_authorized(session_id, cancel).await?;
        let has_intent = {
            let guard = self.session.lock().await;
            let s = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(s, session_id)?;
            if s.config
                .binding
                .is_some_and(|binding| binding.chat_id != chat_id)
            {
                return Err(ApiError::diagnostic(
                    ErrorCode::Conflict,
                    "recovery chat differs from the saved vault binding",
                ));
            }
            if s.config.creation.is_none() && s.config.binding.is_none() {
                return Err(ApiError::diagnostic(
                    ErrorCode::NoVault,
                    "attach the existing channel before resuming its snapshot initialization",
                ));
            }
            s.config.creation.is_some()
        };
        if has_intent {
            let channel = self
                .require_transport(session_id)
                .await?
                .verify_channel(chat_id, self.owner(session_id).await?, cancel)
                .await?;
            self.resume_created_channel(session_id, channel, cancel)
                .await?;
        }
        self.service_request(session_id, VaultRequest::Initialize, cancel)
            .await?;
        self.complete_vault_creation(session_id).await?;
        self.runtime_status().await
    }
    async fn resume_created_channel(
        &self,
        session_id: Uuid,
        channel: ChannelInfo,
        cancel: &CancellationToken,
    ) -> Result<(), ApiError> {
        let (vault, init_unknown, transport) = {
            let mut guard = self.session.lock().await;
            let s = guard
                .as_mut()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(s, session_id)?;
            let intent = s
                .config
                .creation
                .as_mut()
                .ok_or_else(|| ApiError::new(ErrorCode::Conflict))?;
            if intent.chat_id.is_some_and(|id| id != channel.chat_id) {
                return Err(ApiError::diagnostic(
                    ErrorCode::Conflict,
                    "creation intent belongs to a different channel",
                ));
            }
            let unknown = matches!(intent.stage, CreateStage::InitUnknown);
            intent.chat_id = Some(channel.chat_id);
            if matches!(intent.stage, CreateStage::CreatingUnknown) {
                intent.stage = CreateStage::ChannelCreated;
            }
            let vault = intent.vault_id;
            // Journal the confirmed channel before any other I/O. Never create
            // another channel when marker/snapshot publication fails.
            save_config(&s.lease, &s.config)?;
            (
                vault,
                unknown,
                s.native
                    .as_ref()
                    .ok_or_else(|| ApiError::new(ErrorCode::AuthRequired))?
                    .transport
                    .clone(),
            )
        };
        let history =
            vault_telegram::scan_history(&transport, channel.chat_id, 0, None, 1_000_000, cancel)
                .await?;
        let mut init_exists = None;
        let mut has_records = false;
        for message in history {
            if let Some(record) = message.record()? {
                has_records = true;
                if record.vault_id() != vault {
                    return Err(ApiError::diagnostic(
                        ErrorCode::Integrity,
                        "channel records belong to a different vault than the saved creation intent",
                    ));
                }
                if let Record::Init(marker) = record {
                    if marker.owner_telegram_user_id != channel.owner_id || init_exists.is_some() {
                        return Err(ApiError::diagnostic(
                            ErrorCode::Integrity,
                            "VAULT_INIT is duplicated or has an unexpected owner",
                        ));
                    }
                    init_exists = Some(message.id);
                }
                // Existing barriers/copies/commits are checked by initialize;
                // rejecting them here made every partial snapshot unrecoverable.
            }
        }
        let init_id = if let Some(id) = init_exists {
            id
        } else {
            if has_records {
                return Err(ApiError::diagnostic(
                    ErrorCode::Integrity,
                    "channel has protocol records but no VAULT_INIT; publication is blocked",
                ));
            }
            if init_unknown {
                return Err(ApiError::diagnostic(
                    ErrorCode::Timeout,
                    "VAULT_INIT send outcome is still unknown; retry recovery after history catches up; no duplicate was sent",
                ));
            }
            let init = Record::Init(VaultInit {
                vault_id: vault,
                owner_telegram_user_id: channel.owner_id,
                created_by: "kiyora".into(),
                created_at_utc: utc_now(),
            });
            {
                let mut guard = self.session.lock().await;
                let s = guard
                    .as_mut()
                    .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
                check_session(s, session_id)?;
                if let Some(intent) = s.config.creation.as_mut() {
                    intent.stage = CreateStage::InitUnknown;
                }
                save_config(&s.lease, &s.config)?;
                self.creation_progress(&s.context, vault_sync::Phase::PublishingInit);
            }
            match transport
                .send_text(
                    channel.chat_id,
                    encode_text(&init).map_err(|_| ApiError::new(ErrorCode::Integrity))?,
                    cancel,
                )
                .await
            {
                Ok(message) => {
                    let read = transport
                        .message(channel.chat_id, message.id, cancel)
                        .await?
                        .ok_or_else(|| {
                            ApiError::diagnostic(
                                ErrorCode::Integrity,
                                "confirmed VAULT_INIT could not be read back",
                            )
                        })?;
                    if read.record()? != Some(init) {
                        return Err(ApiError::diagnostic(
                            ErrorCode::Integrity,
                            "VAULT_INIT read-back differs from creation intent",
                        ));
                    }
                    message.id
                }
                Err(error) => {
                    if error.definitely_not_sent() {
                        let mut guard = self.session.lock().await;
                        if let Some(s) = guard.as_mut() {
                            check_session(s, session_id)?;
                            if let Some(intent) = s.config.creation.as_mut() {
                                intent.stage = CreateStage::ChannelCreated;
                            }
                            save_config(&s.lease, &s.config)?;
                        }
                    }
                    return Err(error.into());
                }
            }
        };
        let mut guard = self.session.lock().await;
        let s = guard
            .as_mut()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(s, session_id)?;
        let binding = Binding {
            vault_id: vault,
            owner_id: channel.owner_id,
            chat_id: channel.chat_id,
        };
        if s.config.binding.is_some_and(|saved| saved != binding) {
            return Err(ApiError::new(ErrorCode::Conflict));
        }
        s.config.binding = Some(binding);
        s.config.init_message_id = Some(init_id);
        save_config(&s.lease, &s.config)?;
        if s.reader.is_none() {
            s.reader = Some(ProjectionReader::new(Database::open(
                s.lease.database_path(),
                binding,
            )?));
        }
        start_session_service(s, s.context.clone(), &self.events, true);
        if let Ok(mut access) = self.job_access.lock() {
            *access = Some((s.context.clone(), s.jobs.clone()));
        }
        Ok(())
    }

    pub async fn complete_vault_creation(&self, session_id: Uuid) -> Result<(), ApiError> {
        let mut g = self.session.lock().await;
        let s = g
            .as_mut()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(s, session_id)?;
        if s.service
            .as_ref()
            .is_none_or(|service| service.status().mode != RuntimeMode::OnlineReady)
        {
            return Err(ApiError::diagnostic(
                ErrorCode::Readonly,
                "creation cannot be completed until the snapshot and server head are verified",
            ));
        }
        finalize_verified_creation(s)
    }
    async fn owner(&self, session_id: Uuid) -> Result<vault_domain::UserId, ApiError> {
        let g = self.session.lock().await;
        let s = g
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(s, session_id)?;
        s.lease
            .profile()
            .owner_id
            .ok_or_else(|| ApiError::new(ErrorCode::AuthRequired))
    }
    async fn require_transport(&self, session_id: Uuid) -> Result<TdTransport, ApiError> {
        let g = self.session.lock().await;
        let s = g
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(s, session_id)?;
        Ok(s.native
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::AuthRequired))?
            .transport
            .clone())
    }
    fn start_service(&self, s: &mut Session, context: Context) -> Status {
        let status = start_session_service(s, context, &self.events, false);
        if let Ok(mut access) = self.job_access.lock() {
            *access = Some((s.context.clone(), s.jobs.clone()));
        }
        status
    }
    /// Disk cache operations may hash entire media files and fsync the index.
    /// Keep the profile transition gate (and therefore its process lease) in
    /// the blocking worker, never the global session mutex.
    async fn cache_io<T: Send + 'static>(
        &self,
        session_id: Uuid,
        cancel: &CancellationToken,
        work: impl FnOnce(vault_media::CacheManager, Option<VaultService>) -> Result<T, ApiError>
        + Send
        + 'static,
    ) -> Result<T, ApiError> {
        let transition = tokio::select! {
            biased;
            _ = cancel.cancelled() => return Err(ApiError::new(ErrorCode::Cancelled)),
            guard = self.session_transition.clone().lock_owned() => guard,
        };
        let (cache, service) = {
            let guard = self.session.lock().await;
            let s = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(s, session_id)?;
            (s.cache.clone(), s.service.clone())
        };
        if cancel.is_cancelled() {
            return Err(ApiError::new(ErrorCode::Cancelled));
        }
        tokio::task::spawn_blocking(move || {
            let _transition = transition;
            work(cache, service)
        })
        .await
        .map_err(|_| ApiError::new(ErrorCode::Internal))?
    }

    pub async fn service_request(
        &self,
        session_id: Uuid,
        request: VaultRequest,
        cancel: &CancellationToken,
    ) -> Result<VaultResponse, ApiError> {
        self.service_request_with_expected_context(session_id, request, cancel, None)
            .await
    }

    /// Optional collection admission fence. Only DownloadForOffline supports
    /// this contract; other request paths have different ownership rules.
    /// A captured service is immutable with respect to profile/vault identity.
    pub async fn service_request_with_expected_context(
        &self,
        session_id: Uuid,
        mut request: VaultRequest,
        cancel: &CancellationToken,
        expected: Option<(Uuid, Uuid)>,
    ) -> Result<VaultResponse, ApiError> {
        if cancel.is_cancelled() {
            return Err(ApiError::new(ErrorCode::Cancelled));
        }
        if let Some((profile, vault)) = expected {
            if profile.is_nil()
                || vault.is_nil()
                || !matches!(&request, VaultRequest::DownloadForOffline { .. })
            {
                return Err(ApiError::new(ErrorCode::InvalidInput));
            }
            let guard = self.session.lock().await;
            let s = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(s, session_id)?;
            check_expected_download_context(s, profile, vault)?;
        }
        // Track mutations may change a cached successor without changing the
        // queue revision. Cancel before handing the request to the service.
        if matches!(
            &request,
            VaultRequest::RewriteTrack { .. }
                | VaultRequest::EditMetadata { .. }
                | VaultRequest::RelinkSource { .. }
                | VaultRequest::Sync
                | VaultRequest::ImportBackup { .. }
        ) || matches!(&request, VaultRequest::Mutate(mutation) if matches!(mutation.action, vault_domain::Action::TrackRegister { .. } | vault_domain::Action::TrackMetadataUpdate { .. } | vault_domain::Action::TrackMediaReplace { .. } | vault_domain::Action::TrackDelete {} | vault_domain::Action::SourceRelink { .. }))
        {
            let mut guard = self.session.lock().await;
            let s = guard
                .as_mut()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(s, session_id)?;
            self.reconcile_staged_successor(s, true);
        }
        if let VaultRequest::Mutate(mutation) = &request
            && (matches!(mutation.action, vault_domain::Action::FavoriteSet { .. })
                || durable_local_edit(&mutation.action))
        {
            let favorite = matches!(mutation.action, vault_domain::Action::FavoriteSet { .. });
            let transition = self.session_transition.clone().lock_owned().await;
            let local = {
                let guard = self.session.lock().await;
                let s = guard
                    .as_ref()
                    .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
                check_session(s, session_id)?;
                if s.repair_required {
                    return Err(ApiError::new(ErrorCode::DatabaseCorrupt));
                }
                if s.service
                    .as_ref()
                    .is_some_and(|service| !service.is_closed())
                {
                    None
                } else {
                    Some((
                        s.reader
                            .clone()
                            .ok_or_else(|| ApiError::new(ErrorCode::NoVault))?,
                        s.config.device_id.clone(),
                        s.context.clone(),
                    ))
                }
            };
            if let Some((reader, device, context)) = local {
                let mutation = mutation.clone();
                let events = self.events.clone();
                let session = self.session.clone();
                if cancel.is_cancelled() {
                    return Err(ApiError::new(ErrorCode::Cancelled));
                }
                return tokio::spawn(async move {
                    let _transition = transition;
                    let command = if favorite {
                        reader
                            .enqueue_favorite(
                                mutation.op_id,
                                mutation.entity_id,
                                mutation.action.clone(),
                                device,
                            )
                            .await?
                    } else {
                        reader
                            .enqueue_local_edit(
                                mutation.op_id,
                                mutation.entity_id,
                                mutation.action.clone(),
                                device,
                            )
                            .await?
                    };
                    events.emit(&context, EventData::Command(Box::new(command.clone())));
                    if favorite {
                        events.emit(
                            &context,
                            EventData::Library {
                                cursor: reader.cursor().await?.to_string(),
                            },
                        );
                    }
                    // A service can start while the local transaction is
                    // committing. Its initial reconciliation might already
                    // have drained the old outbox; wake it for the new entry.
                    let guard = session.lock().await;
                    if let Some(s) = guard.as_ref().filter(|s| s.context == context)
                        && let Some(service) = &s.service
                    {
                        service.wake_favorite_outbox();
                    }
                    Ok(VaultResponse::Command(Box::new(command)))
                })
                .await
                .map_err(|_| ApiError::new(ErrorCode::Internal))?;
            }
            drop(transition);
        }
        if let VaultRequest::SetCacheQuota { bytes } = request {
            // The durable config update still shares the session lock with
            // other config writers. Keep that transaction intact until all
            // config writers can use a common persistence gate.
            let transition = tokio::select! {
                biased;
                _ = cancel.cancelled() => return Err(ApiError::new(ErrorCode::Cancelled)),
                guard = self.session_transition.clone().lock_owned() => guard,
            };
            let mut guard = self.session.clone().lock_owned().await;
            let s = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(s, session_id)?;
            return tokio::task::spawn_blocking(move || {
                let _transition = transition;
                let s = guard
                    .as_mut()
                    .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
                if bytes == 0 {
                    return Err(ApiError::new(ErrorCode::InvalidInput));
                }
                // Keep the old index and all media intact until the profile
                // configuration has been durably published. The plan holds the
                // cache lock, protecting pins and active download reservations.
                let plan = s.cache.prepare_quota(bytes)?;
                let mut next_config = s.config.clone();
                next_config.cache_quota_bytes = bytes;
                let stats = plan.stats()?;
                let encoded = serde_json::to_vec(&next_config)
                    .map_err(|_| ApiError::new(ErrorCode::Internal))?;
                plan.commit_profile(&s.lease.directory().join("backend.json"), &encoded)?;
                s.config = next_config;
                Ok(VaultResponse::CacheStats(stats))
            })
            .await
            .map_err(|_| ApiError::new(ErrorCode::Internal))?;
        }
        if matches!(
            request,
            VaultRequest::GetCacheStats
                | VaultRequest::RemoveCachedMedia { .. }
                | VaultRequest::ClearLocalCache
                | VaultRequest::PinCachedMedia { .. }
                | VaultRequest::GetDownloadStatus { .. }
        ) {
            return self
                .cache_io(session_id, cancel, move |cache, service| {
                    Ok(match request {
                        VaultRequest::RemoveCachedMedia {
                            track_id,
                            source_id,
                        } => VaultResponse::CacheCleared {
                            bytes_removed: cache
                                .remove_local(&media_cache_key(track_id, source_id))?,
                        },
                        VaultRequest::GetCacheStats => VaultResponse::CacheStats(cache.stats()?),
                        VaultRequest::ClearLocalCache => VaultResponse::CacheCleared {
                            bytes_removed: cache.clear_unpinned()?,
                        },
                        VaultRequest::PinCachedMedia {
                            track_id,
                            source_id,
                            pinned,
                        } => {
                            cache.pin(&media_cache_key(track_id, source_id), pinned)?;
                            VaultResponse::CachePinned
                        }
                        VaultRequest::GetDownloadStatus {
                            download_id,
                            track_id,
                            source_id,
                        } => VaultResponse::Download(if let Some(service) = service {
                            service.download_status(download_id, track_id, source_id)?
                        } else {
                            crate::service::cached_download_status(
                                Some(&cache),
                                download_id,
                                track_id,
                                source_id,
                            )?
                        }),
                        _ => return Err(ApiError::new(ErrorCode::Internal)),
                    })
                })
                .await;
        }
        self.ensure_vault_service(session_id, cancel).await?;
        let service = self
            .capture_request_service(session_id, expected, cancel)
            .await?;
        let mut document = None;
        if let VaultRequest::Import { path, op_id, .. }
        | VaultRequest::PreviewImport {
            path,
            preview_id: op_id,
        } = &mut request
            && path.starts_with("content://")
            && !crate::imports::has_durable_import(&service.reader(), *op_id).await?
        {
            let resolver = self
                .import_resolver
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?;
            let token = cancel.child_token();
            let lifetime = self.job_registry(session_id).await?.cancellation();
            let future = resolver.resolve(path.clone(), *op_id, token.clone());
            tokio::pin!(future);
            let resolved = tokio::select! {
                result=&mut future=>result?,
                _=lifetime.cancelled()=>{token.cancel();let _=future.await;return Err(ApiError::new(ErrorCode::Cancelled));},
            };
            *path = resolved
                .to_str()
                .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?
                .to_owned();
            document = Some(*op_id);
        }
        let result = service.request(request, cancel).await;
        let complete = matches!(
            &result,
            Ok(VaultResponse::ImportReview { .. } | VaultResponse::ImportPreview(_))
        ) || matches!(&result,Ok(VaultResponse::Command(command)) if command.status==vault_db::CommandStatus::Applied);
        if let Some(op) = document
            && complete
            && let Some(resolver) = &self.import_resolver
        {
            let _ = resolver.release(op).await;
        }
        result
    }
    async fn capture_request_service(
        &self,
        session_id: Uuid,
        expected: Option<(Uuid, Uuid)>,
        cancel: &CancellationToken,
    ) -> Result<VaultService, ApiError> {
        let guard = self.session.lock().await;
        if cancel.is_cancelled() {
            return Err(ApiError::new(ErrorCode::Cancelled));
        }
        let s = guard
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(s, session_id)?;
        if let Some((profile, vault)) = expected {
            check_expected_download_context(s, profile, vault)?;
        }
        let service = s.service.as_ref().ok_or_else(|| ApiError::diagnostic(
            ErrorCode::NoVault,
            "vault binding exists but its runtime could not be started; inspect authorization and database diagnostics",
        ))?;
        if let Some((profile, vault)) = expected {
            let context = service.context();
            if context.session_id != session_id
                || context.profile_id != profile
                || context.vault_id != Some(vault)
                || service.reader().binding().vault_id != vault
            {
                return Err(ApiError::diagnostic(
                    ErrorCode::Conflict,
                    "collection service context changed",
                ));
            }
        }
        // Check and clone under the same mutex. No service I/O under this lock.
        Ok(service.clone())
    }

    pub async fn disconnect(&self, session_id: Uuid) -> Result<(), ApiError> {
        self.close_transport(session_id, false).await
    }
    pub async fn logout(&self, session_id: Uuid) -> Result<(), ApiError> {
        self.close_transport(session_id, true).await
    }
    async fn close_transport(&self, session_id: Uuid, logout: bool) -> Result<(), ApiError> {
        let transition = self.session_transition.clone().lock_owned().await;
        let backend = self.clone();
        // Complete accepted teardown even if the IPC waiter is dropped. The
        // transition gate keeps the profile lease alive during detached IO.
        tokio::spawn(async move {
            let _transition = transition;
            let (playback, service, native, context) = {
                let mut guard = backend.session.lock().await;
                let s = guard
                    .as_mut()
                    .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
                check_session(s, session_id)?;
                s.transport_closing = true;
                s.invalidate_playback();
                let native = s.native.take();
                if let Some(native) = &native {
                    native.cancel.cancel();
                }
                (
                    s.take_playback(),
                    s.service.take(),
                    native,
                    s.context.clone(),
                )
            };
            let playback_result = playback.close().await;
            let service_result = if let Some(service) = service {
                service.shutdown().await
            } else {
                Ok(())
            };
            let native_result = if let Some(native) = native {
                if logout {
                    match native.client.logout().await {
                        Ok(()) => Ok(()),
                        Err(error) => {
                            let _ = native.client.close().await;
                            Err(ApiError::from(error))
                        }
                    }
                } else {
                    native.client.close().await.map_err(ApiError::from)
                }
            } else {
                Ok(())
            };
            let result = playback_result.and(service_result).and(native_result);
            let mut guard = backend.session.lock().await;
            let s = guard
                .as_mut()
                .filter(|s| s.context == context && s.transport_closing)
                .ok_or_else(|| ApiError::new(ErrorCode::Conflict))?;
            s.transport_closing = false;
            if logout && result.is_ok() {
                backend
                    .events
                    .emit(&context, EventData::Auth(AuthStatus::Closed));
            }
            result
        })
        .await
        .map_err(|_| ApiError::new(ErrorCode::Internal))?
    }
    pub async fn shutdown(&self) -> Result<(), ApiError> {
        // True application exit can interrupt a create/attach holding the
        // transition gate. Its journal must finish before the session is closed.
        if let Some((_, jobs)) = self
            .job_access
            .lock()
            .map_err(|_| ApiError::new(ErrorCode::Internal))?
            .as_ref()
        {
            jobs.cancel_all();
        }
        let transition = self.session_transition.clone().lock_owned().await;
        let backend = self.clone();
        tokio::spawn(async move {
            let _transition = transition;
            backend.shutdown_inner().await
        })
        .await
        .map_err(|_| ApiError::new(ErrorCode::Internal))?
    }
    async fn shutdown_inner(&self) -> Result<(), ApiError> {
        if let Some((_, jobs)) = self
            .job_access
            .lock()
            .map_err(|_| ApiError::new(ErrorCode::Internal))?
            .take()
        {
            jobs.cancel_all();
        }
        let session = {
            let mut guard = self.session.lock().await;
            if let Some(session) = guard.as_mut() {
                session.settle_staged_successor(true);
            }
            guard.take()
        };
        if let Some(session) = session {
            close_session(session).await?;
        }
        Ok(())
    }
}
async fn activate_session(
    s: &mut Session,
    events: &EventBus,
    cancel: &CancellationToken,
) -> Result<(), ApiError> {
    let native = s
        .native
        .as_mut()
        .ok_or_else(|| ApiError::new(ErrorCode::AuthRequired))?;
    if native.client.auth_status() != AuthStatus::Ready {
        return Err(ApiError::new(ErrorCode::AuthRequired));
    }
    let first = !native.activated;
    if first {
        let me = native
            .client
            .read(serde_json::json!({"@type":"getMe"}), cancel)
            .await?;
        let user_id = vault_domain::UserId::new(td_integer(&me["id"])?)
            .map_err(|_| ApiError::new(ErrorCode::Integrity))?;
        if s.lease
            .profile()
            .owner_id
            .is_some_and(|owner| owner != user_id)
            || s.config.binding.is_some_and(|b| b.owner_id != user_id)
        {
            return Err(ApiError::new(ErrorCode::Conflict));
        }
        // Recheck after getMe: a revocation queued during the request cannot
        // open the writable service with an already closed authorization.
        if native.client.auth_status() != AuthStatus::Ready {
            return Err(ApiError::new(ErrorCode::AuthRequired));
        }
        s.lease.bind_owner(user_id)?;
        native.activated = true;
    }
    if s.config.binding.is_some() && s.reader.is_some() && s.service.is_none() {
        start_session_service(s, s.context.clone(), events, false);
    } else if first && s.service.is_none() {
        events.emit(
            &s.context,
            EventData::Runtime(Status {
                context: s.context.clone(),
                mode: if s.repair_required {
                    RuntimeMode::DegradedReadonly
                } else {
                    RuntimeMode::Discovering
                },
                vault: None,
            }),
        );
    }
    Ok(())
}

// A failed config write leaves the intent available for a subsequent recovery.
fn finalize_verified_creation(s: &mut Session) -> Result<(), ApiError> {
    let Some(intent) = &s.config.creation else {
        return Ok(());
    };
    let Some(binding) = s.config.binding else {
        return Ok(());
    };
    if intent.vault_id != binding.vault_id || intent.chat_id != Some(binding.chat_id) {
        return Err(ApiError::new(ErrorCode::Conflict));
    }
    let verified = s.service.as_ref().is_some_and(|service| {
        let status = service.status();
        status.mode == RuntimeMode::OnlineReady
            && status.vault.is_some_and(|vault| {
                vault.vault_id == binding.vault_id && vault.verified_commit_id.is_some()
            })
    });
    if verified {
        let mut config = s.config.clone();
        config.creation = None;
        save_config(&s.lease, &config)?;
        s.config = config;
    }
    Ok(())
}

fn start_session_service(
    s: &mut Session,
    mut context: Context,
    events: &EventBus,
    defer_creation: bool,
) -> Status {
    if let Some(service) = &s.service {
        return service.status();
    }
    context.vault_id = s.config.binding.map(|b| b.vault_id);
    let status = match (s.native.as_ref().filter(|n| n.activated), s.reader.clone()) {
        (Some(native), Some(reader)) => {
            let engine = SyncEngine::with_projection(
                native.transport.clone(),
                reader,
                s.config.device_id.clone(),
            );
            // A matching durable creation intent proves this is our unfinished
            // publication. An ordinary attached vault must only be audited.
            let resume_creation = s.config.creation.as_ref().is_some_and(|intent| {
                s.config.binding.is_some_and(|binding| {
                    intent.vault_id == binding.vault_id
                        && intent.chat_id == Some(binding.chat_id)
                        && s.config.init_message_id.is_some()
                })
            });
            let service = VaultService::start_td_with_creation_recovery(
                engine,
                context.clone(),
                events.clone(),
                s.cache.clone(),
                resume_creation,
                defer_creation && resume_creation,
            );
            let status = service.status();
            s.service = Some(service);
            status
        }
        _ => Status {
            context: context.clone(),
            mode: RuntimeMode::AuthRequired,
            vault: None,
        },
    };
    if s.context != context {
        s.settle_staged_successor(true);
    }
    s.context = context;
    events.emit(&s.context, EventData::Runtime(status.clone()));
    status
}

async fn close_session(mut session: Session) -> Result<(), ApiError> {
    session.settle_staged_successor(true);
    session.checkpoint_playback_progress();
    session.playback_cancel.cancel();
    session.staged_successor = None;
    // The session has already been detached from the global mutex. Wait for
    // speculative cache IO before releasing the profile's process lock.
    let _successor_idle = session
        .successor_worker
        .clone()
        .acquire_owned()
        .await
        .map_err(|_| ApiError::new(ErrorCode::Internal))?;
    session.jobs.shutdown().await;
    // A playback failure must not skip the vault service, TDLib transport or
    // queue flush. Profile deletion may release its filesystem lock only
    // after all four shutdown paths have been attempted.
    let playback_result = session.close_playback().await;
    let service_result = if let Some(service) = session.service.take() {
        service.shutdown().await
    } else {
        Ok(())
    };
    let native_result = if let Some(native) = session.native.take() {
        native.client.close().await.map_err(ApiError::from)
    } else {
        Ok(())
    };
    let checkpoint_result = session.queue.finish_checkpoint().await;
    playback_result?;
    service_result?;
    native_result?;
    checkpoint_result?;
    Ok(())
}
fn spawn_listening_writer(
    reader: ProjectionReader,
    context: Context,
    events: EventBus,
    mut listening: tokio::sync::mpsc::UnboundedReceiver<vault_media::QualifiedListening>,
) -> tokio::task::JoinHandle<()> {
    // Capture the exact profile reader; a delayed write must never target the
    // active session after a profile switch. No session lock is needed.
    tokio::spawn(async move {
        while let Some(occurrence) = listening.recv().await {
            match reader
                .record_completed_play(
                    occurrence.track_id,
                    occurrence.playback_id,
                    occurrence.at_ms,
                )
                .await
            {
                Ok(()) => {
                    // Home's recently played query follows the existing
                    // library invalidation, also used for local favorites.
                    match reader.cursor().await {
                        Ok(cursor) => events.emit(
                            &context,
                            EventData::Library {
                                cursor: cursor.to_string(),
                            },
                        ),
                        Err(error) => events.emit(&context, EventData::Warning(error.into())),
                    }
                }
                Err(error) => events.emit(&context, EventData::Warning(error.into())),
            }
        }
    })
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod session_lock_tests {
    use super::*;
    use std::time::Duration;
    use vault_domain::{Action, ChatId, Event, MessageId, Metadata, Source, UserId};

    async fn fixture() -> (tempfile::TempDir, Backend, Context, Vec<Uuid>) {
        let root = tempfile::tempdir().unwrap();
        let backend = Backend::new(ProfileStore::at(root.path()).unwrap(), "missing-tdjson.so");
        let profile = backend.create_profile("Playback".into()).unwrap();
        let context = backend
            .switch_profile(profile.profile_id)
            .await
            .unwrap()
            .context;
        let binding = Binding {
            vault_id: Uuid::new_v4(),
            owner_id: UserId::new(42).unwrap(),
            chat_id: ChatId::new(-100).unwrap(),
        };
        let tracks: Vec<_> = (0..2).map(|_| Uuid::new_v4()).collect();
        let mut db = Database::open(root.path().join("fixture.sqlite"), binding).unwrap();
        for (index, &track) in tracks.iter().enumerate() {
            db.apply_record(
                MessageId::new(index as i64 + 1).unwrap(),
                &Record::Event(Box::new(Event {
                    vault_id: binding.vault_id,
                    op_id: Uuid::new_v4(),
                    device_id: "fixture".into(),
                    base_generation: 0,
                    entity_id: track,
                    action: Action::TrackRegister {
                        metadata: Metadata {
                            title: "Tone".into(),
                            duration_ms: 1000,
                            ..Default::default()
                        },
                        source: Source {
                            source_id: Uuid::new_v4(),
                            chat_id: binding.chat_id,
                            message_id: MessageId::new(index as i64 + 100).unwrap(),
                            sha256: None,
                            size_bytes: None,
                        },
                    },
                })),
            )
            .unwrap();
        }
        backend.session.lock().await.as_mut().unwrap().reader = Some(ProjectionReader::new(db));
        backend
            .set_queue(context.session_id, tracks.clone(), 0, false)
            .await
            .unwrap();
        backend
            .session
            .lock()
            .await
            .as_mut()
            .unwrap()
            .restore_pending = true;
        (root, backend, context, tracks)
    }

    #[tokio::test]
    async fn collection_service_capture_rejects_same_session_rebind_and_profile_switch() {
        let (_root, backend, initial, _) = fixture().await;
        let token = CancellationToken::new();
        let binding_a = Binding {
            vault_id: Uuid::new_v4(),
            owner_id: UserId::new(42).unwrap(),
            chat_id: ChatId::new(-100).unwrap(),
        };
        let binding_b = Binding {
            vault_id: Uuid::new_v4(),
            ..binding_a
        };
        let make_service = |binding: Binding, context: Context, cache| {
            let server = vault_testkit::FakeServer::new(binding.chat_id, binding.owner_id);
            VaultService::start_with_cache(
                SyncEngine::new(
                    server.client().unwrap(),
                    Database::memory(binding).unwrap(),
                    "fixture".into(),
                ),
                context,
                EventBus::default(),
                cache,
            )
        };
        let old_service = {
            let mut guard = backend.session.lock().await;
            let session = guard.as_mut().unwrap();
            session.context.vault_id = Some(binding_a.vault_id);
            session.config.binding = Some(binding_a);
            let service = make_service(binding_a, session.context.clone(), session.cache.clone());
            session.service = Some(service.clone());
            service
        };
        let preflight = backend
            .session_info(initial.session_id)
            .await
            .unwrap()
            .context;
        let expected = Some((preflight.profile_id, binding_a.vault_id));
        backend
            .ensure_vault_service(initial.session_id, &token)
            .await
            .unwrap();
        // Deterministically interpose the rebind between the successful
        // preflight/ensure and the exact capture used by service_request.
        let new_service = {
            let mut guard = backend.session.lock().await;
            let session = guard.as_mut().unwrap();
            session.context.vault_id = Some(binding_b.vault_id);
            session.config.binding = Some(binding_b);
            let service = make_service(binding_b, session.context.clone(), session.cache.clone());
            session.service = Some(service.clone());
            service
        };
        assert!(
            matches!(backend.capture_request_service(initial.session_id, expected, &token).await,
            Err(e) if e.code == ErrorCode::Conflict)
        );
        let request = || VaultRequest::DownloadForOffline {
            download_id: Uuid::new_v4(),
            track_id: Uuid::new_v4(),
            source_id: Uuid::new_v4(),
            pinned: true,
        };
        assert!(
            matches!(backend.service_request_with_expected_context(initial.session_id, request(), &token, expected).await,
            Err(e) if e.code == ErrorCode::Conflict)
        );
        // Legacy clone still works, and the matching guarded clone uses the
        // new immutable service identity. No wrong-context job was admitted.
        let current = Some((initial.profile_id, binding_b.vault_id));
        for fence in [None, current] {
            let captured = backend
                .capture_request_service(initial.session_id, fence, &token)
                .await
                .unwrap();
            assert_eq!(captured.context().vault_id, Some(binding_b.vault_id));
        }
        assert!(new_service.downloads().unwrap().is_empty());
        assert!(old_service.downloads().unwrap().is_empty());
        // Even inconsistent session/service publication fails closed.
        {
            let mut guard = backend.session.lock().await;
            guard.as_mut().unwrap().service = Some(old_service.clone());
        }
        assert!(
            matches!(backend.capture_request_service(initial.session_id, current, &token).await,
            Err(e) if e.code == ErrorCode::Conflict)
        );
        {
            let mut guard = backend.session.lock().await;
            guard.as_mut().unwrap().service = Some(new_service.clone());
        }
        let cancelled = CancellationToken::new();
        cancelled.cancel();
        for fence in [None, current] {
            assert!(
                matches!(backend.service_request_with_expected_context(initial.session_id, request(), &cancelled, fence).await,
                Err(e) if e.code == ErrorCode::Cancelled)
            );
        }
        assert!(
            matches!(backend.service_request_with_expected_context(initial.session_id, VaultRequest::GetCacheStats, &token, current).await,
            Err(e) if e.code == ErrorCode::InvalidInput)
        );
        assert!(matches!(
            backend
                .service_request(initial.session_id, VaultRequest::GetCacheStats, &token)
                .await,
            Ok(VaultResponse::CacheStats(_))
        ));
        old_service.shutdown().await.unwrap();
        // A matching context and the legacy request both still admit durable
        // jobs against the selected service. Cancel through the old API.
        let mut admitted = Vec::new();
        for fence in [current, None] {
            let result = if fence.is_some() {
                backend
                    .service_request_with_expected_context(
                        initial.session_id,
                        request(),
                        &token,
                        fence,
                    )
                    .await
            } else {
                backend
                    .service_request(initial.session_id, request(), &token)
                    .await
            }
            .unwrap();
            let VaultResponse::Download(info) = result else {
                panic!("expected admission receipt")
            };
            assert_eq!(info.state, crate::DownloadState::Queued);
            admitted.push(info.download_id);
        }
        assert_eq!(new_service.downloads().unwrap().len(), 2);
        for &download_id in &admitted {
            assert!(matches!(
                backend.service_request(initial.session_id, VaultRequest::CancelDownload { download_id }, &token).await.unwrap(),
                VaultResponse::Download(info) if info.download_id == download_id && info.state == crate::DownloadState::Cancelled
            ));
        }
        assert!(old_service.downloads().unwrap().is_empty());
        let other = backend.create_profile("Other".into()).unwrap();
        backend.switch_profile(other.profile_id).await.unwrap();
        assert!(
            matches!(backend.capture_request_service(initial.session_id, current, &token).await,
            Err(e) if e.code == ErrorCode::Conflict)
        );
        let retained = new_service.downloads().unwrap();
        assert_eq!(retained.len(), 2);
        assert!(
            retained
                .iter()
                .all(|info| admitted.contains(&info.download_id)
                    && info.state == crate::DownloadState::Cancelled)
        );
        backend.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn cache_worker_does_not_hold_session_lock_and_pins_profile_after_caller_drop() {
        let (_root, backend, context, tracks) = fixture().await;
        let (entered, started) = tokio::sync::oneshot::channel();
        let (release, blocked) = std::sync::mpsc::channel();
        let (finished, completed) = tokio::sync::oneshot::channel();
        let session_id = context.session_id;
        let worker = tokio::spawn({
            let backend = backend.clone();
            async move {
                backend
                    .cache_io(session_id, &CancellationToken::new(), move |cache, _| {
                        let _ = entered.send(());
                        blocked.recv_timeout(Duration::from_secs(5)).unwrap();
                        let stats = cache.stats()?;
                        let _ = finished.send(());
                        Ok(stats)
                    })
                    .await
            }
        });
        started.await.unwrap();
        let paused = tokio::time::timeout(
            Duration::from_secs(1),
            backend.control_playback(session_id, PlaybackAction::Pause),
        )
        .await;
        let next = tokio::time::timeout(
            Duration::from_secs(1),
            backend.reserve_navigation(session_id, PlaybackAction::Next, None),
        )
        .await;
        worker.abort();
        assert!(backend.session_transition.try_lock().is_err());
        // An already accepted cache worker retains the profile transition gate
        // even after its caller is gone; a second cache request can cancel.
        let cancelled = CancellationToken::new();
        cancelled.cancel();
        let second = backend
            .cache_io(session_id, &cancelled, |_, _| Ok(()))
            .await;
        release.send(()).unwrap();
        completed.await.unwrap();
        assert_eq!(second.unwrap_err().code, ErrorCode::Cancelled);
        assert!(
            matches!(paused.unwrap().unwrap(), vault_media::PlaybackState::Paused { track_id, .. } if track_id == tracks[0])
        );
        assert_eq!(next.unwrap().unwrap().unwrap().track_id, tracks[1]);
        assert_eq!(
            backend
                .playback_queue(session_id, 0, 2)
                .await
                .unwrap()
                .info
                .position,
            Some(1)
        );
        let second_profile = backend.create_profile("Other".into()).unwrap();
        backend
            .switch_profile(second_profile.profile_id)
            .await
            .unwrap();
        assert_eq!(
            backend
                .cache_io(session_id, &CancellationToken::new(), |_, _| Ok(()))
                .await
                .unwrap_err()
                .code,
            ErrorCode::Conflict
        );
        backend.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn disconnect_and_logout_release_session_lock_while_draining_history_writer() {
        for logout in [false, true] {
            let (_root, backend, context, _) = fixture().await;
            let (release, blocked) = tokio::sync::oneshot::channel();
            backend
                .session
                .lock()
                .await
                .as_mut()
                .unwrap()
                .listening_writer = Some(tokio::spawn(async move {
                let _ = blocked.await;
            }));
            let session_id = context.session_id;
            let closing = tokio::spawn({
                let backend = backend.clone();
                async move {
                    if logout {
                        backend.logout(session_id).await
                    } else {
                        backend.disconnect(session_id).await
                    }
                }
            });
            tokio::time::timeout(Duration::from_secs(2), async {
                loop {
                    if backend
                        .session
                        .lock()
                        .await
                        .as_ref()
                        .unwrap()
                        .transport_closing
                    {
                        break;
                    }
                    tokio::task::yield_now().await;
                }
            })
            .await
            .unwrap();
            let pause = tokio::time::timeout(
                Duration::from_secs(1),
                backend.control_playback(session_id, PlaybackAction::Pause),
            )
            .await;
            let next = tokio::time::timeout(
                Duration::from_secs(1),
                backend.control_playback(session_id, PlaybackAction::Next),
            )
            .await;
            let still_context =
                tokio::time::timeout(Duration::from_secs(1), backend.context()).await;
            assert!(backend.session_transition.try_lock().is_err());
            assert!(!closing.is_finished());
            release.send(()).unwrap();
            closing.await.unwrap().unwrap();
            assert_eq!(pause.unwrap().unwrap_err().code, ErrorCode::Conflict);
            assert_eq!(next.unwrap().unwrap_err().code, ErrorCode::Conflict);
            assert_eq!(still_context.unwrap(), Some(context.clone()));
            assert_eq!(backend.context().await, Some(context));
            assert!(matches!(
                backend.playback_state(session_id).await.unwrap(),
                vault_media::PlaybackState::Idle
            ));
            assert!(backend.local_reader(session_id).await.is_ok());
            backend.shutdown().await.unwrap();
        }
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod listening_writer_tests {
    use super::*;
    use vault_domain::{ChatId, UserId};

    #[tokio::test]
    async fn listening_writer_drains_occurrences_into_the_originating_profile() {
        let root = tempfile::tempdir().unwrap();
        let binding = Binding {
            vault_id: Uuid::new_v4(),
            owner_id: UserId::new(42).unwrap(),
            chat_id: ChatId::new(-100).unwrap(),
        };
        let original_path = root.path().join("original.sqlite");
        let other_path = root.path().join("other.sqlite");
        let original = ProjectionReader::new(Database::open(&original_path, binding).unwrap());
        let other = ProjectionReader::new(Database::open(&other_path, binding).unwrap());
        let context = Context {
            profile_id: Uuid::new_v4(),
            session_id: Uuid::new_v4(),
            vault_id: Some(binding.vault_id),
        };
        let (sender, receiver) = tokio::sync::mpsc::unbounded_channel();
        let writer =
            spawn_listening_writer(original.clone(), context, EventBus::default(), receiver);
        let track_id = Uuid::new_v4();
        let first = vault_media::QualifiedListening {
            track_id,
            playback_id: Uuid::new_v4(),
            at_ms: 100,
        };
        let second = vault_media::QualifiedListening {
            track_id,
            playback_id: Uuid::new_v4(),
            at_ms: 200,
        };
        sender.send(first).unwrap();
        sender.send(second).unwrap();
        sender.send(first).unwrap();
        drop(sender);
        writer.await.unwrap();
        assert!(other.listening_history().await.unwrap().is_empty());
        drop(original);
        let history = Database::open(original_path, binding)
            .unwrap()
            .listening_history()
            .unwrap();
        assert_eq!(history.len(), 1);
        assert_eq!(history[0].completed_plays, 2);
        assert_eq!(history[0].last_playback_id, second.playback_id);
    }
}
fn check_expected_download_context(
    session: &Session,
    profile: Uuid,
    vault: Uuid,
) -> Result<(), ApiError> {
    if session.context.profile_id != profile
        || session.context.vault_id != Some(vault)
        || session.config.binding.map(|binding| binding.vault_id) != Some(vault)
    {
        Err(ApiError::diagnostic(
            ErrorCode::Conflict,
            "collection profile or vault changed",
        ))
    } else {
        Ok(())
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod import_drafts_gate_tests {
    use super::*;
    use vault_db::import_drafts::{ImportDraftDb, ImportDraftRow};
    use vault_domain::{ChatId, UserId};

    #[tokio::test]
    async fn draft_storage_is_profile_and_vault_fenced_across_session_switches() {
        let root = tempfile::tempdir().unwrap();
        let backend = Backend::new(ProfileStore::at(root.path()).unwrap(), "missing-tdjson.so");
        let profile = backend.create_profile("First".into()).unwrap();
        let other = backend.create_profile("Second".into()).unwrap();
        let first = backend.switch_profile(profile.profile_id).await.unwrap();
        let binding = Binding {
            vault_id: Uuid::new_v4(),
            owner_id: UserId::new(42).unwrap(),
            chat_id: ChatId::new(-100).unwrap(),
        };
        {
            let mut guard = backend.session.lock().await;
            let active = guard.as_mut().unwrap();
            active.context.vault_id = Some(binding.vault_id);
            active.config.binding = Some(binding);
        }
        let id = Uuid::new_v4();
        backend
            .import_drafts_io(
                first.context.session_id,
                binding.vault_id,
                move |path, vault| {
                    ImportDraftDb::open(path, vault)?
                        .apply(
                            &[ImportDraftRow {
                                draft_id: id,
                                json: format!(r#"{{"id":"{id}","request":{{"writeTags":true}}}}"#),
                            }],
                            &[],
                        )
                        .map_err(ApiError::from)
                },
            )
            .await
            .unwrap();

        let mismatched_vault = backend
            .import_drafts_io(first.context.session_id, Uuid::new_v4(), |_, _| Ok(()))
            .await
            .unwrap_err();
        assert_eq!(mismatched_vault.code, ErrorCode::Conflict);
        let second = backend.switch_profile(other.profile_id).await.unwrap();
        let stale_session = backend
            .import_drafts_io(first.context.session_id, binding.vault_id, |_, _| Ok(()))
            .await
            .unwrap_err();
        assert_eq!(stale_session.code, ErrorCode::Conflict);
        assert_ne!(second.context.profile_id, profile.profile_id);
        assert!(
            root.path()
                .join("profiles")
                .join(profile.profile_id.to_string())
                .join("user-import-drafts.sqlite")
                .exists()
        );
        assert!(
            !root
                .path()
                .join("profiles")
                .join(other.profile_id.to_string())
                .join("user-import-drafts.sqlite")
                .exists()
        );
        backend.shutdown().await.unwrap();
    }
}

fn check_session(session: &Session, expected: Uuid) -> Result<(), ApiError> {
    if session.context.session_id != expected || session.transport_closing {
        Err(ApiError::new(ErrorCode::Conflict))
    } else {
        Ok(())
    }
}
fn load_config(lease: &ProfileLease) -> Result<ProfileConfig, ApiError> {
    let path = lease.directory().join("backend.json");
    if !path.exists() {
        return Ok(ProfileConfig::fresh());
    }
    let metadata = std::fs::symlink_metadata(&path)?;
    if metadata.file_type().is_symlink() || metadata.len() > 16 * 1024 {
        return Err(ApiError::new(ErrorCode::Integrity));
    }
    let config: ProfileConfig = serde_json::from_slice(&std::fs::read(path)?)
        .map_err(|_| ApiError::new(ErrorCode::Integrity))?;
    if config.schema != 2 || config.device_id.is_empty() || config.cache_quota_bytes == 0 {
        return Err(ApiError::new(ErrorCode::Integrity));
    }
    Ok(config)
}
fn save_config(lease: &ProfileLease, config: &ProfileConfig) -> Result<(), ApiError> {
    vault_media::CacheManager::ensure_profile_quota_clean(&lease.cache_path())?;
    save_config_with_hook(lease.directory(), config, |_| Ok(()))
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ConfigSaveStage {
    BeforeRename,
    AfterRename,
}

/// Keeping the two fault points in this writer lets tests exercise the real
/// atomic config publication sequence, including an error after rename.
fn save_config_with_hook(
    dir: &std::path::Path,
    config: &ProfileConfig,
    mut after_stage: impl FnMut(ConfigSaveStage) -> Result<(), ApiError>,
) -> Result<(), ApiError> {
    let bytes = serde_json::to_vec(config).map_err(|_| ApiError::new(ErrorCode::Internal))?;
    let mut temp = tempfile::NamedTempFile::new_in(dir)?;
    use std::io::Write;
    temp.write_all(&bytes)?;
    temp.as_file().sync_all()?;
    after_stage(ConfigSaveStage::BeforeRename)?;
    temp.persist(dir.join("backend.json"))
        .map_err(|e| ApiError::from(e.error))?;
    after_stage(ConfigSaveStage::AfterRename)?;
    #[cfg(unix)]
    std::fs::File::open(dir)?.sync_all()?;
    Ok(())
}
fn td_integer(value: &serde_json::Value) -> Result<i64, ApiError> {
    value
        .as_i64()
        .or_else(|| value.as_str().and_then(|s| s.parse().ok()))
        .ok_or_else(|| ApiError::new(ErrorCode::Integrity))
}
fn utc_now() -> String {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let days = (now / 86400) as i64;
    let (year, month, day) = civil_from_days(days);
    let secs = now % 86400;
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z",
        secs / 3600,
        (secs % 3600) / 60,
        secs % 60
    )
}
fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let z = days + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = z - era * 146097;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let mut y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = mp + if mp < 10 { 3 } else { -9 };
    y += i64::from(m <= 2);
    (y, m as u32, d as u32)
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod discovery_config_tests {
    use super::*;
    use vault_domain::{ChatId, MessageId, UserId};

    #[test]
    fn old_profile_config_loads_without_discovery_hints() {
        let old = serde_json::json!({"schema":2,"device_id":"old-device","api_id":null,"binding":null,"creation":null});
        let config: ProfileConfig = serde_json::from_value(old).unwrap();
        assert!(config.init_message_id.is_none());
        assert!(config.discovery_hints.is_empty());
        assert!(
            serde_json::to_value(config)
                .unwrap()
                .get("discovery_hints")
                .is_none()
        );
    }

    #[test]
    fn hints_stay_with_the_profile_and_never_replace_a_selected_binding() {
        let mut config = ProfileConfig::fresh();
        let owner = UserId::new(42).unwrap();
        let binding = Binding {
            chat_id: ChatId::new(-100).unwrap(),
            owner_id: owner,
            vault_id: Uuid::from_u128(1),
        };
        config.binding = Some(binding);
        let mut candidate = vault_telegram::VaultCandidate {
            protocol: vault_protocol::PROTOCOL,
            channel: ChannelInfo {
                chat_id: binding.chat_id,
                owner_id: owner,
                title: "renamed".into(),
            },
            init: VaultInit {
                vault_id: binding.vault_id,
                owner_telegram_user_id: owner,
                created_by: "kiyora".into(),
                created_at_utc: "2026-10-25T00:00:00Z".into(),
            },
            init_message_id: MessageId::new(2 << 20).unwrap(),
        };
        config.remember_discovered_vault(&candidate);
        assert_eq!(config.init_message_id, Some(candidate.init_message_id));
        assert_eq!(
            config.saved_discovery_hint(owner).unwrap().chat_id,
            binding.chat_id
        );
        for n in 101..301 {
            candidate.channel.chat_id = ChatId::new(-n).unwrap();
            candidate.init.vault_id = Uuid::from_u128(n as u128);
            config.remember_discovered_vault(&candidate);
        }
        assert_eq!(config.binding, Some(binding));
        assert_eq!(config.discovery_hints.len(), 40);
        assert_eq!(config.init_message_id, Some(candidate.init_message_id));
        let bytes = serde_json::to_vec(&config).unwrap();
        assert!(bytes.len() < 16 * 1024);
        let restored: ProfileConfig = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(restored.discovery_hints.len(), 40);
        let mut unbound = restored;
        unbound.binding = None;
        assert_eq!(
            unbound.saved_discovery_hint(owner).unwrap().chat_id,
            candidate.channel.chat_id
        );
        assert!(
            unbound
                .saved_discovery_hint(UserId::new(43).unwrap())
                .is_none()
        );
        assert!(ProfileConfig::fresh().discovery_hints.is_empty());
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod quota_config_transaction_tests {
    use super::*;
    use sha2::{Digest, Sha256};

    #[test]
    fn quota_write_failure_at_both_rename_sides_preserves_cached_media() {
        for failure in [ConfigSaveStage::BeforeRename, ConfigSaveStage::AfterRename] {
            let dir = tempfile::tempdir().unwrap();
            let root = dir.path().join("cache");
            let cache = vault_media::CacheManager::open(&root, 120).unwrap();
            for (key, pinned) in [("pinned", true), ("victim", false)] {
                let bytes = vec![key.as_bytes()[0]; 40];
                let source = dir.path().join(format!("{key}.source"));
                std::fs::write(&source, &bytes).unwrap();
                let digest = hex::encode(Sha256::digest(&bytes));
                drop(cache.insert(key.into(), &source, &digest, pinned).unwrap());
            }
            let entries = cache.entries().unwrap();
            let old = ProfileConfig::fresh();
            save_config_with_hook(dir.path(), &old, |_| Ok(())).unwrap();
            let mut next = old.clone();
            next.cache_quota_bytes = 40;

            let planned = cache.prepare_quota(40).unwrap();
            let result = save_config_with_hook(dir.path(), &next, |stage| {
                if stage == failure {
                    Err(ApiError::new(ErrorCode::Internal))
                } else {
                    Ok(())
                }
            });
            assert!(result.is_err());
            // Exercise the independent config writer; SetCacheQuota now uses
            // the cache's durable undo journal instead of this manual rollback.
            save_config_with_hook(dir.path(), &old, |_| Ok(())).unwrap();
            drop(planned);

            assert_eq!(cache.stats().unwrap().quota_bytes, 120);
            assert_eq!(cache.entries().unwrap(), entries);
            for entry in &entries {
                assert!(root.join(format!("{}.media", entry.file_id)).exists());
            }
            assert_eq!(
                serde_json::from_slice::<ProfileConfig>(
                    &std::fs::read(dir.path().join("backend.json")).unwrap()
                )
                .unwrap()
                .cache_quota_bytes,
                old.cache_quota_bytes
            );
            drop(cache);
            let reopened = vault_media::CacheManager::open(&root, 120).unwrap();
            assert_eq!(reopened.entries().unwrap(), entries);
        }
    }

    #[tokio::test]
    async fn profile_switch_recovers_pending_quota_before_cache_reconciliation() {
        let dir = tempfile::tempdir().unwrap();
        let store = ProfileStore::at(dir.path()).unwrap();
        let backend = Backend::new(ProfileStore::at(dir.path()).unwrap(), "missing-tdjson.so");
        let profile = backend.create_profile("Quota recovery".into()).unwrap();
        let session_id = backend
            .switch_profile(profile.profile_id)
            .await
            .unwrap()
            .context
            .session_id;
        let cancel = CancellationToken::new();
        backend
            .service_request(
                session_id,
                VaultRequest::SetCacheQuota { bytes: 160 },
                &cancel,
            )
            .await
            .unwrap();
        let (root, config_path, entries) = {
            let guard = backend.session.lock().await;
            let session = guard.as_ref().unwrap();
            for (key, pinned) in [("pinned", true), ("victim", false)] {
                let source = dir.path().join(format!("{key}.source"));
                let bytes = vec![key.as_bytes()[0]; 40];
                std::fs::write(&source, &bytes).unwrap();
                let digest = hex::encode(Sha256::digest(&bytes));
                drop(
                    session
                        .cache
                        .insert(key.into(), &source, &digest, pinned)
                        .unwrap(),
                );
            }
            (
                session.lease.cache_path(),
                session.lease.directory().join("backend.json"),
                session.cache.entries().unwrap(),
            )
        };
        backend.shutdown().await.unwrap();

        // Emulate interruption after both new files were published, but before
        // the undo journal was removed. Reconcile would otherwise delete the
        // now-unindexed victim before the failed shrink can be rolled back.
        let old_config = std::fs::read(&config_path).unwrap();
        let index_path = root.join("index.json");
        let old_index: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&index_path).unwrap()).unwrap();
        let journal = root.join("quota-undo.v1.json");
        std::fs::write(
            &journal,
            serde_json::to_vec(
                &serde_json::json!({"schema": 1, "old_config": old_config, "old_index": old_index}),
            )
            .unwrap(),
        )
        .unwrap();
        let mut new_index = old_index.clone();
        new_index["entries"]
            .as_object_mut()
            .unwrap()
            .remove("victim");
        std::fs::write(&index_path, serde_json::to_vec(&new_index).unwrap()).unwrap();
        let mut new_config: ProfileConfig = serde_json::from_slice(&old_config).unwrap();
        new_config.cache_quota_bytes = 40;
        std::fs::write(&config_path, serde_json::to_vec(&new_config).unwrap()).unwrap();
        {
            let lease = store.acquire(profile.profile_id).unwrap();
            assert_eq!(
                save_config(&lease, &new_config).unwrap_err().code,
                ErrorCode::Conflict
            );
        }
        let reopened = backend.switch_profile(profile.profile_id).await.unwrap();
        assert_ne!(reopened.context.session_id, session_id);
        {
            let guard = backend.session.lock().await;
            let session = guard.as_ref().unwrap();
            assert_eq!(session.config.cache_quota_bytes, 160);
            assert_eq!(session.cache.stats().unwrap().quota_bytes, 160);
            assert_eq!(session.cache.entries().unwrap(), entries);
            assert!(!journal.exists());
            for entry in &entries {
                assert!(root.join(format!("{}.media", entry.file_id)).exists());
            }
        }
        backend.shutdown().await.unwrap();
    }
}
