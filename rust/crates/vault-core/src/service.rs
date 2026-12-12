use crate::*;
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tokio::sync::{broadcast, mpsc, oneshot, watch};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;
use vault_sync::{ProjectionReader, RuntimeMode, SyncEngine, SyncError};
use vault_telegram::{AuthStatus, TdTransport, Telegram, Update};

// A native connection may still be opening after authorization succeeds.
// Generic transports without a readiness snapshot rely on their sync result.
type ConnectionGate = Arc<dyn Fn() -> Option<RuntimeMode> + Send + Sync>;

fn native_connection_gate(transport: &TdTransport) -> ConnectionGate {
    let client = transport.client().clone();
    Arc::new(move || {
        if client.auth_status() != AuthStatus::Ready {
            Some(RuntimeMode::AuthRequired)
        } else if client.connection_state()["@type"] == "connectionStateReady" {
            None
        } else {
            Some(RuntimeMode::Reconnecting)
        }
    })
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct RestoreSession {
    fingerprint: String,
    plan: vault_snapshot::backup::RestorePlan,
}

struct Job {
    request: VaultRequest,
    cancel: CancellationToken,
    reply: oneshot::Sender<Result<VaultResponse, ApiError>>,
}
struct PlaybackJob {
    track_id: Uuid,
    source_id: Uuid,
    cancel: CancellationToken,
    reply: oneshot::Sender<Result<vault_media::PlaybackInput, ApiError>>,
}
const MAX_ACTIVE_DOWNLOADS: usize = 3;
const MAX_AUTOMATIC_DOWNLOADS: usize = 2;
const MAX_QUEUED_DOWNLOADS: usize = 64;
const MAX_DOWNLOAD_RECEIPTS: usize = 512;
const DOWNLOAD_JOURNAL_PREFIX: &str = "offline-downloads.v1:";
const MAX_DOWNLOAD_JOURNAL_BYTES: usize = 512 * 1024;

fn active_download(state: &DownloadState) -> bool {
    matches!(state, DownloadState::Queued | DownloadState::Downloading)
}

/// Paused downloads occupy a durable source reservation, but consume neither
/// a parallel transfer slot nor a runnable queue slot.
fn resumable_download(state: &DownloadState) -> bool {
    active_download(state) || *state == DownloadState::Paused
}

/// Only reducer-validated, already-versioned edits can enter the durable
/// offline outbox. Legacy mutations without an expected revision still use
/// their existing online semantics, since silently rebasing them after a
/// remote edit would discard another device's work.
pub(crate) fn durable_local_edit(action: &vault_domain::Action) -> bool {
    use vault_domain::Action;
    match action {
        Action::TrackMetadataUpdate { patch } => patch.expected_order.is_some(),
        Action::PlaylistMetadataUpdate { patch } => patch.expected_order.is_some(),
        Action::PlaylistTrackAdd { .. }
        | Action::PlaylistTrackRemove { .. }
        | Action::PlaylistEntryMove { .. } => true,
        _ => false,
    }
}

struct DownloadJob {
    cancel: CancellationToken,
    info: DownloadInfo,
    source_id: Uuid,
    requested_pinned: bool,
    cancel_requested: bool,
    order: u64,
    updated: Instant,
    task: Option<tokio::task::JoinHandle<()>>,
    wake: Arc<tokio::sync::Notify>,
    /// Serialize pause/resume for this specific occurrence without holding
    /// the whole queue lock while waiting for an earlier transfer to drain.
    control: Arc<tokio::sync::Mutex<()>>,
}
/// Only explicit offline downloads are durable. Playback read-ahead must not
/// revive a previously listened-to track when a profile is opened again.
#[derive(Clone, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct DownloadReceipt {
    source_id: Uuid,
    info: DownloadInfo,
}

struct DownloadJournal {
    // A separate, short-lived SQLite writer operation avoids waiting behind
    // the sync actor's network work. The profile lease already excludes other
    // processes; Database::open uses WAL and synchronous=FULL.
    database: Option<vault_db::Database>,
    key: String,
    receipts: Vec<DownloadReceipt>,
}

impl DownloadJournal {
    fn open(
        path: Option<std::path::PathBuf>,
        binding: vault_db::Binding,
        profile_id: Uuid,
    ) -> Result<Self, ApiError> {
        let key = format!("{DOWNLOAD_JOURNAL_PREFIX}{profile_id}");
        let database = path
            .map(|path| vault_db::Database::open(path, binding))
            .transpose()?;
        let raw = database
            .as_ref()
            .map(|db| db.local_setting(&key))
            .transpose()?
            .flatten();
        let receipts: Vec<DownloadReceipt> = match raw {
            Some(raw) if raw.len() <= MAX_DOWNLOAD_JOURNAL_BYTES => {
                serde_json::from_str(&raw).map_err(|_| ApiError::new(ErrorCode::Integrity))?
            }
            Some(_) => return Err(ApiError::new(ErrorCode::Integrity)),
            None => Vec::new(),
        };
        let mut ids = std::collections::HashSet::new();
        let mut active_sources = std::collections::HashSet::new();
        if receipts.len() > MAX_DOWNLOAD_RECEIPTS
            || receipts.iter().any(|receipt| {
                let info = &receipt.info;
                info.download_id.is_nil()
                    || info.track_id.is_nil()
                    || receipt.source_id.is_nil()
                    || !info.pinned
                    || !ids.insert(info.download_id)
                    || (resumable_download(&info.state)
                        && !active_sources.insert((info.track_id, receipt.source_id)))
                    || info
                        .total_bytes
                        .is_some_and(|total| info.bytes_downloaded > total)
            })
            || receipts
                .iter()
                .filter(|receipt| active_download(&receipt.info.state))
                .count()
                > MAX_ACTIVE_DOWNLOADS + MAX_QUEUED_DOWNLOADS
        {
            return Err(ApiError::new(ErrorCode::Integrity));
        }
        Ok(Self {
            database,
            key,
            receipts,
        })
    }

    fn get(&self, id: Uuid) -> Option<&DownloadReceipt> {
        self.receipts
            .iter()
            .find(|receipt| receipt.info.download_id == id)
    }

    /// Publish a complete bounded snapshot atomically. Do not change the
    /// in-memory receipt until SQLite commits the exact intent.
    fn put(&mut self, receipt: DownloadReceipt) -> Result<(), ApiError> {
        let mut next = self.receipts.clone();
        if let Some(previous) = next
            .iter_mut()
            .find(|entry| entry.info.download_id == receipt.info.download_id)
        {
            *previous = receipt;
        } else {
            next.push(receipt);
        }
        while next.len() > MAX_DOWNLOAD_RECEIPTS {
            let oldest = next
                .iter()
                .position(|entry| !resumable_download(&entry.info.state))
                .ok_or_else(|| ApiError::new(ErrorCode::Backpressure))?;
            next.remove(oldest);
        }
        if let Some(db) = &mut self.database {
            let raw =
                serde_json::to_string(&next).map_err(|_| ApiError::new(ErrorCode::Internal))?;
            db.set_local_setting(&self.key, &raw)?;
        }
        self.receipts = next;
        Ok(())
    }
}

#[derive(Default)]
struct DownloadQueue {
    jobs: HashMap<Uuid, DownloadJob>,
    journal: Option<Result<DownloadJournal, ApiError>>,
    next_order: u64,
}
type Downloads = Arc<Mutex<DownloadQueue>>;

impl DownloadQueue {
    fn next_order(&mut self) -> u64 {
        self.next_order = self.next_order.saturating_add(1);
        self.next_order
    }
    fn journal_mut(&mut self) -> Result<&mut DownloadJournal, ApiError> {
        self.journal
            .as_mut()
            .ok_or_else(|| ApiError::new(ErrorCode::Backpressure))?
            .as_mut()
            .map_err(|error| error.clone())
    }
    fn receipt(&self, id: Uuid) -> Option<&DownloadReceipt> {
        self.journal.as_ref()?.as_ref().ok()?.get(id)
    }
}

enum DownloadSubmission {
    Immediate(DownloadInfo),
    Pending(oneshot::Receiver<Result<VaultResponse, ApiError>>),
}

enum DownloadAdmission {
    Existing(DownloadInfo),
    New(DownloadInfo, CancellationToken),
}

fn admit_download(
    queue: &mut DownloadQueue,
    mut info: DownloadInfo,
    source_id: Uuid,
    online: bool,
    lifetime: &CancellationToken,
    caller: &CancellationToken,
    wake: &Arc<tokio::sync::Notify>,
) -> Result<DownloadAdmission, ApiError> {
    if lifetime.is_cancelled() {
        return Err(ApiError::new(ErrorCode::Closed));
    }
    if caller.is_cancelled() {
        return Err(ApiError::new(ErrorCode::Cancelled));
    }
    let id = info.download_id;
    if let Some(job) = queue.jobs.get(&id) {
        return if job.info.track_id == info.track_id
            && job.source_id == source_id
            && job.requested_pinned == info.pinned
        {
            Ok(DownloadAdmission::Existing(job.info.clone()))
        } else {
            Err(ApiError::new(ErrorCode::Conflict))
        };
    }
    if let Some(receipt) = queue.receipt(id) {
        return if info.pinned
            && receipt.info.track_id == info.track_id
            && receipt.source_id == source_id
        {
            Ok(DownloadAdmission::Existing(receipt.info.clone()))
        } else {
            Err(ApiError::new(ErrorCode::Conflict))
        };
    }
    if queue.jobs.values().any(|job| {
        job.info.track_id == info.track_id
            && job.source_id == source_id
            && resumable_download(&job.info.state)
    }) {
        return Err(ApiError::new(ErrorCode::Conflict));
    }
    let queued = (info.pinned && !online)
        || !download_slot_available(&queue.jobs, info.pinned)
        || queue.jobs.values().any(|job| {
            job.info.state == DownloadState::Queued && (job.requested_pinned || !info.pinned)
        });
    if queue
        .jobs
        .values()
        .filter(|job| active_download(&job.info.state))
        .count()
        >= MAX_ACTIVE_DOWNLOADS + MAX_QUEUED_DOWNLOADS
        || (queued
            && queue
                .jobs
                .values()
                .filter(|job| job.info.state == DownloadState::Queued)
                .count()
                >= MAX_QUEUED_DOWNLOADS)
    {
        return Err(ApiError::new(ErrorCode::Backpressure));
    }
    if queued {
        info.state = DownloadState::Queued;
    }
    if info.pinned {
        let mut durable = info.clone();
        // Both an admitted running job and a waiting job must resume from the
        // verified partial cache after a restart, never from an assumed offset.
        durable.state = DownloadState::Queued;
        queue.journal_mut()?.put(DownloadReceipt {
            source_id,
            info: durable,
        })?;
    }
    prune_downloads(&mut queue.jobs);
    let order = queue.next_order();
    let cancel = lifetime.child_token();
    queue.jobs.insert(
        id,
        DownloadJob {
            cancel: cancel.clone(),
            requested_pinned: info.pinned,
            cancel_requested: false,
            info: info.clone(),
            source_id,
            order,
            updated: Instant::now(),
            task: None,
            wake: wake.clone(),
            control: Arc::new(tokio::sync::Mutex::new(())),
        },
    );
    Ok(DownloadAdmission::New(info, cancel))
}

struct Lifetime(CancellationToken);
impl Drop for Lifetime {
    fn drop(&mut self) {
        self.0.cancel();
    }
}

