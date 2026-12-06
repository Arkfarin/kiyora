use super::{BridgeError, auth::Operation, id, runtime};
use std::collections::BTreeSet;
use uuid::Uuid;
use vault_core::{ApiError, ErrorCode, VaultRequest, VaultResponse};

#[derive(Debug, Clone)]
pub enum Availability {
    Unavailable,
    RemoteOnly,
    Queued,
    Downloading,
    Paused,
    PartiallyCached,
    FullyCached,
    FailedRetryable,
    FailedPermanent,
    Cancelled,
}
#[derive(Debug, Clone)]
pub struct Download {
    pub id: String,
    pub track_id: String,
    pub state: Availability,
    pub bytes_downloaded: u64,
    pub total_bytes: Option<u64>,
    pub pinned: bool,
}
impl From<vault_core::DownloadInfo> for Download {
    fn from(d: vault_core::DownloadInfo) -> Self {
        use vault_core::DownloadState as S;
        Self {
            id: d.download_id.to_string(),
            track_id: d.track_id.to_string(),
            state: match d.state {
                S::Unavailable => Availability::Unavailable,
                S::RemoteOnly => Availability::RemoteOnly,
                S::Queued => Availability::Queued,
                S::Downloading => Availability::Downloading,
                S::Paused => Availability::Paused,
                S::PartiallyCached => Availability::PartiallyCached,
                S::FullyCached => Availability::FullyCached,
                S::FailedRetryable => Availability::FailedRetryable,
                S::FailedPermanent => Availability::FailedPermanent,
                S::Cancelled => Availability::Cancelled,
            },
            bytes_downloaded: d.bytes_downloaded,
            total_bytes: d.total_bytes,
            pinned: d.pinned,
        }
    }
}
#[derive(Debug, Clone)]
pub struct DownloadRow {
    pub download: Download,
    pub title: Option<String>,
    pub artist: Option<String>,
}

#[derive(Debug, Clone)]
pub struct DownloadList {
    pub rows: Vec<DownloadRow>,
    pub omitted_history: u32,
}

/// All active transfers plus a bounded recent history. Completed records are
/// transfer receipts, not a guarantee that the underlying cache still exists.
pub async fn downloads(session_id: String) -> Result<DownloadList, BridgeError> {
    let runtime = runtime().await?;
    let session = id(&session_id)?;
    let entries = runtime.backend.downloads(session).await?;
    let (active, mut history): (Vec<_>, Vec<_>) = entries.into_iter().rev().partition(|entry| {
        matches!(
            entry.state,
            vault_core::DownloadState::Queued
                | vault_core::DownloadState::Downloading
                | vault_core::DownloadState::Paused
        )
    });
    // The core currently allows 67 active/queued jobs. Never silently hide
    // cancellable transfers if that bound changes.
    if active.len() > 128 {
        return Err(ApiError::new(ErrorCode::Backpressure).into());
    }
    let omitted_history = history.len().saturating_sub(128) as u32;
    history.truncate(128);
    let entries: Vec<_> = active.into_iter().chain(history).collect();
    let mut rows = Vec::with_capacity(entries.len());
    if !entries.is_empty() {
        let reader = runtime.backend.local_reader(session).await?;
        let ids: Vec<_> = entries.iter().map(|entry| entry.track_id).collect();
        let tracks = reader.tracks_by_ids(ids).await.map_err(ApiError::from)?;
        for (entry, track) in entries.into_iter().zip(tracks) {
            let (title, artist) = track.map_or((None, None), |track| {
                (Some(track.metadata.title), Some(track.metadata.performer))
            });
            rows.push(DownloadRow {
                download: entry.into(),
                title,
                artist,
            });
        }
        // Fence the metadata read against a profile switch as well.
        runtime.backend.local_reader(session).await?;
    }
    Ok(DownloadList {
        rows,
        omitted_history,
    })
}

async fn download_request(
    session: String,
    request: VaultRequest,
    operation: &Operation,
) -> Result<Download, BridgeError> {
    match runtime()
        .await?
        .backend
        .service_request(id(&session)?, request, &operation.token)
        .await?
    {
        VaultResponse::Download(d) => Ok(d.into()),
        _ => Err(ApiError::new(ErrorCode::Internal).into()),
    }
}
pub async fn download(
    session_id: String,
    download_id: String,
    track_id: String,
    source_id: String,
    pinned: bool,
    operation: &Operation,
) -> Result<Download, BridgeError> {
    download_request(
        session_id,
        VaultRequest::DownloadForOffline {
            download_id: id(&download_id)?,
            track_id: id(&track_id)?,
            source_id: id(&source_id)?,
            pinned,
        },
        operation,
    )
    .await
}