/// Bounded single writer. Local projection reads do not wait for network jobs.
#[derive(Clone)]
pub struct VaultService {
    context: Context,
    device_id: String,
    events: EventBus,
    requests: mpsc::Sender<Job>,
    playback_requests: mpsc::Sender<PlaybackJob>,
    favorite_wake: Arc<tokio::sync::Notify>,
    reader: ProjectionReader,
    status: watch::Receiver<Status>,
    closed: watch::Receiver<bool>,
    lifetime: Arc<Lifetime>,
    cache: Option<vault_media::CacheManager>,
    downloads: Downloads,
    download_wake: Arc<tokio::sync::Notify>,
    download_ready: watch::Receiver<bool>,
}
impl VaultService {
    pub fn start<T: Telegram + Clone + 'static>(
        engine: SyncEngine<T>,
        context: Context,
        events: EventBus,
    ) -> Self {
        Self::start_inner(
            engine,
            context,
            events,
            None,
            Arc::new(|| None),
            false,
            false,
        )
    }
    pub fn start_with_cache<T: Telegram + Clone + 'static>(
        engine: SyncEngine<T>,
        context: Context,
        events: EventBus,
        cache: vault_media::CacheManager,
    ) -> Self {
        Self::start_inner(
            engine,
            context,
            events,
            Some(cache),
            Arc::new(|| None),
            false,
            false,
        )
    }
    pub fn start_td_with_cache(
        engine: SyncEngine<TdTransport>,
        context: Context,
        events: EventBus,
        cache: vault_media::CacheManager,
    ) -> Self {
        Self::start_td_with_creation_recovery(engine, context, events, cache, false, false)
    }
    pub(crate) fn start_td_with_creation_recovery(
        engine: SyncEngine<TdTransport>,
        context: Context,
        events: EventBus,
        cache: vault_media::CacheManager,
        resume_creation: bool,
        defer_creation: bool,
    ) -> Self {
        let gate = native_connection_gate(engine.transport());
        Self::start_inner(
            engine,
            context,
            events,
            Some(cache),
            gate,
            resume_creation,
            defer_creation,
        )
    }
    fn start_inner<T: Telegram + Clone + 'static>(
        engine: SyncEngine<T>,
        mut context: Context,
        events: EventBus,
        cache: Option<vault_media::CacheManager>,
        connection_gate: ConnectionGate,
        resume_creation: bool,
        defer_creation: bool,
    ) -> Self {
        context.vault_id = Some(engine.binding().vault_id);
        let device_id = engine.device_id().to_owned();
        let reader = engine.reader();
        let updates = engine.subscribe();
        let (requests, jobs) = mpsc::channel(64);
        let (playback_requests, playback_jobs) = mpsc::channel(8);
        let favorite_wake = Arc::new(tokio::sync::Notify::new());
        let service_events = events.clone();
        let (status_tx, status) = watch::channel(Status {
            context: context.clone(),
            mode: connection_gate().unwrap_or(engine.mode()),
            vault: None,
        });
        let (closed_tx, closed) = watch::channel(false);
        let cancel = CancellationToken::new();
        let mut progress = engine.subscribe_progress();
        let token = cancel.clone();
        let progress_events = events.clone();
        let progress_context = context.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = token.cancelled() => break,
                    update = progress.recv() => match update {
                        Ok(update) => progress_events.emit(&progress_context, EventData::Operation(update)),
                        Err(broadcast::error::RecvError::Lagged(_)) => {},
                        Err(broadcast::error::RecvError::Closed) => break,
                    }
                }
            }
        });
        let downloads = Arc::new(Mutex::new(DownloadQueue::default()));
        let (download_ready_tx, download_ready) = watch::channel(cache.is_none());
        let download_wake = Arc::new(tokio::sync::Notify::new());
        tokio::spawn(run(
            engine,
            context.clone(),
            events,
            jobs,
            updates,
            status_tx,
            closed_tx,
            cancel.clone(),
            cache.clone(),
            downloads.clone(),
            playback_jobs,
            favorite_wake.clone(),
            download_wake.clone(),
            download_ready_tx,
            connection_gate,
            resume_creation,
            defer_creation,
        ));
        Self {
            context,
            device_id,
            events: service_events,
            requests,
            playback_requests,
            favorite_wake,
            reader,
            status,
            closed,
            lifetime: Arc::new(Lifetime(cancel)),
            cache,
            downloads,
            download_wake,
            download_ready,
        }
    }
    pub fn context(&self) -> &Context {
        &self.context
    }
    pub fn reader(&self) -> ProjectionReader {
        self.reader.clone()
    }
    pub(crate) fn wake_favorite_outbox(&self) {
        self.favorite_wake.notify_one();
    }
    pub fn status(&self) -> Status {
        let mut status = self.status.borrow().clone();
        if self.is_closed() {
            status.mode = RuntimeMode::DegradedReadonly;
            if let Some(vault) = &mut status.vault {
                vault.mode = status.mode;
            }
        }
        status
    }
    pub fn is_closed(&self) -> bool {
        *self.closed.borrow() || self.lifetime.0.is_cancelled()
    }
    pub fn status_changes(&self) -> watch::Receiver<Status> {
        self.status.clone()
    }
    /// Resolves a registered source through the same reconciled engine as other
    /// media operations. Encoded bytes are fetched later by the decoder worker.
    pub async fn playback_input(
        &self,
        track_id: Uuid,
        source_id: Uuid,
        cancel: &CancellationToken,
    ) -> Result<vault_media::PlaybackInput, ApiError> {
        if self.lifetime.0.is_cancelled() {
            return Err(ApiError::new(ErrorCode::Closed));
        }
        if cancel.is_cancelled() {
            return Err(ApiError::new(ErrorCode::Cancelled));
        }
        let token = cancel.child_token();
        let guard = token.clone().drop_guard();
        let (reply, result) = oneshot::channel();
        self.playback_requests
            .try_send(PlaybackJob {
                track_id,
                source_id,
                cancel: token,
                reply,
            })
            .map_err(|error| {
                ApiError::new(match error {
                    mpsc::error::TrySendError::Full(_) => ErrorCode::Backpressure,
                    mpsc::error::TrySendError::Closed(_) => ErrorCode::Closed,
                })
            })?;
        let value = tokio::select! {
            _ = cancel.cancelled() => Err(ApiError::new(ErrorCode::Cancelled)),
            result = result => result.map_err(|_| ApiError::new(ErrorCode::Closed))?,
        };
        drop(guard);
        value
    }
    pub async fn request(
        &self,
        request: VaultRequest,
        cancel: &CancellationToken,
    ) -> Result<VaultResponse, ApiError> {
        if self.lifetime.0.is_cancelled() {
            return Err(ApiError::new(ErrorCode::Closed));
        }
        if cancel.is_cancelled() {
            return Err(ApiError::new(ErrorCode::Cancelled));
        }
        if let VaultRequest::Mutate(mutation) = &request
            && (matches!(mutation.action, vault_domain::Action::FavoriteSet { .. })
                || durable_local_edit(&mutation.action))
        {
            // Versioned metadata and playlist membership edits, like
            // favorites, must first commit a frozen event to local SQLite.
            // The network actor then reconciles that exact operation ID.
            let favorite = matches!(mutation.action, vault_domain::Action::FavoriteSet { .. });
            let command = tokio::select! {
                biased;
                _ = cancel.cancelled() => return Err(ApiError::new(ErrorCode::Cancelled)),
                _ = self.lifetime.0.cancelled() => return Err(ApiError::new(ErrorCode::Closed)),
                result = async {
                    if favorite {
                        self.reader.enqueue_favorite(
                            mutation.op_id,
                            mutation.entity_id,
                            mutation.action.clone(),
                            self.device_id.clone(),
                        ).await
                    } else {
                        self.reader.enqueue_local_edit(
                            mutation.op_id,
                            mutation.entity_id,
                            mutation.action.clone(),
                            self.device_id.clone(),
                        ).await
                    }
                } => result.map_err(ApiError::from)?,
            };
            self.events
                .emit(&self.context, EventData::Command(Box::new(command.clone())));
            // Favorite and versioned metadata/playlist edits both have a
            // read-only local overlay. Invalidate the visible library after
            // committing the durable intent, not before. Never advance the
            // authoritative remote projection or fabricate a revision.
            if let Ok(cursor) = self.reader.cursor().await {
                self.events.emit(
                    &self.context,
                    EventData::Library {
                        cursor: cursor.to_string(),
                    },
                );
            }
            self.favorite_wake.notify_one();
            return Ok(VaultResponse::Command(Box::new(command)));
        }
        match &request {
            VaultRequest::GetDownloadStatus {
                download_id,
                track_id,
                source_id,
            } => {
                return Ok(VaultResponse::Download(self.download_status(
                    *download_id,
                    *track_id,
                    *source_id,
                )?));
            }
            VaultRequest::CancelDownload { download_id } => {
                let id = *download_id;
                let known_automatic = self
                    .downloads
                    .lock()
                    .map_err(|_| ApiError::new(ErrorCode::Internal))?
                    .jobs
                    .get(&id)
                    .is_some_and(|job| !job.requested_pinned);
                if known_automatic {
                    self.cancel_download(id)?;
                } else {
                    self.wait_download_ready(cancel).await?;
                    let service = self.clone();
                    tokio::task::spawn_blocking(move || service.cancel_download(id))
                        .await
                        .map_err(|_| ApiError::new(ErrorCode::Internal))??;
                }
                let queue = self
                    .downloads
                    .lock()
                    .map_err(|_| ApiError::new(ErrorCode::Internal))?;
                let info = queue
                    .jobs
                    .get(&id)
                    .map(|job| job.info.clone())
                    .or_else(|| queue.receipt(id).map(|receipt| receipt.info.clone()))
                    .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?;
                return Ok(VaultResponse::Download(info));
            }
            VaultRequest::PauseDownload { download_id } => {
                return Ok(VaultResponse::Download(
                    self.pause_download(*download_id, cancel).await?,
                ));
            }
            VaultRequest::ResumeDownload { download_id } => {
                return Ok(VaultResponse::Download(
                    self.resume_download(*download_id, cancel).await?,
                ));
            }
            _ => {}
        }
        if let VaultRequest::DownloadForOffline {
            download_id,
            track_id,
            source_id,
            pinned,
        } = request
        {
            if download_id.is_nil() || track_id.is_nil() || source_id.is_nil() {
                return Err(ApiError::new(ErrorCode::InvalidInput));
            }
            if self.cache.is_none() {
                return Err(ApiError::new(ErrorCode::Storage));
            }
            let info = DownloadInfo {
                download_id,
                track_id,
                state: DownloadState::Downloading,
                bytes_downloaded: 0,
                total_bytes: None,
                pinned,
            };
            let submission = if pinned {
                self.wait_download_ready(cancel).await?;
                let service = self.clone();
                let caller = cancel.clone();
                // Commit AND dispatch in one blocking operation. Dropping the
                // caller after commit cannot strand a reserved running slot.
                tokio::task::spawn_blocking(move || {
                    service.submit_download(info, source_id, &caller)
                })
                .await
                .map_err(|_| ApiError::new(ErrorCode::Internal))??
            } else {
                self.submit_download(info, source_id, cancel)?
            };
            return match submission {
                DownloadSubmission::Immediate(info) => Ok(VaultResponse::Download(info)),
                DownloadSubmission::Pending(result) => tokio::select! {
                    _ = cancel.cancelled() => Err(ApiError::new(ErrorCode::Cancelled)),
                    result = result => result.map_err(|_| ApiError::new(ErrorCode::Closed))?,
                },
            };
        }
        let token = self.lifetime.0.child_token();
        let guard = token.clone().drop_guard();
        let (reply, result) = oneshot::channel();
        self.requests
            .try_send(Job {
                request,
                cancel: token,
                reply,
            })
            .map_err(|error| {
                ApiError::new(match error {
                    mpsc::error::TrySendError::Full(_) => ErrorCode::Backpressure,
                    mpsc::error::TrySendError::Closed(_) => ErrorCode::Closed,
                })
            })?;
        let value = tokio::select! {
            _=cancel.cancelled()=>Err(ApiError::new(ErrorCode::Cancelled)),
            result=result=>result.map_err(|_|ApiError::new(ErrorCode::Closed))?
        };
        drop(guard);
        value
    }

    fn submit_download(
        &self,
        info: DownloadInfo,
        source_id: Uuid,
        caller: &CancellationToken,
    ) -> Result<DownloadSubmission, ApiError> {
        let mut queue = self
            .downloads
            .lock()
            .map_err(|_| ApiError::new(ErrorCode::Internal))?;
        let online = self.status.borrow().mode == RuntimeMode::OnlineReady;
        let (info, job_token) = match admit_download(
            &mut queue,
            info,
            source_id,
            online,
            &self.lifetime.0,
            caller,
            &self.download_wake,
        )? {
            DownloadAdmission::Existing(info) => return Ok(DownloadSubmission::Immediate(info)),
            DownloadAdmission::New(info, token) => (info, token),
        };
        if info.state == DownloadState::Queued {
            self.events
                .emit(&self.context, EventData::Download(info.clone()));
            self.download_wake.notify_one();
            return Ok(DownloadSubmission::Immediate(info));
        }
        let (reply, result) = oneshot::channel();
        let request = VaultRequest::DownloadForOffline {
            download_id: info.download_id,
            track_id: info.track_id,
            source_id,
            pinned: info.pinned,
        };
        match self.requests.try_send(Job {
            request,
            cancel: job_token.clone(),
            reply,
        }) {
            Ok(()) => {
                // The pinned intent was committed to the local journal by
                // admit_download before dispatch. A cancellation requested
                // immediately after admission must not retroactively turn
                // that accepted enqueue into a failed API call. Completion
                // and errors are published separately via download status.
                if info.pinned {
                    Ok(DownloadSubmission::Immediate(info))
                } else {
                    Ok(DownloadSubmission::Pending(result))
                }
            }
            Err(error) => {
                if info.pinned {
                    let job = queue
                        .jobs
                        .get_mut(&info.download_id)
                        .ok_or_else(|| ApiError::new(ErrorCode::Internal))?;
                    // The accepted intent is durable even if the ordinary
                    // request lane fills; retry through the download scheduler.
                    job.info.state = DownloadState::Queued;
                    let queued = job.info.clone();
                    self.events
                        .emit(&self.context, EventData::Download(queued.clone()));
                    self.download_wake.notify_one();
                    if !self.lifetime.0.is_cancelled()
                        && !matches!(error, mpsc::error::TrySendError::Closed(_))
                    {
                        return Ok(DownloadSubmission::Immediate(queued));
                    }
                } else {
                    job_token.cancel();
                    queue.jobs.remove(&info.download_id);
                    self.download_wake.notify_one();
                }
                Err(ApiError::new(match error {
                    mpsc::error::TrySendError::Full(_) => ErrorCode::Backpressure,
                    mpsc::error::TrySendError::Closed(_) => ErrorCode::Closed,
                }))
            }
        }
    }
    async fn wait_download_ready(&self, caller: &CancellationToken) -> Result<(), ApiError> {
        let mut ready = self.download_ready.clone();
        while !*ready.borrow_and_update() {
            tokio::select! {
                biased;
                _ = caller.cancelled() => return Err(ApiError::new(ErrorCode::Cancelled)),
                _ = self.lifetime.0.cancelled() => return Err(ApiError::new(ErrorCode::Closed)),
                result = ready.changed() => result.map_err(|_| ApiError::new(ErrorCode::Closed))?,
            }
        }
        Ok(())
    }

    async fn download_control(
        &self,
        id: Uuid,
        caller: &CancellationToken,
    ) -> Result<tokio::sync::OwnedMutexGuard<()>, ApiError> {
        let control = self
            .downloads
            .lock()
            .map_err(|_| ApiError::new(ErrorCode::Internal))?
            .jobs
            .get(&id)
            .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?
            .control
            .clone();
        tokio::select! {
            biased;
            _ = caller.cancelled() => Err(ApiError::new(ErrorCode::Cancelled)),
            _ = self.lifetime.0.cancelled() => Err(ApiError::new(ErrorCode::Closed)),
            guard = control.lock_owned() => Ok(guard),
        }
    }

    async fn pause_download(
        &self,
        id: Uuid,
        caller: &CancellationToken,
    ) -> Result<DownloadInfo, ApiError> {
        self.wait_download_ready(caller).await?;
        let _control = self.download_control(id, caller).await?;
        let service = self.clone();
        // A durable pause is committed before cancelling the network token.
        // This means restarting after a crash cannot unexpectedly resume it.
        tokio::task::spawn_blocking(move || service.pause_download_locked(id))
            .await
            .map_err(|_| ApiError::new(ErrorCode::Internal))?
    }

    fn pause_download_locked(&self, id: Uuid) -> Result<DownloadInfo, ApiError> {
        let mut queue = self
            .downloads
            .lock()
            .map_err(|_| ApiError::new(ErrorCode::Internal))?;
        if self.lifetime.0.is_cancelled() {
            return Err(ApiError::new(ErrorCode::Closed));
        }
        let job = queue
            .jobs
            .get(&id)
            .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?;
        if !job.requested_pinned {
            return Err(ApiError::new(ErrorCode::Conflict));
        }
        if job.info.state == DownloadState::Paused {
            return Ok(job.info.clone());
        }
        if !active_download(&job.info.state) {
            return Err(ApiError::new(ErrorCode::Conflict));
        }
        let mut info = job.info.clone();
        info.state = DownloadState::Paused;
        let source_id = job.source_id;
        queue.journal_mut()?.put(DownloadReceipt {
            source_id,
            info: info.clone(),
        })?;
        let job = queue
            .jobs
            .get_mut(&id)
            .ok_or_else(|| ApiError::new(ErrorCode::Internal))?;
        job.info = info.clone();
        job.updated = Instant::now();
        job.cancel.cancel();
        // Progress callbacks, completion, pause and cancellation all publish
        // under the same queue mutex; no Downloading event can follow Paused.
        self.events
            .emit(&self.context, EventData::Download(info.clone()));
        self.download_wake.notify_one();
        Ok(info)
    }

    async fn resume_download(
        &self,
        id: Uuid,
        caller: &CancellationToken,
    ) -> Result<DownloadInfo, ApiError> {
        self.wait_download_ready(caller).await?;
        let _control = self.download_control(id, caller).await?;
        {
            let queue = self
                .downloads
                .lock()
                .map_err(|_| ApiError::new(ErrorCode::Internal))?;
            let job = queue
                .jobs
                .get(&id)
                .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?;
            if !job.requested_pinned {
                return Err(ApiError::new(ErrorCode::Conflict));
            }
            if active_download(&job.info.state) {
                return Ok(job.info.clone());
            }
            if !matches!(
                job.info.state,
                DownloadState::Paused | DownloadState::FailedRetryable
            ) {
                return Err(ApiError::new(ErrorCode::Conflict));
            }
        }

        // A pause can arrive while the sync actor is still resolving the
        // source, before it has stored a transfer JoinHandle. This FIFO read
        // is a barrier through the actor; after it, any earlier dispatch has
        // either failed or registered its task. No overlapping writer starts.
        let (reply, result) = oneshot::channel();
        self.requests
            .try_send(Job {
                request: VaultRequest::GetCacheStats,
                cancel: self.lifetime.0.child_token(),
                reply,
            })
            .map_err(|error| {
                ApiError::new(match error {
                    mpsc::error::TrySendError::Full(_) => ErrorCode::Backpressure,
                    mpsc::error::TrySendError::Closed(_) => ErrorCode::Closed,
                })
            })?;
        tokio::select! {
            biased;
            _ = caller.cancelled() => return Err(ApiError::new(ErrorCode::Cancelled)),
            _ = self.lifetime.0.cancelled() => return Err(ApiError::new(ErrorCode::Closed)),
            result = result => result.map_err(|_| ApiError::new(ErrorCode::Closed))??,
        };
        let deadline = tokio::time::Instant::now() + Duration::from_secs(35);
        loop {
            let drained = self
                .downloads
                .lock()
                .map_err(|_| ApiError::new(ErrorCode::Internal))?
                .jobs
                .get(&id)
                .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?
                .task
                .as_ref()
                .is_none_or(tokio::task::JoinHandle::is_finished);
            if drained {
                break;
            }
            // Keep the JoinHandle in the queue while waiting: if a caller
            // abandons this future, another resume must still see the old
            // writer and cannot start a second one over the same partial.
            tokio::select! {
                biased;
                _ = caller.cancelled() => return Err(ApiError::new(ErrorCode::Cancelled)),
                _ = self.lifetime.0.cancelled() => return Err(ApiError::new(ErrorCode::Closed)),
                _ = tokio::time::sleep_until(deadline) => return Err(ApiError::new(ErrorCode::Timeout)),
                _ = tokio::time::sleep(Duration::from_millis(10)) => {},
            }
        }
        // The old task is already finished, so taking/awaiting it cannot
        // detach a still-running writer on future cancellation.
        let old_task = {
            let mut queue = self
                .downloads
                .lock()
                .map_err(|_| ApiError::new(ErrorCode::Internal))?;
            queue.jobs.get_mut(&id).and_then(|job| job.task.take())
        };
        if let Some(task) = old_task {
            task.await.map_err(|_| ApiError::new(ErrorCode::Internal))?;
        }
        if caller.is_cancelled() {
            return Err(ApiError::new(ErrorCode::Cancelled));
        }
        let service = self.clone();
        tokio::task::spawn_blocking(move || service.resume_download_locked(id))
            .await
            .map_err(|_| ApiError::new(ErrorCode::Internal))?
    }

    fn resume_download_locked(&self, id: Uuid) -> Result<DownloadInfo, ApiError> {
        let mut queue = self
            .downloads
            .lock()
            .map_err(|_| ApiError::new(ErrorCode::Internal))?;
        if self.lifetime.0.is_cancelled() {
            return Err(ApiError::new(ErrorCode::Closed));
        }
        let job = queue
            .jobs
            .get(&id)
            .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?;
        if !job.requested_pinned {
            return Err(ApiError::new(ErrorCode::Conflict));
        }
        if active_download(&job.info.state) {
            return Ok(job.info.clone());
        }
        if !matches!(
            job.info.state,
            DownloadState::Paused | DownloadState::FailedRetryable
        ) {
            return Err(ApiError::new(ErrorCode::Conflict));
        }
        if queue.jobs.iter().any(|(other_id, other)| {
            *other_id != id
                && other.info.track_id == job.info.track_id
                && other.source_id == job.source_id
                && resumable_download(&other.info.state)
        }) {
            return Err(ApiError::new(ErrorCode::Conflict));
        }
        if queue
            .jobs
            .values()
            .filter(|job| job.info.state == DownloadState::Queued)
            .count()
            >= MAX_QUEUED_DOWNLOADS
        {
            return Err(ApiError::new(ErrorCode::Backpressure));
        }
        let mut info = job.info.clone();
        info.state = DownloadState::Queued;
        let source_id = job.source_id;
        queue.journal_mut()?.put(DownloadReceipt {
            source_id,
            info: info.clone(),
        })?;
        let order = queue.next_order();
        let job = queue
            .jobs
            .get_mut(&id)
            .ok_or_else(|| ApiError::new(ErrorCode::Internal))?;
        job.cancel = self.lifetime.0.child_token();
        job.cancel_requested = false;
        job.info = info.clone();
        job.updated = Instant::now();
        job.order = order;
        self.events
            .emit(&self.context, EventData::Download(info.clone()));
        self.download_wake.notify_one();
        Ok(info)
    }
    pub async fn shutdown(&self) -> Result<(), ApiError> {
        self.lifetime.0.cancel();
        let mut closed = self.closed.clone();
        tokio::time::timeout(Duration::from_secs(35), async move {
            while !*closed.borrow_and_update() {
                if closed.changed().await.is_err() {
                    break;
                }
            }
        })
        .await
        .map_err(|_| ApiError::new(ErrorCode::Timeout))?;
        let tasks = {
            let mut downloads = self
                .downloads
                .lock()
                .map_err(|_| ApiError::new(ErrorCode::Internal))?;
            downloads
                .jobs
                .values_mut()
                .filter_map(|job| job.task.take())
                .collect::<Vec<_>>()
        };
        tokio::time::timeout(Duration::from_secs(35), async move {
            for task in tasks {
                let _ = task.await;
            }
        })
        .await
        .map_err(|_| ApiError::new(ErrorCode::Timeout))?;
        if let Ok(mut queue) = self.downloads.lock()
            && let Some(Ok(journal)) = &mut queue.journal
        {
            journal.database.take();
        }
        Ok(())
    }
    pub fn cancel_download(&self, id: Uuid) -> Result<(), ApiError> {
        let mut queue = self
            .downloads
            .lock()
            .map_err(|_| ApiError::new(ErrorCode::Internal))?;
        if self.lifetime.0.is_cancelled() {
            return Err(ApiError::new(ErrorCode::Closed));
        }
        let Some(job) = queue.jobs.get(&id) else {
            return if queue
                .receipt(id)
                .is_some_and(|receipt| receipt.info.state == DownloadState::Cancelled)
            {
                Ok(())
            } else {
                Err(ApiError::new(ErrorCode::InvalidInput))
            };
        };
        if job.cancel_requested || job.info.state == DownloadState::Cancelled {
            return Ok(());
        }
        if !resumable_download(&job.info.state) {
            return Err(ApiError::new(ErrorCode::Conflict));
        }
        if job.requested_pinned {
            let mut info = job.info.clone();
            info.state = DownloadState::Cancelled;
            let source_id = job.source_id;
            // Acknowledging cancellation before this commit would resurrect
            // the cancelled job after a crash or a profile switch.
            queue
                .journal_mut()?
                .put(DownloadReceipt { source_id, info })?;
        }
        let job = queue
            .jobs
            .get_mut(&id)
            .ok_or_else(|| ApiError::new(ErrorCode::Internal))?;
        job.cancel_requested = true;
        job.cancel.cancel();
        if matches!(
            job.info.state,
            DownloadState::Queued | DownloadState::Paused
        ) {
            job.info.state = DownloadState::Cancelled;
            job.updated = Instant::now();
            self.events
                .emit(&self.context, EventData::Download(job.info.clone()));
            self.download_wake.notify_one();
        }
        Ok(())
    }
    pub fn download_status(
        &self,
        id: Uuid,
        track_id: Uuid,
        source_id: Uuid,
    ) -> Result<DownloadInfo, ApiError> {
        let known = if let Ok(queue) = self.downloads.lock() {
            if let Some(job) = queue
                .jobs
                .get(&id)
                .filter(|job| job.info.track_id == track_id && job.source_id == source_id)
            {
                Some(job.info.clone())
            } else if let Some(receipt) = queue.receipt(id).filter(|receipt| {
                receipt.info.track_id == track_id && receipt.source_id == source_id
            }) {
                Some(receipt.info.clone())
            } else {
                // The offline panel can attach to a download or persisted
                // pause after a process restart, even if it never knew the
                // job UUID. Retain source exclusivity and present Resume
                // against the original durable operation, not a fresh ID.
                queue
                    .jobs
                    .values()
                    .find(|job| {
                        job.info.track_id == track_id
                            && job.source_id == source_id
                            && resumable_download(&job.info.state)
                    })
                    .map(|job| job.info.clone())
            }
        } else {
            None
        };
        if let Some(info) = known {
            if info.state != DownloadState::FullyCached {
                return Ok(info);
            }
            // A terminal journal receipt is a durable operation result, not
            // proof that its media still exists. An unpin, cache eviction, or
            // externally corrupted file can invalidate it after restart.
            // Re-check outside the queue lock so it cannot block progress.
            return cached_download_status(self.cache.as_ref(), id, track_id, source_id);
        }
        cached_download_status(self.cache.as_ref(), id, track_id, source_id)
    }

    pub fn downloads(&self) -> Result<Vec<DownloadInfo>, ApiError> {
        let queue = self
            .downloads
            .lock()
            .map_err(|_| ApiError::new(ErrorCode::Internal))?;
        let mut entries: Vec<_> = queue.jobs.values().collect();
        entries.sort_by_key(|job| (job.updated, job.order));
        let mut result = Vec::new();
        if let Some(Ok(journal)) = &queue.journal {
            result.extend(
                journal
                    .receipts
                    .iter()
                    .filter(|receipt| !queue.jobs.contains_key(&receipt.info.download_id))
                    .map(|receipt| receipt.info.clone()),
            );
        }
        result.extend(entries.into_iter().map(|job| job.info.clone()));
        Ok(result)
    }
}