/// One bridge call for a bounded batch of distinct library tracks. Every
/// source comes from the local verified projection, never a client-supplied
/// Telegram message ID. Each row reports its own admission result: a full
/// queue must not turn earlier accepted jobs into a misleading batch failure.
#[derive(Debug, Clone)]
pub struct BatchDownloadRow {
    pub track_id: String,
    pub download: Option<Download>,
    pub error_code: Option<String>,
}

#[derive(Debug, Clone)]
pub struct BatchDownloadResult {
    pub rows: Vec<BatchDownloadRow>,
    pub accepted: u32,
}

fn select_download_source(track: &vault_domain::Track) -> Result<Uuid, &'static str> {
    let id = match track.preferred_source_id {
        Some(id) => id,
        None if track.sources.len() == 1 => *track.sources.keys().next().ok_or("NoSource")?,
        None if track.sources.is_empty() => return Err("NoSource"),
        None => return Err("AmbiguousSource"),
    };
    let source = track.sources.get(&id).ok_or("PreferredSourceMissing")?;
    if source.size_bytes == Some(0) {
        return Err("EmptySource");
    }
    Ok(source.source_id)
}

fn bulk_download_id(batch: Uuid, track_id: Uuid) -> Uuid {
    // Stable across retry/relaunch, unique within a batch and distinct from
    // a user-initiated single-track operation. The core deduplicates active
    // transfers and retains the original durable receipt on replay.
    Uuid::new_v5(&batch, track_id.as_bytes())
}

pub async fn download_many(
    session_id: String,
    batch_id: String,
    track_ids: Vec<String>,
    operation: &Operation,
) -> Result<BatchDownloadResult, BridgeError> {
    if track_ids.is_empty() || track_ids.len() > 64 {
        return Err(ApiError::new(ErrorCode::InvalidInput).into());
    }
    let session = id(&session_id)?;
    let batch_id = id(&batch_id)?;
    let mut seen = BTreeSet::new();
    let mut ids = Vec::new();
    // Check all IDs before any work is committed. Duplicate occurrences of
    // one track require only one media download.
    for text in track_ids {
        let track = id(&text)?;
        if seen.insert(track) {
            ids.push(track);
        }
    }
    let runtime = runtime().await?;
    let tracks = runtime
        .backend
        .local_reader(session)
        .await?
        .tracks_by_ids(ids.clone())
        .await
        .map_err(ApiError::from)?;
    if tracks.len() != ids.len() {
        return Err(ApiError::new(ErrorCode::Internal).into());
    }
    let mut rows = Vec::with_capacity(ids.len());
    let mut accepted = 0;
    for (track_id, track) in ids.into_iter().zip(tracks) {
        let result = match track {
            None => Err("MissingTrack".to_string()),
            Some(track) => match select_download_source(&track) {
                Err(code) => Err(code.to_string()),
                Ok(source_id) => {
                    let download_id = bulk_download_id(batch_id, track_id);
                    match runtime
                        .backend
                        .service_request(
                            session,
                            VaultRequest::DownloadForOffline {
                                download_id,
                                track_id,
                                source_id,
                                pinned: true,
                            },
                            &operation.token,
                        )
                        .await
                    {
                        Ok(VaultResponse::Download(info)) => Ok(Download::from(info)),
                        Ok(_) => Err("Internal".to_string()),
                        Err(error) => Err(format!("{:?}", error.code)),
                    }
                }
            },
        };
        let (download, error_code) = match result {
            Ok(info) => {
                accepted += 1;
                (Some(info), None)
            }
            Err(code) => (None, Some(code)),
        };
        rows.push(BatchDownloadRow {
            track_id: track_id.to_string(),
            download,
            error_code,
        });
        if operation.token.is_cancelled() {
            // Accepted tasks remain durable; do not submit further work after
            // a cancelled caller while attempting to mimic all-or-nothing.
            break;
        }
    }
    Ok(BatchDownloadResult { rows, accepted })
}

#[cfg(test)]
mod bulk_tests {
    use super::*;
    use std::collections::BTreeMap;
    use vault_domain::{ChatId, MessageId, Metadata, Source, Track};

    fn track(preferred: Option<Uuid>, count: usize) -> Track {
        let mut sources = BTreeMap::new();
        for i in 0..count {
            let id = Uuid::new_v4();
            sources.insert(
                id,
                Source {
                    source_id: id,
                    chat_id: ChatId::new(-100).unwrap(),
                    message_id: MessageId::new((i + 1) as i64).unwrap(),
                    sha256: None,
                    size_bytes: Some(1024),
                },
            );
        }
        Track {
            track_id: Uuid::new_v4(),
            metadata: Metadata::default(),
            sources,
            preferred_source_id: preferred,
            updated_order: MessageId::new(1).unwrap(),
        }
    }