pub(crate) fn cached_download_status(
    cache: Option<&vault_media::CacheManager>,
    id: Uuid,
    track_id: Uuid,
    source_id: Uuid,
) -> Result<DownloadInfo, ApiError> {
    let key = media_cache_key(track_id, source_id);
    if let Some(cache) = cache
        && let Some(lease) = cache.acquire_for_playback(&key).map_err(ApiError::from)?
    {
        return Ok(DownloadInfo {
            download_id: id,
            track_id,
            state: DownloadState::FullyCached,
            bytes_downloaded: lease.entry.size_bytes,
            total_bytes: Some(lease.entry.size_bytes),
            pinned: lease.entry.pinned,
        });
    }
    if let Some(cache) = cache
        && let Some((bytes_downloaded, total_bytes)) = cache
            .partial_download_progress(&key)
            .map_err(ApiError::from)?
    {
        return Ok(DownloadInfo {
            download_id: id,
            track_id,
            state: DownloadState::PartiallyCached,
            bytes_downloaded,
            total_bytes: Some(total_bytes),
            pinned: false,
        });
    }
    Ok(DownloadInfo {
        download_id: id,
        track_id,
        state: DownloadState::RemoteOnly,
        bytes_downloaded: 0,
        total_bytes: None,
        pinned: false,
    })
}

fn prune_downloads(jobs: &mut HashMap<Uuid, DownloadJob>) {
    if jobs.len() < 512 {
        return;
    }
    let mut terminal = jobs
        .iter()
        .filter(|(_, job)| !resumable_download(&job.info.state))
        .map(|(id, job)| (*id, job.updated))
        .collect::<Vec<_>>();
    terminal.sort_by_key(|(_, updated)| *updated);
    for (id, _) in terminal.into_iter().take(jobs.len().saturating_sub(384)) {
        jobs.remove(&id);
    }
}

fn download_slot_available(jobs: &HashMap<Uuid, DownloadJob>, pinned: bool) -> bool {
    let running = jobs
        .values()
        .filter(|job| job.info.state == DownloadState::Downloading);
    running.clone().count() < MAX_ACTIVE_DOWNLOADS
        && (pinned || running.filter(|job| !job.requested_pinned).count() < MAX_AUTOMATIC_DOWNLOADS)
}

fn take_queued_download(
    downloads: &Mutex<DownloadQueue>,
    context: &Context,
    events: &EventBus,
) -> Option<(VaultRequest, CancellationToken)> {
    let mut queue = downloads.lock().ok()?;
    let jobs = &mut queue.jobs;
    let id = jobs
        .iter()
        .filter(|(_, job)| {
            job.info.state == DownloadState::Queued
                && download_slot_available(jobs, job.info.pinned)
        })
        .min_by_key(|(_, job)| (!job.requested_pinned, job.order))
        .map(|(id, _)| *id)?;
    let job = jobs.get_mut(&id)?;
    job.info.state = DownloadState::Downloading;
    job.updated = Instant::now();
    events.emit(context, EventData::Download(job.info.clone()));
    Some((
        VaultRequest::DownloadForOffline {
            download_id: id,
            track_id: job.info.track_id,
            source_id: job.source_id,
            pinned: job.info.pinned,
        },
        job.cancel.clone(),
    ))
}

/// Restore only this profile's explicit intents, before any network job can
/// execute. Early automatic prefetch reservations are best-effort and yield to
/// restored manual jobs (including a collision with an old id/source).
async fn recover_downloads<T: Telegram>(
    engine: &SyncEngine<T>,
    downloads: &Downloads,
    context: &Context,
    events: &EventBus,
    cancel: &CancellationToken,
    wake: &Arc<tokio::sync::Notify>,
) {
    let binding = engine.binding();
    let profile = context.profile_id;
    let journal = match engine.database_path().await {
        Ok(path) => {
            tokio::task::spawn_blocking(move || DownloadJournal::open(path, binding, profile))
                .await
                .map_err(|_| ApiError::new(ErrorCode::Internal))
                .and_then(|result| result)
        }
        Err(error) => Err(error.into()),
    };
    let Ok(mut queue) = downloads.lock() else {
        return;
    };
    if let Ok(journal) = &journal {
        for receipt in &journal.receipts {
            let mut info = receipt.info.clone();
            if active_download(&info.state) {
                info.state = DownloadState::Queued;
                info.bytes_downloaded = 0;
                info.total_bytes = None;
            }
            for job in queue.jobs.values_mut().filter(|job| {
                !job.requested_pinned
                    && active_download(&job.info.state)
                    && (job.info.download_id == info.download_id
                        || (active_download(&info.state)
                            && job.info.track_id == info.track_id
                            && job.source_id == receipt.source_id))
            }) {
                job.cancel.cancel();
                job.info.state = DownloadState::Cancelled;
                events.emit(context, EventData::Download(job.info.clone()));
            }
            let order = queue.next_order();
            queue.jobs.insert(
                info.download_id,
                DownloadJob {
                    cancel: cancel.child_token(),
                    requested_pinned: true,
                    cancel_requested: info.state == DownloadState::Cancelled,
                    order,
                    info: info.clone(),
                    source_id: receipt.source_id,
                    updated: Instant::now(),
                    task: None,
                    wake: wake.clone(),
                    control: Arc::new(tokio::sync::Mutex::new(())),
                },
            );
            events.emit(context, EventData::Download(info));
        }
        // A crash can leave 64 waiting + 3 active manual jobs. Keep the
        // accepted manual intents; discard only excess ephemeral reservations.
        let excess = queue
            .jobs
            .values()
            .filter(|job| active_download(&job.info.state))
            .count()
            .saturating_sub(MAX_ACTIVE_DOWNLOADS + MAX_QUEUED_DOWNLOADS);
        let mut automatic = queue
            .jobs
            .values_mut()
            .filter(|job| !job.requested_pinned && active_download(&job.info.state))
            .collect::<Vec<_>>();
        automatic.sort_by_key(|job| {
            (
                job.info.state != DownloadState::Queued,
                std::cmp::Reverse(job.order),
            )
        });
        for job in automatic.into_iter().take(excess) {
            job.cancel.cancel();
            job.info.state = DownloadState::Cancelled;
            events.emit(context, EventData::Download(job.info.clone()));
        }
        prune_downloads(&mut queue.jobs);
        wake.notify_one();
    } else if let Err(error) = &journal {
        // Do not overwrite malformed or unreadable persisted intents with an
        // empty queue. Automatic playback caching remains available.
        events.emit(context, EventData::Warning(error.clone()));
    }
    queue.journal = Some(journal);
}

fn valid_download_dispatch(downloads: &Downloads, request: &VaultRequest) -> bool {
    let VaultRequest::DownloadForOffline {
        download_id,
        track_id,
        source_id,
        pinned,
    } = request
    else {
        return true;
    };
    downloads.lock().is_ok_and(|queue| {
        queue.jobs.get(download_id).is_some_and(|job| {
            job.info.state == DownloadState::Downloading
                && job.info.track_id == *track_id
                && job.source_id == *source_id
                && job.requested_pinned == *pinned
        })
    })
}

// While a download's local cache I/O is pending, the actor can still resolve
// playback sources. Only this actor borrows the mutable engine; never run
// require_online/catch_up concurrently on a second engine.
struct PlaybackLane<'a> {
    jobs: &'a mut mpsc::Receiver<PlaybackJob>,
    context: &'a Context,
    events: &'a EventBus,
    status: &'a watch::Sender<Status>,
    connection_gate: &'a ConnectionGate,
    observed: &'a mut ProjectionObservation,
    lifetime: &'a CancellationToken,
    cache: Option<&'a vault_media::CacheManager>,
    last_activity: &'a mut tokio::time::Instant,
}
impl PlaybackLane<'_> {
    async fn serve<T: Telegram + Clone + 'static>(
        &mut self,
        engine: &mut SyncEngine<T>,
        job: PlaybackJob,
    ) {
        if job.cancel.is_cancelled() || job.reply.is_closed() {
            let _ = job.reply.send(Err(ApiError::new(ErrorCode::Cancelled)));
            return;
        }
        *self.last_activity = tokio::time::Instant::now();
        let result = tokio::select! {
                biased;
                _ = self.lifetime.cancelled() => Err(ApiError::new(ErrorCode::Closed)),
                result = engine.media_file(job.track_id, job.source_id, &job.cancel) => result.map_err(ApiError::from),
            }.and_then(|(file, _, _)| {
                let remote = match self.cache {
                    Some(cache) => vault_media::RemoteStream::new_cached(
                        engine.transport_clone(), file, cache,
                        &media_cache_key(job.track_id, job.source_id),
                    ),
                    None => vault_media::RemoteStream::new(engine.transport_clone(), file),
                };
                remote
                    .map(|remote| vault_media::PlaybackInput::Remote(remote.with_lifetime(self.lifetime.clone())))
                    .map_err(ApiError::from)
            });
        // Reply before projection/event refresh, which may scan commands.
        let _ = job.reply.send(result);
        refresh(
            engine,
            self.context,
            self.events,
            self.status,
            self.observed,
            self.connection_gate,
        )
        .await;
    }

    async fn while_io<T: Telegram + Clone + 'static, F: std::future::Future>(
        &mut self,
        engine: &mut SyncEngine<T>,
        future: F,
    ) -> F::Output {
        tokio::pin!(future);
        let mut listening = !self.lifetime.is_cancelled();
        loop {
            tokio::select! {
                biased;
                result = &mut future => return result,
                _ = self.lifetime.cancelled(), if listening => listening = false,
                job = self.jobs.recv(), if listening => {
                    match job {
                        Some(job) => self.serve(engine, job).await,
                        None => listening = false,
                    }
                }
            }
        }
    }
}

// The actor owns all mutable sync state and exclusively performs remote writes.
#[allow(clippy::too_many_arguments)]
async fn run<T: Telegram + Clone + 'static>(
    mut engine: SyncEngine<T>,
    context: Context,
    events: EventBus,
    mut jobs: mpsc::Receiver<Job>,
    mut updates: tokio::sync::broadcast::Receiver<Update>,
    status: watch::Sender<Status>,
    closed: watch::Sender<bool>,
    cancel: CancellationToken,
    cache: Option<vault_media::CacheManager>,
    downloads: Downloads,
    mut playback_jobs: mpsc::Receiver<PlaybackJob>,
    favorite_wake: Arc<tokio::sync::Notify>,
    download_wake: Arc<tokio::sync::Notify>,
    download_ready: watch::Sender<bool>,
    connection_gate: ConnectionGate,
    resume_creation: bool,
    defer_creation: bool,
) {
    let mut last_cursor = ProjectionObservation::default();
    let mut retry: Option<tokio::time::Instant> = None;
    let mut backoff = Duration::from_secs(2);
    let mut listening = true;
    if let Err(error) = engine.reconcile_interrupted_commands().await {
        events.emit(&context, EventData::Warning(error.into()));
        closed.send_replace(true);
        return;
    }
    let mut initial_sync_pending = true;
    if !defer_creation {
        background_sync(
            &mut engine,
            &cancel,
            &context,
            &events,
            &status,
            &connection_gate,
            &mut initial_sync_pending,
            resume_creation,
            &favorite_wake,
        )
        .await;
    }
    refresh(
        &mut engine,
        &context,
        &events,
        &status,
        &mut last_cursor,
        &connection_gate,
    )
    .await;
    // A freshly created channel has no older offline transfers to restore.
    // Its explicit Initialize request must reach the actor immediately; on
    // normal startups restore the durable download queue after the initial
    // reconciliation has finished and the runtime is already published.
    if cache.is_some() && !defer_creation {
        recover_downloads(
            &engine,
            &downloads,
            &context,
            &events,
            &cancel,
            &download_wake,
        )
        .await;
    }
    download_ready.send_replace(true);
    let import_storage = Arc::new(tokio::sync::OnceCell::new());
    // Recover completed import journals after the mandatory vault proof. A
    // competing import request joins this same cell, so cleanup never runs
    // twice, and an idle startup does not hold up playback or navigation.
    // Brand-new channels cannot have a prior import journal.
    let import_recovery = (!defer_creation).then(|| {
        let reader_engine = SyncEngine::with_projection(
            engine.transport().clone(),
            engine.reader(),
            engine.device_id().to_owned(),
        );
        let cell = import_storage.clone();
        let recovery_events = events.clone();
        let recovery_context = context.clone();
        let recovery_cancel = cancel.clone();
        tokio::spawn(async move {
            tokio::select! {
                _ = recovery_cancel.cancelled() => {},
                storage = cell.get_or_init(|| crate::imports::open_storage(&reader_engine)) => {
                    if let Err(error) = storage {
                        recovery_events.emit(&recovery_context, EventData::Warning(error.clone()));
                    }
                }
            }
        })
    });
    schedule_retry(
        status.borrow().mode,
        connection_gate().is_some(),
        &mut retry,
        &mut backoff,
    );
    let mut maintenance = match crate::maintenance::load(&engine).await {
        Ok(config) => config,
        Err(error) => {
            events.emit(&context, EventData::Warning(error));
            MaintenanceConfig {
                enabled: false,
                ..Default::default()
            }
        }
    };
    let mut last_activity = tokio::time::Instant::now();
    // Initial reconciliation can uncover work while no UI requests are active.
    // Once assessed, a clean vault has no periodic maintenance wakeups.
    let mut next_maintenance = if !initial_sync_pending && engine.mode() == RuntimeMode::OnlineReady
    {
        maintenance_after_activity(&maintenance, last_activity)
    } else {
        None
    };
    loop {
        let deadline =
            retry.unwrap_or_else(|| tokio::time::Instant::now() + Duration::from_secs(86400));
        tokio::select! {
            biased;
            _=cancel.cancelled()=>break,
            job=playback_jobs.recv()=> {
                let Some(job) = job else { break; };
                last_activity = tokio::time::Instant::now();
                PlaybackLane { jobs: &mut playback_jobs, context: &context, events: &events,
                    status: &status, connection_gate: &connection_gate, observed: &mut last_cursor, lifetime: &cancel, cache: cache.as_ref(), last_activity: &mut last_activity }
                    .serve(&mut engine, job).await;
            },
            _=favorite_wake.notified()=>{
                if !initial_sync_pending && connection_gate().is_none() && engine.mode() == RuntimeMode::OnlineReady {
                    let result = engine.flush_local_favorites(&cancel).await;
                    report_background_error(result, engine.mode(), &context, &events);
                }
                refresh(&mut engine,&context,&events,&status,&mut last_cursor,&connection_gate).await;
                next_maintenance = maintenance_after_activity(&maintenance, last_activity);
                schedule_retry(status.borrow().mode,connection_gate().is_some(),&mut retry,&mut backoff);
            },
            job=jobs.recv()=> {
                let Some(job)=job else {break};
                let maintenance_relevant = maintenance_relevant_request(&job.request);
                if maintenance_relevant {
                    last_activity = tokio::time::Instant::now();
                }
                if matches!(&job.request, VaultRequest::Sync | VaultRequest::Initialize) {
                    let mut syncing = status.borrow().clone();
                    syncing.mode = RuntimeMode::Syncing;
                    if let Some(vault) = &mut syncing.vault { vault.mode = RuntimeMode::Syncing; }
                    status.send_replace(syncing.clone());
                    events.emit(&context, EventData::Runtime(syncing));
                }
                let new_maintenance = match &job.request {
                    VaultRequest::SetMaintenanceConfig { config } => Some(config.clone()),
                    _ => None,
                };
                let background_download = matches!(&job.request, VaultRequest::DownloadForOffline { pinned: false, .. });
                let download_id = match &job.request {
                    VaultRequest::DownloadForOffline { download_id, .. } => Some(*download_id),
                    _ => None,
                };
                let valid = valid_download_dispatch(&downloads, &job.request);
                let result=if !valid {Err(ApiError::new(ErrorCode::Conflict))}
                    else if job.cancel.is_cancelled(){Err(ApiError::new(ErrorCode::Cancelled))}
                    else {
                        let mut lane = PlaybackLane { jobs: &mut playback_jobs, context: &context, events: &events,
                            status: &status, connection_gate: &connection_gate, observed: &mut last_cursor, lifetime: &cancel, cache: cache.as_ref(), last_activity: &mut last_activity };
                        handle(&mut engine,job.request,&job.cancel,&context,&events,cache.as_ref(),&downloads,&import_storage,Some(&mut lane)).await
                    };
                if valid && let (Some(id), Err(error)) = (download_id, &result) {
                    let mut lane = PlaybackLane { jobs: &mut playback_jobs, context: &context, events: &events,
                        status: &status, connection_gate: &connection_gate, observed: &mut last_cursor, lifetime: &cancel, cache: cache.as_ref(), last_activity: &mut last_activity };
                    lane.while_io(&mut engine, finish_download_error(id, error, &downloads, &context, &events)).await;
                }
                if !background_download && let Err(error)=&result {events.emit(&context,EventData::Warning(error.clone()));}
                if result.is_ok() && engine.mode() == RuntimeMode::OnlineReady {
                    initial_sync_pending = false;
                    if matches!(&result, Ok(VaultResponse::Synced | VaultResponse::Initialized)) {
                        favorite_wake.notify_one();
                    }
                }
                if result.is_ok() && let Some(config) = new_maintenance {
                    maintenance = config;
                }
                refresh(&mut engine,&context,&events,&status,&mut last_cursor,&connection_gate).await;
                if maintenance_relevant {
                    next_maintenance = maintenance_after_activity(&maintenance, last_activity);
                }
                schedule_retry(status.borrow().mode,connection_gate().is_some(),&mut retry,&mut backoff);
                let _=job.reply.send(result);
            },
            _=download_wake.notified(),if !initial_sync_pending && connection_gate().is_none() && engine.mode() == RuntimeMode::OnlineReady => {
                if let Some((request, token)) = take_queued_download(&downloads, &context, &events) {
                    let VaultRequest::DownloadForOffline { download_id, pinned, .. } = &request else { unreachable!() };
                    let (id, pinned) = (*download_id, *pinned);
                    let result = if token.is_cancelled() { Err(ApiError::new(ErrorCode::Cancelled)) }
                        else {
                            let mut lane = PlaybackLane { jobs: &mut playback_jobs, context: &context, events: &events,
                                status: &status, connection_gate: &connection_gate, observed: &mut last_cursor, lifetime: &cancel, cache: cache.as_ref(), last_activity: &mut last_activity };
                            handle(&mut engine, request, &token, &context, &events, cache.as_ref(), &downloads, &import_storage, Some(&mut lane)).await
                        };
                    if let Err(error) = result {
                        let mut lane = PlaybackLane { jobs: &mut playback_jobs, context: &context, events: &events,
                            status: &status, connection_gate: &connection_gate, observed: &mut last_cursor, lifetime: &cancel, cache: cache.as_ref(), last_activity: &mut last_activity };
                        lane.while_io(&mut engine, finish_download_error(id, &error, &downloads, &context, &events)).await;
                        if pinned { events.emit(&context, EventData::Warning(error)); }
                    }
                    // A second eligible job may fit; yield to playback on the next select.
                    download_wake.notify_one();
                    refresh(&mut engine,&context,&events,&status,&mut last_cursor,&connection_gate).await;
                    next_maintenance = maintenance_after_activity(&maintenance, last_activity);
                    schedule_retry(status.borrow().mode,connection_gate().is_some(),&mut retry,&mut backoff);
                }
            },
            update=updates.recv(),if listening=> {
                let relevant=match update {
                    Ok(update)=>relevant(&update,engine.binding().chat_id),
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_))=>true,
                    Err(tokio::sync::broadcast::error::RecvError::Closed)=>{listening=false;false}
                };
                if relevant {
                    // Briefly coalesce a Telegram update burst. Cancellation remains responsive.
                    tokio::select!{_=cancel.cancelled()=>break,_=tokio::time::sleep(Duration::from_millis(40))=>{}}
                    while updates.try_recv().is_ok() {}
                    refresh(&mut engine,&context,&events,&status,&mut last_cursor,&connection_gate).await;
                    background_sync(&mut engine,&cancel,&context,&events,&status,&connection_gate,&mut initial_sync_pending,resume_creation,&favorite_wake).await;
                    refresh(&mut engine,&context,&events,&status,&mut last_cursor,&connection_gate).await;
                    next_maintenance = maintenance_after_activity(&maintenance, last_activity);
                    schedule_retry(status.borrow().mode,connection_gate().is_some(),&mut retry,&mut backoff);
                }
            },
            _=tokio::time::sleep_until(deadline),if retry.is_some()=>{
                retry = None;
                background_sync(&mut engine,&cancel,&context,&events,&status,&connection_gate,&mut initial_sync_pending,resume_creation,&favorite_wake).await;
                refresh(&mut engine,&context,&events,&status,&mut last_cursor,&connection_gate).await;
                next_maintenance = maintenance_after_activity(&maintenance, last_activity);
                schedule_retry(status.borrow().mode,connection_gate().is_some(),&mut retry,&mut backoff);
            },
            _=tokio::time::sleep_until(next_maintenance.unwrap_or_else(||tokio::time::Instant::now()+Duration::from_secs(86400))),if next_maintenance.is_some()=>{
                next_maintenance = None;
                if initial_sync_pending || connection_gate().is_some() || engine.mode() != RuntimeMode::OnlineReady {
                    continue;
                }
                let idle_at = last_activity + Duration::from_secs(maintenance.idle_seconds);
                if idle_at > tokio::time::Instant::now() {
                    next_maintenance = Some(idle_at);
                    continue;
                }
                let assessment = crate::maintenance::assess(&mut engine, &maintenance).await;
                match assessment {
                    Ok(assessment) if assessment.due => {
                        let result = handle(&mut engine, VaultRequest::Snapshot, &cancel, &context, &events, cache.as_ref(), &downloads, &import_storage, None).await;
                        if let Err(error) = &result { events.emit(&context, EventData::Warning(error.clone())); }
                        // A snapshot can race another device's event. Re-read
                        // its verified barrier before arming the next age timer.
                        next_maintenance = if result.is_ok() {
                            match crate::maintenance::assess(&mut engine, &maintenance).await {
                                Ok(next) if next.due => Some(tokio::time::Instant::now()+Duration::from_secs(maintenance.check_interval_seconds)),
                                Ok(next) => next.next_check.map(|delay|tokio::time::Instant::now()+delay),
                                Err(error) => {events.emit(&context,EventData::Warning(error));Some(tokio::time::Instant::now()+Duration::from_secs(maintenance.check_interval_seconds))},
                            }
                        } else {
                            Some(tokio::time::Instant::now()+Duration::from_secs(maintenance.check_interval_seconds))
                        };
                    }
                    Ok(assessment) => {
                        next_maintenance = assessment.next_check.map(|delay|tokio::time::Instant::now()+delay);
                    }
                    Err(error) => {
                        events.emit(&context, EventData::Warning(error));
                        // Only a failed assessment needs a timed re-check.
                        next_maintenance = Some(tokio::time::Instant::now()+Duration::from_secs(maintenance.check_interval_seconds));
                    }
                }
                refresh(&mut engine,&context,&events,&status,&mut last_cursor,&connection_gate).await;
                schedule_retry(status.borrow().mode,connection_gate().is_some(),&mut retry,&mut backoff);
                if engine.mode() != RuntimeMode::OnlineReady || connection_gate().is_some() {
                    next_maintenance = None;
                }
            }
        }
    }
    if let Some(recovery) = import_recovery {
        recovery.abort();
    }
    if let Ok(mut downloads) = downloads.lock() {
        for job in downloads
            .jobs
            .values_mut()
            .filter(|job| !job.requested_pinned && job.info.state == DownloadState::Queued)
        {
            job.info.state = DownloadState::Cancelled;
            job.updated = Instant::now();
            events.emit(&context, EventData::Download(job.info.clone()));
        }
    }
    jobs.close();
    while let Some(job) = jobs.recv().await {
        let _ = job.reply.send(Err(ApiError::new(ErrorCode::Closed)));
    }
    let final_status = Status {
        context: context.clone(),
        mode: RuntimeMode::AuthRequired,
        vault: None,
    };
    status.send_replace(final_status.clone());
    events.emit(&context, EventData::Runtime(final_status));
    closed.send_replace(true);
}
fn maintenance_after_activity(
    config: &MaintenanceConfig,
    last_activity: tokio::time::Instant,
) -> Option<tokio::time::Instant> {
    config
        .enabled
        .then_some(last_activity + Duration::from_secs(config.idle_seconds))
}