    #[test]
    fn bulk_source_requires_unambiguous_local_projection() {
        assert_eq!(select_download_source(&track(None, 0)), Err("NoSource"));
        assert_eq!(
            select_download_source(&track(None, 2)),
            Err("AmbiguousSource")
        );
        let single = track(None, 1);
        assert_eq!(
            select_download_source(&single),
            Ok(*single.sources.keys().next().unwrap())
        );
        let preferred = *single.sources.keys().next().unwrap();
        assert_eq!(
            select_download_source(&track(Some(preferred), 1)),
            Err("PreferredSourceMissing")
        );
    }

    #[test]
    fn batch_operation_ids_are_stable_and_distinct_per_track() {
        let batch = Uuid::new_v4();
        let a = Uuid::new_v4();
        let b = Uuid::new_v4();
        assert_eq!(bulk_download_id(batch, a), bulk_download_id(batch, a));
        assert_ne!(bulk_download_id(batch, a), bulk_download_id(batch, b));
        assert_ne!(
            bulk_download_id(batch, a),
            bulk_download_id(Uuid::new_v4(), a)
        );
    }
}
pub async fn status(
    session_id: String,
    download_id: String,
    track_id: String,
    source_id: String,
    operation: &Operation,
) -> Result<Download, BridgeError> {
    download_request(
        session_id,
        VaultRequest::GetDownloadStatus {
            download_id: id(&download_id)?,
            track_id: id(&track_id)?,
            source_id: id(&source_id)?,
        },
        operation,
    )
    .await
}
pub async fn cancel(
    session_id: String,
    download_id: String,
    operation: &Operation,
) -> Result<Download, BridgeError> {
    download_request(
        session_id,
        VaultRequest::CancelDownload {
            download_id: id(&download_id)?,
        },
        operation,
    )
    .await
}

/// Persist a manual offline transfer as Paused before cancelling its active
/// source token. Automatic playback cache warming is intentionally not paused.
pub async fn pause(
    session_id: String,
    download_id: String,
    operation: &Operation,
) -> Result<Download, BridgeError> {
    download_request(
        session_id,
        VaultRequest::PauseDownload {
            download_id: id(&download_id)?,
        },
        operation,
    )
    .await
}

/// Resume a paused manual transfer or retry a transient network failure.
/// The core drains the previous network task before admitting the next one.
pub async fn resume(
    session_id: String,
    download_id: String,
    operation: &Operation,
) -> Result<Download, BridgeError> {
    download_request(
        session_id,
        VaultRequest::ResumeDownload {
            download_id: id(&download_id)?,
        },
        operation,
    )
    .await
}
pub async fn pin(
    session_id: String,
    track_id: String,
    source_id: String,
    pinned: bool,
    operation: &Operation,
) -> Result<(), BridgeError> {
    match runtime()
        .await?
        .backend
        .service_request(
            id(&session_id)?,
            VaultRequest::PinCachedMedia {
                track_id: id(&track_id)?,
                source_id: id(&source_id)?,
                pinned,
            },
            &operation.token,
        )
        .await?
    {
        VaultResponse::CachePinned => Ok(()),
        _ => Err(ApiError::new(ErrorCode::Internal).into()),
    }
}
#[derive(Debug, Clone)]
pub struct Cache {
    pub entries: u64,
    pub pinned_entries: u64,
    pub partial_entries: u64,
    pub partial_bytes: u64,
    pub reserved_bytes: u64,
    pub used_bytes: u64,
    pub quota_bytes: u64,
}
impl From<vault_media::CacheStats> for Cache {
    fn from(c: vault_media::CacheStats) -> Self {
        Self {
            entries: c.entries as u64,
            pinned_entries: c.pinned_entries as u64,
            partial_entries: c.partial_entries as u64,
            partial_bytes: c.partial_bytes,
            reserved_bytes: c.reserved_bytes,
            used_bytes: c.used_bytes,
            quota_bytes: c.quota_bytes,
        }
    }
}
/// None reads stats; Some changes the quota through the backend cache manager.
pub async fn cache(
    session_id: String,
    quota_bytes: Option<u64>,
    operation: &Operation,
) -> Result<Cache, BridgeError> {
    let request = quota_bytes.map_or(VaultRequest::GetCacheStats, |bytes| {
        VaultRequest::SetCacheQuota { bytes }
    });
    match runtime()
        .await?
        .backend
        .service_request(id(&session_id)?, request, &operation.token)
        .await?
    {
        VaultResponse::CacheStats(c) => Ok(c.into()),
        _ => Err(ApiError::new(ErrorCode::Internal).into()),
    }
}
/// Removes only unpinned data; active leases remain protected by Rust.
pub async fn clear_unpinned(session_id: String, operation: &Operation) -> Result<u64, BridgeError> {
    match runtime()
        .await?
        .backend
        .service_request(
            id(&session_id)?,
            VaultRequest::ClearLocalCache,
            &operation.token,
        )
        .await?
    {
        VaultResponse::CacheCleared { bytes_removed } => Ok(bytes_removed),
        _ => Err(ApiError::new(ErrorCode::Internal).into()),
    }
}