/// Read-only status/inspection calls can be frequent (for example download
/// progress polling). They do not change snapshot eligibility or idle time.
fn maintenance_relevant_request(request: &VaultRequest) -> bool {
    !matches!(
        request,
        VaultRequest::GetMaintenanceConfig
            | VaultRequest::ListImportPreviews
            | VaultRequest::ListImportPreviewsPage { .. }
            | VaultRequest::PreviewImport { .. }
            | VaultRequest::PreviewIncomingAudio { .. }
            | VaultRequest::Diagnose
            | VaultRequest::CheckSources { .. }
            | VaultRequest::InspectOrphanMedia
            | VaultRequest::InspectGc { .. }
            | VaultRequest::GetDownloadStatus { .. }
            | VaultRequest::GetCacheStats
            | VaultRequest::GetShareStatus { .. }
    )
}

fn schedule_retry(
    mode: RuntimeMode,
    native_connection_blocked: bool,
    retry: &mut Option<tokio::time::Instant>,
    backoff: &mut Duration,
) {
    // A TDLib connection gate emits its own readiness updates. Repeatedly
    // attempting sync while the gate is blocked cannot make progress. Generic
    // transports retain timed recovery for missed Connected updates.
    if !native_connection_blocked
        && matches!(mode, RuntimeMode::Reconnecting | RuntimeMode::Syncing)
    {
        if retry.is_none() {
            // A capped, bounded positive jitter keeps reconnecting sessions
            // from hitting Telegram on the same fixed exponential cadence.
            // This schedules only read/reconcile work; explicit mutations and
            // FloodWait remain subject to the existing native policies.
            let jitter_limit = backoff.as_millis() / 5;
            let seed = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map_or(0, |elapsed| u128::from(elapsed.subsec_nanos()));
            let jitter_ms = (seed % (jitter_limit + 1)) as u64;
            *retry =
                Some(tokio::time::Instant::now() + *backoff + Duration::from_millis(jitter_ms));
            *backoff = (*backoff * 2).min(Duration::from_secs(60));
        }
    } else {
        *retry = None;
        *backoff = Duration::from_secs(2);
    }
}

#[cfg(test)]
mod reconnect_retry_policy_tests {
    use super::*;

    #[test]
    fn retry_has_bounded_jitter_is_single_flight_and_resets_on_ready() {
        let mut retry = None;
        let mut backoff = Duration::from_secs(2);
        let before = tokio::time::Instant::now();
        schedule_retry(RuntimeMode::Reconnecting, false, &mut retry, &mut backoff);
        let Some(first) = retry else {
            panic!("a reconnecting session must schedule a retry");
        };
        assert!(first >= before + Duration::from_secs(2));
        assert!(first <= tokio::time::Instant::now() + Duration::from_millis(2400));
        assert_eq!(backoff, Duration::from_secs(4));

        schedule_retry(RuntimeMode::Reconnecting, false, &mut retry, &mut backoff);
        assert_eq!(retry, Some(first), "a pending retry is never multiplied");
        assert_eq!(backoff, Duration::from_secs(4));

        schedule_retry(RuntimeMode::OnlineReady, false, &mut retry, &mut backoff);
        assert_eq!(retry, None);
        assert_eq!(backoff, Duration::from_secs(2));
    }

    #[test]
    fn native_connection_gate_prevents_network_retry_until_readiness_update() {
        let mut retry = None;
        let mut backoff = Duration::from_secs(2);
        schedule_retry(RuntimeMode::Reconnecting, true, &mut retry, &mut backoff);
        assert!(retry.is_none());
        assert_eq!(backoff, Duration::from_secs(2));

        schedule_retry(RuntimeMode::Reconnecting, false, &mut retry, &mut backoff);
        assert!(retry.is_some());
        assert_eq!(backoff, Duration::from_secs(4));

        schedule_retry(RuntimeMode::Reconnecting, true, &mut retry, &mut backoff);
        assert!(retry.is_none(), "blocked gate cancels an earlier retry");
        assert_eq!(backoff, Duration::from_secs(2));
    }

    #[test]
    fn inactive_maintenance_has_no_timer_and_activity_respects_idle_gate() {
        let start = tokio::time::Instant::now();
        let enabled = MaintenanceConfig::default();
        assert_eq!(
            maintenance_after_activity(&enabled, start),
            Some(start + Duration::from_secs(15))
        );
        assert_eq!(
            maintenance_after_activity(
                &MaintenanceConfig {
                    enabled: false,
                    ..enabled
                },
                start
            ),
            None,
        );
    }

    #[test]
    fn read_only_polling_does_not_reset_maintenance_idle_timer() {
        assert!(!maintenance_relevant_request(&VaultRequest::GetCacheStats));
        assert!(!maintenance_relevant_request(
            &VaultRequest::GetMaintenanceConfig
        ));
        assert!(!maintenance_relevant_request(&VaultRequest::Diagnose));
        assert!(maintenance_relevant_request(&VaultRequest::Sync));
        assert!(maintenance_relevant_request(
            &VaultRequest::SetMaintenanceConfig {
                config: MaintenanceConfig::default(),
            }
        ));
    }
}
fn relevant(update: &Update, chat: vault_domain::ChatId) -> bool {
    match update {
        Update::New(m) => m.chat_id == chat,
        Update::Changed { chat_id, .. } | Update::Deleted { chat_id, .. } => *chat_id == chat,
        _ => true,
    }
}
pub(crate) fn media_cache_key(track_id: Uuid, source_id: Uuid) -> String {
    format!("{track_id}:{source_id}")
}
fn restore_uuid(vault_id: Uuid, fingerprint: &str, track_id: Uuid, purpose: &[u8]) -> Uuid {
    let mut name = Vec::with_capacity(fingerprint.len() + 36 + purpose.len());
    name.extend_from_slice(fingerprint.as_bytes());
    name.push(b':');
    name.extend_from_slice(track_id.as_bytes());
    name.push(b':');
    name.extend_from_slice(purpose);
    Uuid::new_v5(&vault_id, &name)
}
async fn collect_restore_media<T: Telegram>(
    telegram: &T,
    chat_id: vault_domain::ChatId,
    vault_id: Uuid,
    cancel: &CancellationToken,
) -> Result<std::collections::BTreeMap<Uuid, vault_telegram::RemoteMessage>, ApiError> {
    let mut before = None;
    let mut found = std::collections::BTreeMap::new();
    for _ in 0..10_000 {
        let page = telegram.history(chat_id, before, 100, cancel).await?;
        if page.is_empty() {
            return Ok(found);
        }
        let mut oldest = None;
        for message in page {
            if message.chat_id != chat_id || before.is_some_and(|id| message.id >= id) {
                return Err(ApiError::new(ErrorCode::Integrity));
            }
            oldest =
                Some(oldest.map_or(message.id, |id: vault_domain::MessageId| id.min(message.id)));
            if let Some(vault_protocol::Record::Media(marker)) = message.record()?
                && marker.vault_id == vault_id
            {
                if let Some(existing) = found.get(&marker.import_id)
                    && existing.record()?.is_some_and(|record| {
                        matches!(record, vault_protocol::Record::Media(old) if old.sha256 != marker.sha256)
                    })
                {
                    return Err(ApiError::new(ErrorCode::Integrity));
                }
                let replace = found
                    .get(&marker.import_id)
                    .is_none_or(|existing| existing.id < message.id);
                if replace {
                    found.insert(marker.import_id, message);
                }
            }
        }
        let Some(oldest) = oldest else {
            return Err(ApiError::new(ErrorCode::Integrity));
        };
        before = Some(oldest);
    }
    Err(ApiError::new(ErrorCode::Integrity))
}
fn update_download(
    downloads: &Downloads,
    info: DownloadInfo,
    context: &Context,
    events: &EventBus,
) {
    if let Ok(mut queue) = downloads.lock()
        && let Some(job) = queue.jobs.get_mut(&info.download_id)
        && job.info.state == DownloadState::Downloading
        && !job.cancel_requested
    {
        job.info = info.clone();
        job.updated = Instant::now();
        // Serialize progress publication with cancel_download's state
        // transition. A late range callback cannot put Downloading after an
        // acknowledged cancellation in the event stream.
        events.emit(context, EventData::Download(info));
    }
}

async fn complete_download(
    downloads: &Downloads,
    id: Uuid,
    outcome: Result<DownloadInfo, ApiError>,
    context: &Context,
    events: &EventBus,
) {
    let downloads = downloads.clone();
    let completed = tokio::task::spawn_blocking(move || {
        let mut queue = downloads
            .lock()
            .map_err(|_| ApiError::new(ErrorCode::Internal))?;
        let Some(job) = queue.jobs.get(&id) else {
            return Ok(None);
        };
        if job.info.state != DownloadState::Downloading {
            return Ok(None);
        }
        let mut info = job.info.clone();
        let interrupted = outcome.is_err()
            && job.requested_pinned
            && job.cancel.is_cancelled()
            && !job.cancel_requested;
        match outcome {
            Ok(completed) => info = completed,
            Err(error) => {
                info.state = if interrupted {
                    DownloadState::Queued
                } else if job.cancel_requested {
                    DownloadState::Cancelled
                } else {
                    match error.code {
                        ErrorCode::MediaSourceMissing => DownloadState::Unavailable,
                        ErrorCode::Cancelled => DownloadState::Cancelled,
                        ErrorCode::Network | ErrorCode::Timeout | ErrorCode::RateLimited => {
                            DownloadState::FailedRetryable
                        }
                        _ => DownloadState::FailedPermanent,
                    }
                };
            }
        }
        let persistence_error = if job.requested_pinned && !interrupted {
            let source_id = job.source_id;
            queue
                .journal_mut()
                .and_then(|journal| {
                    journal.put(DownloadReceipt {
                        source_id,
                        info: info.clone(),
                    })
                })
                .err()
        } else {
            None
        };
        let job = queue
            .jobs
            .get_mut(&id)
            .ok_or_else(|| ApiError::new(ErrorCode::Internal))?;
        job.info = info.clone();
        job.updated = Instant::now();
        job.wake.notify_one();
        Ok::<_, ApiError>(Some((info, persistence_error)))
    })
    .await;
    match completed {
        Ok(Ok(Some((info, persistence_error)))) => {
            events.emit(context, EventData::Download(info));
            if let Some(error) = persistence_error {
                events.emit(context, EventData::Warning(error));
            }
        }
        Ok(Ok(None)) => {}
        Ok(Err(error)) => {
            events.emit(context, EventData::Warning(error));
        }
        Err(_) => {
            events.emit(
                context,
                EventData::Warning(ApiError::new(ErrorCode::Internal)),
            );
        }
    }
}

async fn finish_download_error(
    id: Uuid,
    error: &ApiError,
    downloads: &Downloads,
    context: &Context,
    events: &EventBus,
) {
    complete_download(downloads, id, Err(error.clone()), context, events).await;
}
// A background reconciliation may lose connectivity between the readiness
// check and a remote call. Keep the transient state in Runtime and report
// genuine failures using their original safe error codes. Explicit requests
// still return and publish their errors independently of this path.
fn report_background_error(
    result: Result<(), SyncError>,
    mode: RuntimeMode,
    context: &Context,
    events: &EventBus,
) {
    let Err(error) = result else { return };
    let error = ApiError::from(error);
    let expected_transition = match mode {
        RuntimeMode::AuthRequired => matches!(
            error.code,
            ErrorCode::AuthRequired | ErrorCode::Closed | ErrorCode::Readonly
        ),
        RuntimeMode::Reconnecting | RuntimeMode::Syncing => matches!(
            error.code,
            ErrorCode::Network
                | ErrorCode::Timeout
                | ErrorCode::RateLimited
                | ErrorCode::Backpressure
                | ErrorCode::Readonly
        ),
        _ => false,
    };
    if expected_transition || error.code == ErrorCode::Cancelled {
        tracing::debug!(code = ?error.code, ?mode, "background vault synchronization deferred");
    } else {
        events.emit(context, EventData::Warning(error));
    }
}

#[allow(clippy::too_many_arguments)]
async fn background_sync<T: Telegram>(
    engine: &mut SyncEngine<T>,
    cancel: &CancellationToken,
    context: &Context,
    events: &EventBus,
    status: &watch::Sender<Status>,
    connection_gate: &ConnectionGate,
    initial_sync_pending: &mut bool,
    resume_creation: bool,
    favorite_wake: &tokio::sync::Notify,
) {
    if cancel.is_cancelled() || connection_gate().is_some() {
        return;
    }
    let mut syncing = status.borrow().clone();
    syncing.mode = RuntimeMode::Syncing;
    if let Some(vault) = &mut syncing.vault {
        vault.mode = RuntimeMode::Syncing;
    }
    status.send_replace(syncing.clone());
    events.emit(context, EventData::Runtime(syncing));
    events.emit(context, EventData::Sync { running: true });
    let result = if *initial_sync_pending && resume_creation {
        engine.initialize(cancel).await
    } else if *initial_sync_pending {
        engine.sync(cancel).await
    } else {
        engine.catch_up(cancel).await
    };
    let synchronized = result.is_ok();
    report_background_error(result, engine.mode(), context, events);
    if synchronized {
        *initial_sync_pending = false;
        favorite_wake.notify_one();
    }
    events.emit(context, EventData::Sync { running: false });
}
async fn refresh<T: Telegram>(
    engine: &mut SyncEngine<T>,
    context: &Context,
    events: &EventBus,
    status: &watch::Sender<Status>,
    observed: &mut ProjectionObservation,
    connection_gate: &ConnectionGate,
) {
    match engine.status().await {
        Ok(mut vault) => {
            if let Some(mode) = connection_gate() {
                // A stale online projection is not evidence that the transport
                // is ready. Keep its local contents but publish current connectivity.
                vault.mode = mode;
            }
            let cursor_changed = observed.cursor != vault.cursor;
            if cursor_changed {
                observed.cursor = vault.cursor.clone();
                events.emit(
                    context,
                    EventData::Library {
                        cursor: observed.cursor.clone(),
                    },
                );
                match engine.reader().playlist_revisions().await {
                    Ok(revisions) => {
                        for id in revisions
                            .keys()
                            .chain(observed.playlists.keys())
                            .copied()
                            .collect::<std::collections::BTreeSet<_>>()
                        {
                            if revisions.get(&id) != observed.playlists.get(&id) {
                                events.emit(context, EventData::Playlist { playlist_id: id });
                            }
                        }
                        observed.playlists = revisions;
                    }
                    Err(error) => events.emit(context, EventData::Warning(error.into())),
                }
            }
            match engine.reader().command_revisions().await {
                Ok(commands) => {
                    let mut favorites_changed = false;
                    for command in commands {
                        let id = command.intent.op_id;
                        if observed.commands.get(&id) != Some(&command) {
                            favorites_changed |= matches!(
                                command.intent.action,
                                vault_domain::Action::FavoriteSet { .. }
                            );
                            observed.commands.insert(id, command.clone());
                            events.emit(context, EventData::Command(Box::new(command)));
                        }
                    }
                    if favorites_changed && !cursor_changed {
                        events.emit(
                            context,
                            EventData::Library {
                                cursor: vault.cursor.clone(),
                            },
                        );
                    }
                }
                Err(error) => events.emit(context, EventData::Warning(error.into())),
            }
            let next = Status {
                context: context.clone(),
                mode: vault.mode,
                vault: Some(vault),
            };
            let changed = status.borrow().mode != next.mode;
            status.send_replace(next.clone());
            if changed {
                events.emit(context, EventData::Runtime(next));
            }
        }
        Err(error) => {
            events.emit(context, EventData::Warning(error.into()));
        }
    }
}
#[derive(Default)]
struct ProjectionObservation {
    cursor: String,
    playlists: std::collections::BTreeMap<Uuid, String>,
    commands: std::collections::BTreeMap<Uuid, vault_db::Command>,
}
#[allow(clippy::too_many_arguments)]
async fn handle<T: Telegram + Clone + 'static>(
    engine: &mut SyncEngine<T>,
    request: VaultRequest,
    cancel: &CancellationToken,
    context: &Context,
    events: &EventBus,
    cache: Option<&vault_media::CacheManager>,
    downloads: &Downloads,
    import_storage: &tokio::sync::OnceCell<Result<crate::imports::Storage, ApiError>>,
    playback_lane: Option<&mut PlaybackLane<'_>>,
) -> Result<VaultResponse, ApiError> {
    let unavailable = Err(ApiError::new(ErrorCode::Storage));
    let import_storage = if matches!(
        &request,
        VaultRequest::ResumeImport { .. }
            | VaultRequest::ListImportPreviews
            | VaultRequest::ListImportPreviewsPage { .. }
            | VaultRequest::PreviewImport { .. }
            | VaultRequest::DiscardImportPreview { .. }
            | VaultRequest::ImportPrepared { .. }
            | VaultRequest::ImportPreparedReplace { .. }
            | VaultRequest::RewriteTrack { .. }
            | VaultRequest::Import { .. }
            | VaultRequest::ImportIncomingAudio { .. }
    ) {
        import_storage
            .get_or_init(|| crate::imports::open_storage(engine))
            .await
    } else {
        &unavailable
    };
    Ok(match request {
        VaultRequest::GetMaintenanceConfig => {
            VaultResponse::MaintenanceConfig(crate::maintenance::load(engine).await?)
        }
        VaultRequest::SetMaintenanceConfig { config } => {
            crate::maintenance::save(engine, &config).await?;
            VaultResponse::MaintenanceConfig(config)
        }
        VaultRequest::PreviewIncomingAudio {
            chat_id,
            message_id,
        } => {
            engine.require_online(cancel).await?;
            VaultResponse::AudioInfo(
                engine
                    .transport()
                    .audio_info(chat_id, message_id, cancel)
                    .await?,
            )
        }
        VaultRequest::RelinkSource {
            track_id,
            source_id,
            message_id,
            op_id,
        } => crate::sources::relink(engine, track_id, source_id, message_id, op_id, cancel).await?,
        VaultRequest::Diagnose => VaultResponse::Diagnostics(engine.diagnostics().await?),
        VaultRequest::CheckSources { track_id } => {
            VaultResponse::Sources(engine.check_sources(track_id, cancel).await?)
        }
        VaultRequest::ResumeImport { op_id } => {
            crate::imports::resume(
                engine,
                import_storage.as_ref().map_err(Clone::clone)?,
                op_id,
                cancel,
                context,
                events,
            )
            .await?
        }
        VaultRequest::InspectOrphanMedia => {
            VaultResponse::OrphanMedia(crate::imports::orphans(engine, cancel).await?)
        }
        VaultRequest::Sync => {
            events.emit(context, EventData::Sync { running: true });
            let r = engine.sync(cancel).await;
            events.emit(context, EventData::Sync { running: false });
            r?;
            VaultResponse::Synced
        }
        VaultRequest::Initialize => {
            engine.initialize(cancel).await?;
            VaultResponse::Initialized
        }
        VaultRequest::RemoveCachedMedia {
            track_id,
            source_id,
        } => VaultResponse::CacheCleared {
            bytes_removed: cache
                .ok_or_else(|| ApiError::new(ErrorCode::Storage))?
                .remove_local(&media_cache_key(track_id, source_id))?,
        },
        VaultRequest::ListImportPreviews => VaultResponse::ImportPreviews(
            crate::imports::preview::list(import_storage.as_ref().map_err(Clone::clone)?).await?,
        ),
        VaultRequest::ListImportPreviewsPage { offset, limit } => VaultResponse::ImportPreviews(
            crate::imports::preview::list_page(
                import_storage.as_ref().map_err(Clone::clone)?,
                offset,
                limit,
            )
            .await?,
        ),
        VaultRequest::PreviewImport { path, preview_id } => {
            if path.len() > 4096 {
                return Err(ApiError::new(ErrorCode::InvalidInput));
            }
            VaultResponse::ImportPreview(Box::new(
                crate::imports::preview::inspect(
                    import_storage.as_ref().map_err(Clone::clone)?,
                    path.into(),
                    preview_id,
                    cancel,
                )
                .await?,
            ))
        }
        VaultRequest::DiscardImportPreview { preview_id } => {
            if crate::imports::pending(engine, preview_id).await? {
                return Err(ApiError::new(ErrorCode::Conflict));
            }
            crate::imports::preview::discard(
                import_storage.as_ref().map_err(Clone::clone)?,
                preview_id,
            )
            .await?;
            VaultResponse::PreviewDiscarded
        }
        VaultRequest::ImportPrepared {
            preview_id,
            track_id,
            source_id,
            edit,
            write_tags,
            allow_duplicate,
        } => {
            crate::imports::preview::commit(
                engine,
                import_storage.as_ref().map_err(Clone::clone)?,
                preview_id,
                preview_id,
                track_id,
                source_id,
                edit.map(|e| *e),
                write_tags,
                allow_duplicate,
                None,
                cancel,
                context,
                events,
            )
            .await?
        }
        VaultRequest::ImportPreparedReplace {
            preview_id,
            op_id,
            track_id,
            source_id,
            expected_order,
            edit,
            write_tags,
        } => {
            crate::imports::preview::commit(
                engine,
                import_storage.as_ref().map_err(Clone::clone)?,
                preview_id,
                op_id,
                track_id,
                source_id,
                edit.map(|e| *e),
                write_tags,
                true,
                Some(expected_order),
                cancel,
                context,
                events,
            )
            .await?
        }
        VaultRequest::RewriteTrack {
            op_id,
            track_id,
            edit,
        } => {
            crate::imports::rewrite::rewrite(
                engine,
                import_storage.as_ref().map_err(Clone::clone)?,
                cache.ok_or_else(|| ApiError::new(ErrorCode::Storage))?,
                track_id,
                op_id,
                *edit,
                cancel,
                context,
                events,
            )
            .await?
        }
        VaultRequest::EditPlaylist {
            op_id,
            playlist_id,
            edit,
        } => {
            let response = crate::playlists::edit(engine, op_id, playlist_id, edit, cancel).await?;
            events.emit(context, EventData::Playlist { playlist_id });
            response
        }
        VaultRequest::EditMetadata {
            op_id,
            track_id,
            edit,
        } => crate::metadata::edit(engine, op_id, track_id, *edit, cancel).await?,
        VaultRequest::Mutate(mutation) => {
            let command = engine
                .execute(mutation.op_id, mutation.entity_id, mutation.action, cancel)
                .await?;
            if command.intent.action.name().starts_with("playlist.") {
                events.emit(
                    context,
                    EventData::Playlist {
                        playlist_id: command.intent.entity_id,
                    },
                );
            }
            events.emit(context, EventData::Command(Box::new(command.clone())));
            VaultResponse::Command(Box::new(command))
        }
        VaultRequest::Verify => VaultResponse::Snapshot(engine.verify(cancel).await?.into()),
        VaultRequest::Snapshot => {
            events.emit(
                context,
                EventData::Snapshot {
                    running: true,
                    result: None,
                },
            );
            let result = engine
                .request_snapshot(cancel)
                .await
                .map(SnapshotInfo::from);
            events.emit(
                context,
                EventData::Snapshot {
                    running: false,
                    result: result.as_ref().ok().cloned(),
                },
            );
            VaultResponse::Snapshot(result?)
        }
        VaultRequest::PlanGc => VaultResponse::Gc(Some(engine.plan_gc(cancel).await?)),
        VaultRequest::AbandonGc { plan_id } => {
            VaultResponse::Gc(Some(engine.abandon_gc(plan_id).await?))
        }
        VaultRequest::AssignGcCoordinator {
            op_id,
            target,
            expected_previous,
            force_confirmed,
        } => {
            let target = match target {
                CoordinatorTarget::ThisDevice => Some(engine.device_id().to_owned()),
                CoordinatorTarget::Device(id) => Some(id),
                CoordinatorTarget::Disabled => None,
            };
            let command = engine
                .assign_gc_coordinator(op_id, target, expected_previous, force_confirmed, cancel)
                .await?;
            events.emit(context, EventData::Command(Box::new(command.clone())));
            VaultResponse::Command(Box::new(command))
        }
        VaultRequest::InspectGc { plan_id } => VaultResponse::Gc(engine.inspect_gc(plan_id).await?),
        VaultRequest::ExecuteGc {
            plan_id,
            confirmed_hash,
        } => {
            events.emit(
                context,
                EventData::Gc {
                    running: true,
                    completed: 0,
                },
            );
            let result = engine.execute_gc(plan_id, &confirmed_hash, cancel).await;
            events.emit(
                context,
                EventData::Gc {
                    running: false,
                    completed: result.as_ref().map(|p| p.completed.len()).unwrap_or(0),
                },
            );
            VaultResponse::Gc(Some(result?))
        }
        VaultRequest::Import {
            path,
            track_id,
            source_id,
            op_id,
            allow_duplicate,
        } => {
            if path.len() > 4096 || track_id.is_nil() || source_id.is_nil() || op_id.is_nil() {
                return Err(ApiError::new(ErrorCode::InvalidInput));
            }
            crate::imports::start(
                engine,
                import_storage.as_ref().map_err(Clone::clone)?,
                std::path::PathBuf::from(path),
                None,
                track_id,
                source_id,
                op_id,
                allow_duplicate,
                None,
                None,
                cancel,
                context,
                events,
            )
            .await?
        }
        VaultRequest::ImportIncomingAudio {
            source_chat_id,
            message_id,
            track_id,
            source_id,
            op_id,
            allow_duplicate,
        } => {
            if track_id.is_nil() || source_id.is_nil() || op_id.is_nil() {
                return Err(ApiError::new(ErrorCode::InvalidInput));
            }
            if let Some(response) = crate::imports::try_incoming(
                engine,
                import_storage.as_ref().map_err(Clone::clone)?,
                source_chat_id,
                message_id,
                track_id,
                source_id,
                op_id,
                allow_duplicate,
                cancel,
                context,
                events,
            )
            .await?
            {
                return Ok(response);
            }
            if crate::imports::pending(engine, op_id).await? {
                return crate::imports::start(
                    engine,
                    import_storage.as_ref().map_err(Clone::clone)?,
                    std::path::PathBuf::new(),
                    Some((source_chat_id, message_id)),
                    track_id,
                    source_id,
                    op_id,
                    allow_duplicate,
                    None,
                    None,
                    cancel,
                    context,
                    events,
                )
                .await;
            }
            let remote = engine
                .transport()
                .message(source_chat_id, message_id, cancel)
                .await?
                .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?;
            if remote.record()?.is_some() {
                return Err(ApiError::new(ErrorCode::InvalidInput));
            }
            let file = remote
                .file
                .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?;
            let bytes = u64::try_from(file.size)
                .ok()
                .filter(|size| *size > 0 && *size <= vault_media::MAX_IMPORT_BYTES)
                .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?;
            let temporary = tempfile::tempdir().map_err(|_| ApiError::new(ErrorCode::Storage))?;
            let cache =
                vault_media::CacheManager::open(temporary.path(), bytes).map_err(ApiError::from)?;
            let lease = vault_media::download_to_cache(
                engine.transport(),
                &file,
                &cache,
                vault_media::DownloadOptions {
                    cache_key: format!("incoming:{source_chat_id}:{message_id}"),
                    expected_sha256: None,
                    pinned: true,
                },
                cancel,
                &|_, _| {},
            )
            .await
            .map_err(ApiError::from)?;
            let filename = std::path::Path::new(&file.name)
                .file_name()
                .and_then(|value| value.to_str())
                .filter(|value| !value.is_empty() && value.len() <= 240)
                .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?;
            let _extension = std::path::Path::new(filename)
                .extension()
                .and_then(|value| value.to_str())
                .filter(|value| !value.is_empty() && value.len() <= 8)
                .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?;
            let audio_path = temporary.path().join(filename);
            let source_path = lease.path.clone();
            let destination_path = audio_path.clone();
            tokio::task::spawn_blocking(move || std::fs::copy(source_path, destination_path))
                .await
                .map_err(|_| ApiError::new(ErrorCode::Internal))?
                .map_err(|_| ApiError::new(ErrorCode::Storage))?;
            crate::imports::start(
                engine,
                import_storage.as_ref().map_err(Clone::clone)?,
                audio_path,
                Some((source_chat_id, message_id)),
                track_id,
                source_id,
                op_id,
                allow_duplicate,
                None,
                None,
                cancel,
                context,
                events,
            )
            .await?
        }
        VaultRequest::ShareTrack {
            op_id,
            track_id,
            source_id,
            recipient_chat_id,
        } => {
            let info = crate::sharing::send(
                engine,
                op_id,
                track_id,
                source_id,
                recipient_chat_id,
                cancel,
            )
            .await?;
            if let Some(message_id) = info.message_id {
                events.emit(
                    context,
                    EventData::Share {
                        recipient_chat_id,
                        message_id,
                    },
                );
            }
            VaultResponse::Shared(info)
        }
        VaultRequest::GetShareStatus { op_id } => {
            VaultResponse::ShareStatus(crate::sharing::status(engine, op_id).await?)
        }
        VaultRequest::DownloadForOffline {
            download_id,
            track_id,
            source_id,
            pinned,
        } => {
            if download_id.is_nil() || track_id.is_nil() || source_id.is_nil() {
                return Err(ApiError::new(ErrorCode::InvalidInput));
            }
            let cache = cache.ok_or_else(|| ApiError::new(ErrorCode::Storage))?;
            if cancel.is_cancelled() {
                return Err(ApiError::new(ErrorCode::Cancelled));
            }
            let key = media_cache_key(track_id, source_id);
            let lane = playback_lane.ok_or_else(|| ApiError::new(ErrorCode::Internal))?;
            // Integrity verification hashes the full file and persists LRU;
            // pinning also persists an index. Do neither on the actor/executor.
            // Keep the lease during pin and receipt publication. The actor
            // awaits this worker (including on shutdown) while servicing only
            // playback; ordinary requests and resume barriers stay ordered.
            let probe = {
                let cache = cache.clone();
                let key = key.clone();
                let cancel = cancel.clone();
                tokio::task::spawn_blocking(move || {
                    if cancel.is_cancelled() {
                        return Err(ApiError::new(ErrorCode::Cancelled));
                    }
                    let lease = cache.acquire_for_playback(&key)?;
                    if cancel.is_cancelled() {
                        return Err(ApiError::new(ErrorCode::Cancelled));
                    }
                    if let Some(lease) = &lease
                        && pinned
                        && !lease.entry.pinned
                    {
                        cache.pin(&key, true)?;
                    }
                    Ok::<_, ApiError>(lease)
                })
            };
            let lease = lane
                .while_io(engine, probe)
                .await
                .map_err(|_| ApiError::new(ErrorCode::Internal))??;
            if cancel.is_cancelled() {
                return Err(ApiError::new(ErrorCode::Cancelled));
            }
            if let Some(lease) = lease {
                let info = DownloadInfo {
                    download_id,
                    track_id,
                    state: DownloadState::FullyCached,
                    bytes_downloaded: lease.entry.size_bytes,
                    total_bytes: Some(lease.entry.size_bytes),
                    pinned: lease.entry.pinned || pinned,
                };
                lane.while_io(
                    engine,
                    complete_download(downloads, download_id, Ok(info.clone()), context, events),
                )
                .await;
                drop(lease);
                if cancel.is_cancelled() {
                    return Err(ApiError::new(ErrorCode::Cancelled));
                }
                VaultResponse::Download(info)
            } else {
                // A playback request can arrive just as the disk probe
                // completes. Give the currently queued playback jobs a turn
                // before entering the serialized online source resolution.
                // Bound the drain by the queue's initial length: a flood of
                // new playback requests cannot indefinitely prevent dispatch.
                for _ in 0..lane.jobs.len() {
                    if cancel.is_cancelled() || lane.lifetime.is_cancelled() {
                        return Err(ApiError::new(ErrorCode::Cancelled));
                    }
                    let Ok(job) = lane.jobs.try_recv() else {
                        break;
                    };
                    lane.serve(engine, job).await;
                }
                if cancel.is_cancelled() {
                    return Err(ApiError::new(ErrorCode::Cancelled));
                }
                let (file, expected_sha, total) =
                    engine.media_file(track_id, source_id, cancel).await?;
                if file.size < 0 || u64::try_from(file.size).ok() != Some(total) {
                    return Err(ApiError::new(ErrorCode::Integrity));
                }
                // Legacy sources may not carry a remote digest. A previously
                // verified cache entry still supplies a checksum for repair.
                let expected_sha = match expected_sha {
                    Some(digest) => Some(digest),
                    None => cache
                        .entries()?
                        .into_iter()
                        .find(|entry| entry.key == key)
                        .map(|entry| entry.sha256),
                };
                if cancel.is_cancelled() {
                    return Err(ApiError::new(ErrorCode::Cancelled));
                }
                let initial = DownloadInfo {
                    download_id,
                    track_id,
                    state: DownloadState::Downloading,
                    bytes_downloaded: 0,
                    total_bytes: Some(total),
                    pinned,
                };
                // A pause may have committed while media_file awaited the
                // network. Never publish Downloading after that transition.
                update_download(downloads, initial.clone(), context, events);
                let download_cancel = downloads
                    .lock()
                    .map_err(|_| ApiError::new(ErrorCode::Internal))?
                    .jobs
                    .get(&download_id)
                    .map(|job| job.cancel.clone())
                    .ok_or_else(|| ApiError::new(ErrorCode::Internal))?;
                let transport = engine.transport_clone();
                let reader = engine.reader();
                let cache = cache.clone();
                let task_downloads = downloads.clone();
                let task_events = events.clone();
                let task_context = context.clone();
                let task = tokio::spawn(async move {
                    let progress_downloads = task_downloads.clone();
                    let progress_events = task_events.clone();
                    let progress_context = task_context.clone();
                    let result = vault_media::download_to_cache(
                        &transport,
                        &file,
                        &cache,
                        vault_media::DownloadOptions {
                            cache_key: key,
                            expected_sha256: expected_sha,
                            pinned,
                        },
                        &download_cancel,
                        &move |bytes, total| {
                            let info = DownloadInfo {
                                download_id,
                                track_id,
                                state: DownloadState::Downloading,
                                bytes_downloaded: bytes,
                                total_bytes: Some(total),
                                pinned,
                            };
                            update_download(
                                &progress_downloads,
                                info,
                                &progress_context,
                                &progress_events,
                            );
                        },
                    )
                    .await;
                    match result {
                        Ok(lease) => {
                            let info = DownloadInfo {
                                download_id,
                                track_id,
                                state: DownloadState::FullyCached,
                                bytes_downloaded: lease.entry.size_bytes,
                                total_bytes: Some(lease.entry.size_bytes),
                                pinned: lease.entry.pinned,
                            };
                            complete_download(
                                &task_downloads,
                                download_id,
                                Ok(info),
                                &task_context,
                                &task_events,
                            )
                            .await;
                            // Refresh the downloaded library filter once, after
                            // verification, rather than on every range update.
                            if let Ok(cursor) = reader.cursor().await {
                                task_events.emit(
                                    &task_context,
                                    EventData::Library {
                                        cursor: cursor.to_string(),
                                    },
                                );
                            }
                        }
                        Err(error) => {
                            let error = ApiError::from(error);
                            finish_download_error(
                                download_id,
                                &error,
                                &task_downloads,
                                &task_context,
                                &task_events,
                            )
                            .await;
                            if pinned {
                                task_events.emit(&task_context, EventData::Warning(error));
                            }
                        }
                    }
                });
                if let Ok(mut queue) = downloads.lock()
                    && let Some(job) = queue.jobs.get_mut(&download_id)
                {
                    job.task = Some(task);
                }
                VaultResponse::Download(initial)
            }
        }
        VaultRequest::PinCachedMedia {
            track_id,
            source_id,
            pinned,
        } => {
            let cache = cache.ok_or_else(|| ApiError::new(ErrorCode::Storage))?;
            cache
                .pin(&media_cache_key(track_id, source_id), pinned)
                .map_err(ApiError::from)?;
            VaultResponse::CachePinned
        }
        VaultRequest::GetCacheStats => {
            let cache = cache.ok_or_else(|| ApiError::new(ErrorCode::Storage))?;
            VaultResponse::CacheStats(cache.stats().map_err(ApiError::from)?)
        }
        VaultRequest::PauseDownload { .. } | VaultRequest::ResumeDownload { .. } => {
            // These operate on the durable queue with its own transaction
            // fence, ahead of the network actor's ordinary request lane.
            return Err(ApiError::new(ErrorCode::Conflict));
        }
        VaultRequest::SetCacheQuota { .. } => {
            // Profile quota changes must atomically publish backend.json and
            // index.json through Backend::service_request's undo journal.
            // A standalone service has no exclusive ProfileLease/config path;
            // silently updating only its cache index would break recovery.
            return Err(ApiError::new(ErrorCode::Conflict));
        }
        VaultRequest::ClearLocalCache => {
            let cache = cache
                .ok_or_else(|| ApiError::new(ErrorCode::Storage))?
                .clone();
            let bytes_removed = tokio::task::spawn_blocking(move || cache.clear_unpinned())
                .await
                .map_err(|_| ApiError::new(ErrorCode::Internal))?
                .map_err(ApiError::from)?;
            VaultResponse::CacheCleared { bytes_removed }
        }
        VaultRequest::ImportBackup { path } => {
            engine.require_online(cancel).await?;
            if path.len() > 4096 {
                return Err(ApiError::new(ErrorCode::InvalidInput));
            }
            let archive_path = std::path::PathBuf::from(path);
            let file_type = std::fs::symlink_metadata(&archive_path)
                .map_err(|_| ApiError::new(ErrorCode::InvalidInput))?;
            if file_type.file_type().is_symlink() || !file_type.is_file() {
                return Err(ApiError::new(ErrorCode::InvalidInput));
            }
            let backup = tokio::task::spawn_blocking(move || {
                vault_snapshot::backup::inspect(
                    &archive_path,
                    vault_snapshot::backup::Limits::default(),
                )
            })
            .await
            .map_err(|_| ApiError::new(ErrorCode::Internal))?
            .map_err(|_| ApiError::new(ErrorCode::Integrity))?;
            let fingerprint = vault_snapshot::digest(
                &vault_protocol::canonical_json(&backup.manifest)
                    .map_err(|_| ApiError::new(ErrorCode::Integrity))?,
            );
            let setting_key = "backup.restore.session.v1".to_owned();
            let persisted = engine
                .local_setting(setting_key.clone())
                .await?
                .map(|json| {
                    serde_json::from_str::<RestoreSession>(&json)
                        .map_err(|_| ApiError::new(ErrorCode::Integrity))
                })
                .transpose()?;
            let plan = if let Some(session) = persisted {
                if session.fingerprint != fingerprint
                    || session.plan.target_vault_id != engine.binding().vault_id
                    || session.plan.source_vault_id != backup.manifest.vault_id
                {
                    return Err(ApiError::new(ErrorCode::Conflict));
                }
                session.plan
            } else {
                let state = engine.state().await?;
                if state.generation != 0
                    || state.last_event_message_id.is_some()
                    || !state.tracks.is_empty()
                    || !state.playlists.is_empty()
                    || !state.entries.is_empty()
                    || !state.favorites.is_empty()
                    || !state.tombstones.tracks.is_empty()
                    || !state.tombstones.playlists.is_empty()
                    || !state.tombstones.entries.is_empty()
                    || !state.applied.is_empty()
                {
                    return Err(ApiError::new(ErrorCode::Conflict));
                }
                if backup.manifest.kind == vault_snapshot::backup::BackupKind::Metadata
                    && backup.manifest.owner_id != engine.binding().owner_id
                {
                    return Err(ApiError::new(ErrorCode::Conflict));
                }
                let target_vault = engine.binding().vault_id;
                let target_chat = engine.binding().chat_id;
                let mut sources = std::collections::BTreeMap::new();
                events.emit(
                    context,
                    EventData::BackupRestore {
                        phase: "media".into(),
                        completed: 0,
                        total: backup.state.tracks.len(),
                    },
                );
                let existing =
                    collect_restore_media(engine.transport(), target_chat, target_vault, cancel)
                        .await?;
                let temporary = tempfile::tempdir()?;
                let download_cache = vault_media::CacheManager::open(
                    temporary.path(),
                    vault_media::MAX_IMPORT_BYTES,
                )?;
                let mut artworks = std::collections::BTreeMap::new();
                let mut lyrics = std::collections::BTreeMap::new();
                for (old_track_id, track) in &backup.state.tracks {
                    let downloaded;
                    let (media_path, entry) = if let Some(path) = backup.media_path(*old_track_id) {
                        (
                            path.to_owned(),
                            backup
                                .manifest
                                .entries
                                .get(&format!("media/{old_track_id}"))
                                .ok_or_else(|| ApiError::new(ErrorCode::Integrity))?
                                .clone(),
                        )
                    } else {
                        let (lease, checksum) = crate::backups::download_source(
                            engine.transport(),
                            track,
                            engine.binding().owner_id,
                            &download_cache,
                            cancel,
                        )
                        .await?;
                        downloaded = lease;
                        (downloaded.path.clone(), checksum)
                    };
                    let import_id =
                        restore_uuid(target_vault, &fingerprint, *old_track_id, b"media");
                    let message = crate::backups::upload_restore(
                        engine,
                        &existing,
                        import_id,
                        media_path.clone(),
                        &entry,
                        cancel,
                    )
                    .await?;
                    if let Some(artwork) = crate::backups::restore_artwork(
                        engine,
                        &backup,
                        track,
                        &media_path,
                        &download_cache,
                        &existing,
                        restore_uuid(target_vault, &fingerprint, *old_track_id, b"artwork"),
                        cancel,
                    )
                    .await?
                    {
                        artworks.insert(
                            restore_uuid(target_vault, &fingerprint, *old_track_id, b"source"),
                            artwork,
                        );
                    }
                    sources.insert(
                        *old_track_id,
                        vault_domain::Source {
                            source_id: restore_uuid(
                                target_vault,
                                &fingerprint,
                                *old_track_id,
                                b"source",
                            ),
                            chat_id: target_chat,
                            message_id: message.id,
                            sha256: Some(entry.sha256.clone()),
                            size_bytes: Some(entry.bytes),
                        },
                    );
                    if let Some(source) = crate::backups::restore_lyrics(
                        engine,
                        &backup,
                        track,
                        &download_cache,
                        &existing,
                        restore_uuid(target_vault, &fingerprint, *old_track_id, b"lyrics"),
                        cancel,
                    )
                    .await?
                    {
                        lyrics.insert(*old_track_id, source);
                    }
                    events.emit(
                        context,
                        EventData::BackupRestore {
                            phase: "media".into(),
                            completed: sources.len(),
                            total: backup.state.tracks.len(),
                        },
                    );
                    if !track.sources.values().any(|source| {
                        source
                            .sha256
                            .as_deref()
                            .is_none_or(|sha| sha == entry.sha256)
                    }) {
                        return Err(ApiError::new(ErrorCode::Integrity));
                    }
                }
                let mut playlist_artwork = std::collections::BTreeMap::new();
                for playlist in backup.state.playlists.values() {
                    if let Some(source) = crate::backups::restore_playlist_artwork(
                        engine,
                        &backup,
                        playlist,
                        &download_cache,
                        restore_uuid(
                            target_vault,
                            &fingerprint,
                            playlist.playlist_id,
                            b"playlist-artwork",
                        ),
                        cancel,
                    )
                    .await?
                    {
                        playlist_artwork.insert(playlist.playlist_id, source);
                    }
                }
                let mut plan = vault_snapshot::backup::plan_new_vault_with_attachments(
                    &backup,
                    target_vault,
                    target_chat,
                    &sources,
                    &lyrics,
                    &playlist_artwork,
                )
                .map_err(|_| ApiError::new(ErrorCode::Integrity))?;
                for operation in &mut plan.operations {
                    if let vault_domain::Action::TrackRegister { metadata, source } =
                        &mut operation.action
                        && let Some(artwork) = metadata.artwork.as_mut()
                    {
                        artwork.source = artworks.get(&source.source_id).cloned();
                    }
                }
                let session = RestoreSession {
                    fingerprint,
                    plan: plan.clone(),
                };
                let json = serde_json::to_string(&session)
                    .map_err(|_| ApiError::new(ErrorCode::Internal))?;
                engine.set_local_setting(setting_key.clone(), json).await?;
                plan
            };
            events.emit(
                context,
                EventData::BackupRestore {
                    phase: "library".into(),
                    completed: 0,
                    total: plan.operations.len(),
                },
            );
            let mut applied = 0usize;
            for operation in &plan.operations {
                let command = engine
                    .execute(
                        operation.op_id,
                        operation.entity_id,
                        operation.action.clone(),
                        cancel,
                    )
                    .await?;
                match command.status {
                    vault_db::CommandStatus::Applied => applied += 1,
                    vault_db::CommandStatus::RejectedByReducer => {
                        return Err(ApiError::new(ErrorCode::Conflict));
                    }
                    _ => return Err(ApiError::new(ErrorCode::Timeout)),
                }
                events.emit(context, EventData::Command(Box::new(command)));
                events.emit(
                    context,
                    EventData::BackupRestore {
                        phase: "library".into(),
                        completed: applied,
                        total: plan.operations.len(),
                    },
                );
            }
            engine.clear_local_setting(setting_key).await?;
            VaultResponse::BackupRestored {
                source_vault_id: plan.source_vault_id,
                tracks: backup.state.tracks.len(),
                playlists: backup.state.playlists.len(),
                operations: applied,
            }
        }
        VaultRequest::GetDownloadStatus { .. } | VaultRequest::CancelDownload { .. } => {
            return Err(ApiError::new(ErrorCode::Internal));
        }
    })
}

#[cfg(test)]
#[allow(
    clippy::unwrap_used,
    clippy::expect_used,
    reason = "playback fixture and channel timeout failures are test assertions"
)]
mod playback_lane_tests {
    use super::*;
    use vault_db::{Binding, Database};
    use vault_domain::{Action, ChatId, Metadata, Source, UserId};
    use vault_protocol::{Record, VaultInit, encode_text};
    use vault_testkit::FakeServer;

    async fn startup_fixture() -> (FakeServer, SyncEngine<vault_testkit::FakeTelegram>, Uuid) {
        let binding = Binding {
            vault_id: Uuid::new_v4(),
            owner_id: UserId::new(42).unwrap(),
            chat_id: ChatId::new(-100).unwrap(),
        };
        let server = FakeServer::new(binding.chat_id, binding.owner_id);
        let transport = server.client().unwrap();
        let cancel = CancellationToken::new();
        transport
            .send_text(
                binding.chat_id,
                encode_text(&Record::Init(VaultInit {
                    vault_id: binding.vault_id,
                    owner_telegram_user_id: binding.owner_id,
                    created_by: "kiyora".into(),
                    created_at_utc: "2026-10-21T00:00:00Z".into(),
                }))
                .unwrap(),
                &cancel,
            )
            .await
            .unwrap();
        let mut setup = SyncEngine::new(
            transport,
            Database::memory(binding).unwrap(),
            "setup".into(),
        );
        setup.initialize(&cancel).await.unwrap();
        let remote = server
            .add_incoming_document("saved.wav".into(), "audio/wav".into(), vec![1; 4096])
            .unwrap();
        let track_id = Uuid::new_v4();
        setup
            .execute(
                Uuid::new_v4(),
                track_id,
                Action::TrackRegister {
                    metadata: Metadata {
                        title: "Saved locally".into(),
                        ..Default::default()
                    },
                    source: Source {
                        source_id: Uuid::new_v4(),
                        chat_id: binding.chat_id,
                        message_id: remote.id,
                        sha256: None,
                        size_bytes: Some(4096),
                    },
                },
                &cancel,
            )
            .await
            .unwrap();
        let engine =
            SyncEngine::with_projection(server.client().unwrap(), setup.reader(), "restart".into());
        (server, engine, track_id)
    }

    fn startup_context() -> Context {
        Context {
            profile_id: Uuid::new_v4(),
            session_id: Uuid::new_v4(),
            vault_id: None,
        }
    }

    async fn wait_for_mode(service: &VaultService, mode: RuntimeMode) {
        let mut receiver = service.status_changes();
        tokio::time::timeout(Duration::from_secs(8), async {
            loop {
                let current = receiver.borrow_and_update();
                if current.mode == mode && current.vault.is_some() {
                    break;
                }
                drop(current);
                receiver.changed().await.unwrap();
            }
        })
        .await
        .unwrap();
    }

    fn drain_events(receiver: &mut broadcast::Receiver<BackendEvent>) -> Vec<EventData> {
        let mut collected = Vec::new();
        loop {
            match receiver.try_recv() {
                Ok(event) => collected.push(event.data),
                Err(broadcast::error::TryRecvError::Empty) => return collected,
                Err(error) => panic!("unexpected event stream error: {error}"),
            }
        }
    }

    #[tokio::test]
    async fn empty_new_vault_initializes_and_reopens_without_republishing() {
        let binding = Binding {
            vault_id: Uuid::new_v4(),
            owner_id: UserId::new(42).unwrap(),
            chat_id: ChatId::new(-100).unwrap(),
        };
        let server = FakeServer::new(binding.chat_id, binding.owner_id);
        let cancel = CancellationToken::new();
        server
            .client()
            .unwrap()
            .send_text(
                binding.chat_id,
                encode_text(&Record::Init(VaultInit {
                    vault_id: binding.vault_id,
                    owner_telegram_user_id: binding.owner_id,
                    created_by: "kiyora".into(),
                    created_at_utc: "2026-10-21T00:00:00Z".into(),
                }))
                .unwrap(),
                &cancel,
            )
            .await
            .unwrap();
        let engine = SyncEngine::new(
            server.client().unwrap(),
            Database::memory(binding).unwrap(),
            "first-run".into(),
        );
        // A fresh create is explicitly initialized by its caller. The actor
        // must not attempt a competing background sync or await empty-track
        // events that will never be emitted.
        let service = VaultService::start_inner(
            engine,
            startup_context(),
            EventBus::default(),
            None,
            Arc::new(|| None),
            true,
            true,
        );
        assert!(matches!(
            service
                .request(VaultRequest::Initialize, &cancel)
                .await
                .unwrap(),
            VaultResponse::Initialized
        ));
        wait_for_mode(&service, RuntimeMode::OnlineReady).await;
        assert!(
            service
                .reader()
                .library(None, 0, 1)
                .await
                .unwrap()
                .is_empty()
        );
        let commit = service.status().vault.unwrap().verified_commit_id.unwrap();
        let reader = service.reader();
        service.shutdown().await.unwrap();

        // A restart with an uncleared durable creation intent must audit the
        // existing commit, keep the empty projection, and never create an Init.
        let reopened_engine =
            SyncEngine::with_projection(server.client().unwrap(), reader, "restart".into());
        let reopened = VaultService::start_inner(
            reopened_engine,
            startup_context(),
            EventBus::default(),
            None,
            Arc::new(|| None),
            true,
            false,
        );
        wait_for_mode(&reopened, RuntimeMode::OnlineReady).await;
        assert_eq!(
            reopened.status().vault.unwrap().verified_commit_id,
            Some(commit)
        );
        assert!(
            reopened
                .reader()
                .library(None, 0, 1)
                .await
                .unwrap()
                .is_empty()
        );
        assert_eq!(
            server
                .messages()
                .unwrap()
                .iter()
                .filter(|message| matches!(message.record().unwrap(), Some(Record::Init(_))))
                .count(),
            1
        );
        reopened.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn startup_waits_for_connection_without_blocking_local_library() {
        use std::sync::atomic::{AtomicBool, Ordering};
        let (server, engine, track_id) = startup_fixture().await;
        let initial_history_calls = server.history_calls().unwrap();
        let connected = Arc::new(AtomicBool::new(false));
        let gate: ConnectionGate = {
            let connected = connected.clone();
            Arc::new(move || {
                (!connected.load(Ordering::SeqCst)).then_some(RuntimeMode::Reconnecting)
            })
        };
        let bus = EventBus::default();
        let mut events = bus.subscribe();
        let service =
            VaultService::start_inner(engine, startup_context(), bus, None, gate, false, false);
        wait_for_mode(&service, RuntimeMode::Reconnecting).await;
        assert_eq!(
            service.reader().library(None, 0, 1).await.unwrap()[0].track_id,
            track_id
        );
        assert_eq!(server.history_calls().unwrap(), initial_history_calls);
        // A locally queued favorite and an auth-ready update are not proof that
        // the TDLib connection is ready. Neither should start a remote request.
        let op_id = Uuid::new_v4();
        service
            .request(
                VaultRequest::Mutate(Box::new(Mutation {
                    op_id,
                    entity_id: track_id,
                    action: Action::FavoriteSet {
                        set_name: "liked".into(),
                        value: true,
                    },
                })),
                &CancellationToken::new(),
            )
            .await
            .unwrap();
        server.emit_update(Update::Connected).unwrap();
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert_eq!(server.history_calls().unwrap(), initial_history_calls);
        assert!(!drain_events(&mut events).iter().any(|event| matches!(
            event,
            EventData::Warning(_) | EventData::Sync { running: true }
        )));
        connected.store(true, Ordering::SeqCst);
        server.emit_update(Update::Connected).unwrap();
        wait_for_mode(&service, RuntimeMode::OnlineReady).await;
        assert!(server.history_calls().unwrap() > initial_history_calls);
        // The mandatory server audit is allowed to report READY before the
        // durable local favorites outbox finishes. Observe its completion via
        // service events rather than requiring the UI transition to wait.
        let mut received = drain_events(&mut events);
        if service
            .reader()
            .command(op_id)
            .await
            .unwrap()
            .unwrap()
            .status
            != vault_db::CommandStatus::Applied
        {
            tokio::time::timeout(Duration::from_secs(5), async {
                loop {
                    received.push(events.recv().await.unwrap().data);
                    if service
                        .reader()
                        .command(op_id)
                        .await
                        .unwrap()
                        .unwrap()
                        .status
                        == vault_db::CommandStatus::Applied
                    {
                        break;
                    }
                }
            })
            .await
            .expect("the local favorites outbox should drain after readiness");
        }
        assert_eq!(
            service
                .reader()
                .command(op_id)
                .await
                .unwrap()
                .unwrap()
                .status,
            vault_db::CommandStatus::Applied
        );
        received.extend(drain_events(&mut events));
        assert!(
            received
                .iter()
                .any(|event| matches!(event, EventData::Sync { running: true }))
        );
        assert!(
            received
                .iter()
                .any(|event| matches!(event, EventData::Sync { running: false }))
        );
        assert!(
            !received
                .iter()
                .any(|event| matches!(event, EventData::Warning(_)))
        );
        service.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn background_connection_loss_retries_without_mislabeling_explicit_errors() {
        let (server, engine, _) = startup_fixture().await;
        server
            .set_faults(vault_testkit::Faults {
                offline: true,
                ..Default::default()
            })
            .unwrap();
        let bus = EventBus::default();
        let mut events = bus.subscribe();
        let service = VaultService::start(engine, startup_context(), bus);
        wait_for_mode(&service, RuntimeMode::Reconnecting).await;
        assert!(
            !drain_events(&mut events)
                .iter()
                .any(|event| matches!(event, EventData::Warning(_)))
        );
        let explicit = service
            .request(
                VaultRequest::Mutate(Box::new(Mutation {
                    op_id: Uuid::new_v4(),
                    entity_id: Uuid::new_v4(),
                    action: Action::PlaylistCreate {
                        title: "explicit".into(),
                    },
                })),
                &CancellationToken::new(),
            )
            .await
            .unwrap_err();
        assert_eq!(explicit.code, ErrorCode::Readonly);
        assert!(drain_events(&mut events).iter().any(
            |event| matches!(event, EventData::Warning(error) if error.code == ErrorCode::Readonly)
        ));
        // No Connected update: the scheduled backoff must also detect recovery.
        server.set_faults(vault_testkit::Faults::default()).unwrap();
        wait_for_mode(&service, RuntimeMode::OnlineReady).await;
        assert!(
            !drain_events(&mut events)
                .iter()
                .any(|event| matches!(event, EventData::Warning(_)))
        );
        service.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn real_startup_vault_validation_error_retains_its_code() {
        let (server, engine, _) = startup_fixture().await;
        server.set_private(false).unwrap();
        let bus = EventBus::default();
        let mut events = bus.subscribe();
        let service = VaultService::start(engine, startup_context(), bus);
        wait_for_mode(&service, RuntimeMode::DegradedReadonly).await;
        let received = drain_events(&mut events);
        assert!(received.iter().any(|event| matches!(event, EventData::Warning(error) if error.code == ErrorCode::UnsafeVault)));
        assert!(!received.iter().any(
            |event| matches!(event, EventData::Warning(error) if error.code == ErrorCode::Readonly)
        ));
        service.shutdown().await.unwrap();
    }

    #[tokio::test]
    async fn blocked_download_io_yields_to_playback_and_drains_on_shutdown() {
        let binding = Binding {
            vault_id: Uuid::new_v4(),
            owner_id: UserId::new(42).unwrap(),
            chat_id: ChatId::new(-100).unwrap(),
        };
        let server = FakeServer::new(binding.chat_id, binding.owner_id);
        let transport = server.client().unwrap();
        let lifetime = CancellationToken::new();
        transport
            .send_text(
                binding.chat_id,
                encode_text(&Record::Init(VaultInit {
                    vault_id: binding.vault_id,
                    owner_telegram_user_id: binding.owner_id,
                    created_by: "kiyora".into(),
                    created_at_utc: "2026-10-21T00:00:00Z".into(),
                }))
                .unwrap(),
                &lifetime,
            )
            .await
            .unwrap();
        let mut engine = SyncEngine::new(
            transport,
            Database::memory(binding).unwrap(),
            "setup".into(),
        );
        engine.initialize(&lifetime).await.unwrap();
        let bytes = vec![1; 4096];
        let remote = server
            .add_incoming_document("test.wav".into(), "audio/wav".into(), bytes.clone())
            .unwrap();
        let track_id = Uuid::new_v4();
        let source_id = Uuid::new_v4();
        engine
            .execute(
                Uuid::new_v4(),
                track_id,
                Action::TrackRegister {
                    metadata: Metadata {
                        title: "Priority".into(),
                        ..Default::default()
                    },
                    source: Source {
                        source_id,
                        chat_id: binding.chat_id,
                        message_id: remote.id,
                        sha256: Some(vault_snapshot::digest(&bytes)),
                        size_bytes: Some(bytes.len() as u64),
                    },
                },
                &lifetime,
            )
            .await
            .unwrap();

        let context = Context {
            profile_id: Uuid::new_v4(),
            session_id: Uuid::new_v4(),
            vault_id: Some(binding.vault_id),
        };
        let events = EventBus::default();
        let (status, _) = watch::channel(Status {
            context: context.clone(),
            mode: RuntimeMode::OnlineReady,
            vault: None,
        });
        let (send, mut jobs) = mpsc::channel(8);
        let mut observed = ProjectionObservation::default();
        let mut last_activity = tokio::time::Instant::now();
        let mut lane = PlaybackLane {
            jobs: &mut jobs,
            context: &context,
            events: &events,
            status: &status,
            connection_gate: &(Arc::new(|| None) as ConnectionGate),
            observed: &mut observed,
            lifetime: &lifetime,
            cache: None,
            last_activity: &mut last_activity,
        };
        let (started_tx, started_rx) = oneshot::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let io = tokio::task::spawn_blocking(move || {
            started_tx.send(()).unwrap();
            release_rx.recv_timeout(Duration::from_secs(5)).unwrap();
            7
        });
        let drive = lane.while_io(&mut engine, io);
        let check = async {
            started_rx.await.unwrap();
            let (reply, result) = oneshot::channel();
            send.send(PlaybackJob {
                track_id,
                source_id,
                cancel: CancellationToken::new(),
                reply,
            })
            .await
            .unwrap();
            let resolved = tokio::time::timeout(Duration::from_secs(2), result)
                .await
                .expect("playback stalled behind download cache I/O")
                .unwrap()
                .unwrap();
            assert!(matches!(resolved, vault_media::PlaybackInput::Remote(_)));
            // Shutdown must not detach the still-running cache worker.
            lifetime.cancel();
            let (reply, mut result) = oneshot::channel();
            send.send(PlaybackJob {
                track_id,
                source_id,
                cancel: CancellationToken::new(),
                reply,
            })
            .await
            .unwrap();
            assert!(
                tokio::time::timeout(Duration::from_millis(20), &mut result)
                    .await
                    .is_err()
            );
            release_tx.send(()).unwrap();
        };
        let (result, ()) = tokio::join!(drive, check);
        assert_eq!(result.unwrap(), 7);
    }
}
