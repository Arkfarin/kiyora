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
    if source.source_id != id || id.is_nil() {
        return Err("PreferredSourceMissing");
    }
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

const MAX_COLLECTION_TRACKS: usize = 100_000;
const MAX_BATCH_TRACKS: usize = 64;

/// Full local projection selection. The caller must keep the returned IDs
/// (not re-query by offset) and use one batch UUID for all chunks/retries.
#[derive(Debug, Clone)]
pub enum DownloadCollection {
    Playlist {
        playlist_id: String,
    },
    Catalog {
        album: Option<String>,
        artist: String,
    },
    Favorites {
        set_name: String,
    },
    Library {
        query: Option<String>,
        sort: super::TrackSort,
    },
}

#[derive(Debug, Clone)]
pub struct CollectionDownloadSelection {
    pub session_id: String,
    pub profile_id: String,
    pub vault_id: String,
    pub projection_cursor: String,
    pub occurrence_count: u32,
    pub track_ids: Vec<String>,
}

fn non_nil_id(value: &str) -> Result<Uuid, BridgeError> {
    let value = id(value)?;
    if value.is_nil() {
        return Err(ApiError::new(ErrorCode::InvalidInput).into());
    }
    Ok(value)
}

fn validate_collection(collection: &DownloadCollection) -> Result<(), BridgeError> {
    let valid = match collection {
        DownloadCollection::Playlist { playlist_id } => {
            non_nil_id(playlist_id)?;
            true
        }
        DownloadCollection::Catalog { album, artist } => {
            artist.len() <= 1024 && album.as_ref().is_none_or(|s| s.len() <= 1024)
        }
        DownloadCollection::Favorites { set_name } => {
            !set_name.is_empty() && set_name.len() <= 1024
        }
        DownloadCollection::Library { query, .. } => query.as_ref().is_none_or(|s| s.len() <= 1024),
    };
    if !valid {
        return Err(ApiError::new(ErrorCode::InvalidInput).into());
    }
    Ok(())
}

fn stable_ids(ids: Vec<Uuid>, limit: usize) -> Result<Vec<Uuid>, BridgeError> {
    if ids.len() > limit || ids.iter().any(Uuid::is_nil) {
        return Err(ApiError::new(ErrorCode::InvalidInput).into());
    }
    let mut seen = BTreeSet::new();
    Ok(ids.into_iter().filter(|id| seen.insert(*id)).collect())
}

fn check_cancel(operation: &Operation) -> Result<(), BridgeError> {
    if operation.token.is_cancelled() {
        Err(ApiError::new(ErrorCode::Cancelled).into())
    } else {
        Ok(())
    }
}

async fn selection_ids(
    reader: &vault_sync::ProjectionReader,
    collection: DownloadCollection,
) -> Result<Vec<Uuid>, BridgeError> {
    let ids = match collection {
        DownloadCollection::Playlist { playlist_id } => reader
            .playlist_track_ids(non_nil_id(&playlist_id)?)
            .await
            .map_err(ApiError::from)?
            .ok_or_else(|| ApiError::new(ErrorCode::Conflict))?,
        DownloadCollection::Catalog { album, artist } => reader
            .catalog_track_ids(album, artist)
            .await
            .map_err(ApiError::from)?,
        DownloadCollection::Favorites { set_name } => reader
            .favorite_track_ids(set_name)
            .await
            .map_err(ApiError::from)?,
        DownloadCollection::Library { query, sort } => {
            let sort = match sort {
                super::TrackSort::Existing => vault_db::TrackSort::Existing,
                super::TrackSort::Title => vault_db::TrackSort::Title,
                super::TrackSort::Artist => vault_db::TrackSort::Artist,
                super::TrackSort::Album => vault_db::TrackSort::Album,
            };
            reader
                .filtered_library_ids(query, None, sort)
                .await
                .map_err(ApiError::from)?
        }
    };
    Ok(ids)
}

/// Captures the whole membership once, including rows not loaded by Flutter.
/// A concurrent projection cursor change rejects the selection; local-only
/// favorite edits are captured by the membership statement itself. No writes.
/// Library means the search/sort context, not the cache-only view: that view's
/// verified complete-key snapshot is not exposed by the public backend API.
pub async fn download_collection_selection(
    session_id: String,
    collection: DownloadCollection,
    operation: &Operation,
) -> Result<CollectionDownloadSelection, BridgeError> {
    let session = non_nil_id(&session_id)?;
    validate_collection(&collection)?;
    check_cancel(operation)?;
    let runtime = runtime().await?;
    let context = runtime.backend.session_info(session).await?.context;
    let vault_id = context
        .vault_id
        .ok_or_else(|| ApiError::new(ErrorCode::NoVault))?;
    let reader = runtime.backend.local_reader(session).await?;
    if reader.binding().vault_id != vault_id {
        return Err(ApiError::new(ErrorCode::Conflict).into());
    }
    let before = reader.cursor().await.map_err(ApiError::from)?;
    check_cancel(operation)?;
    let ids = selection_ids(&reader, collection).await?;
    check_cancel(operation)?;
    let after = reader.cursor().await.map_err(ApiError::from)?;
    let current = runtime.backend.session_info(session).await?.context;
    if before != after
        || current.profile_id != context.profile_id
        || current.vault_id != Some(vault_id)
    {
        return Err(ApiError::new(ErrorCode::Conflict).into());
    }
    let occurrence_count = ids.len() as u32;
    let ids = stable_ids(ids, MAX_COLLECTION_TRACKS)?;
    check_cancel(operation)?;
    Ok(CollectionDownloadSelection {
        session_id: session.to_string(),
        profile_id: context.profile_id.to_string(),
        vault_id: vault_id.to_string(),
        projection_cursor: after.to_string(),
        occurrence_count,
        track_ids: ids.into_iter().map(|id| id.to_string()).collect(),
    })
}

// The attempted row may already have a durable receipt even when the reply
// is cancelled/lost. Retry with the same batch and track ID, never a new ID.
fn stop_after_error(code: &str) -> bool {
    !matches!(
        code,
        "MissingTrack"
            | "NoSource"
            | "AmbiguousSource"
            | "PreferredSourceMissing"
            | "EmptySource"
            | "MediaSourceMissing"
            | "MediaUnavailable"
            | "InvalidInput"
            | "Integrity"
    )
}

pub async fn download_many(
    session_id: String,
    batch_id: String,
    track_ids: Vec<String>,
    operation: &Operation,
) -> Result<BatchDownloadResult, BridgeError> {
    admit_batch(session_id, batch_id, track_ids, None, operation).await
}

/// Collection chunks carry the original selection's context, not just a
/// session string. A vault binding can change within a session. Reopening
/// a profile requires an explicit UI decision; never silently resume there.
pub async fn download_collection_batch(
    session_id: String,
    profile_id: String,
    vault_id: String,
    batch_id: String,
    track_ids: Vec<String>,
    operation: &Operation,
) -> Result<BatchDownloadResult, BridgeError> {
    let expected = (non_nil_id(&profile_id)?, non_nil_id(&vault_id)?);
    admit_batch(session_id, batch_id, track_ids, Some(expected), operation).await
}

async fn admit_batch(
    session_id: String,
    batch_id: String,
    track_ids: Vec<String>,
    expected: Option<(Uuid, Uuid)>,
    operation: &Operation,
) -> Result<BatchDownloadResult, BridgeError> {
    if track_ids.is_empty() || track_ids.len() > MAX_BATCH_TRACKS {
        return Err(ApiError::new(ErrorCode::InvalidInput).into());
    }
    let session = non_nil_id(&session_id)?;
    let batch_id = non_nil_id(&batch_id)?;
    let ids = stable_ids(
        track_ids
            .iter()
            .map(|text| non_nil_id(text))
            .collect::<Result<Vec<_>, _>>()?,
        MAX_BATCH_TRACKS,
    )?;
    check_cancel(operation)?;
    let runtime = runtime().await?;
    let context = runtime.backend.session_info(session).await?.context;
    if expected.is_some_and(|(profile, vault)| {
        context.profile_id != profile || context.vault_id != Some(vault)
    }) {
        return Err(ApiError::diagnostic(
            ErrorCode::Conflict,
            "collection profile or vault changed",
        )
        .into());
    }
    let reader = runtime.backend.local_reader(session).await?;
    if Some(reader.binding().vault_id) != context.vault_id {
        return Err(ApiError::new(ErrorCode::Conflict).into());
    }
    let tracks = reader
        .tracks_by_ids(ids.clone())
        .await
        .map_err(ApiError::from)?;
    if tracks.len() != ids.len()
        || tracks
            .iter()
            .zip(&ids)
            .any(|(track, id)| track.as_ref().is_some_and(|t| t.track_id != *id))
    {
        return Err(ApiError::new(ErrorCode::Internal).into());
    }
    let backend = &runtime.backend;
    let context = &context;
    Ok(
        collect_admissions(ids, tracks, operation, |track_id, track| async move {
            // A detached reader may finish successfully; fence each admission
            // against the current session/profile/vault before touching service.
            let current = backend.session_info(session).await;
            if !current.is_ok_and(|info| {
                info.context.profile_id == context.profile_id
                    && info.context.vault_id == context.vault_id
            }) {
                return Err("ProfileChanged".into());
            }
            if operation.token.is_cancelled() {
                return Err("Cancelled".into());
            }
            let result = match track {
                None => Err("MissingTrack".to_string()),
                Some(track) => match select_download_source(&track) {
                    Err(code) => Err(code.to_string()),
                    Ok(source_id) => {
                        let download_id = bulk_download_id(batch_id, track_id);
                        match backend
                            .service_request_with_expected_context(
                                session,
                                VaultRequest::DownloadForOffline {
                                    download_id,
                                    track_id,
                                    source_id,
                                    pinned: true,
                                },
                                &operation.token,
                                expected,
                            )
                            .await
                        {
                            Ok(VaultResponse::Download(info))
                                if info.download_id == download_id && info.track_id == track_id =>
                            {
                                Ok(Download::from(info))
                            }
                            Ok(_) => Err("Internal".to_string()),
                            Err(error) => Err(format!("{:?}", error.code)),
                        }
                    }
                },
            };
            if backend.session_info(session).await.is_ok_and(|info| {
                info.context.profile_id == context.profile_id
                    && info.context.vault_id == context.vault_id
            }) {
                result
            } else {
                // A request could have committed before detachment. Do not mark
                // it rejected or automatically retry under a different binding.
                Err("ProfileChanged".into())
            }
        })
        .await,
    )
}

/// Bounded admission pipeline. A stop/error retains every prior receipt,
/// including the ambiguous attempted row; the suffix is not attempted.
async fn collect_admissions<F, Fut>(
    ids: Vec<Uuid>,
    tracks: Vec<Option<vault_domain::Track>>,
    operation: &Operation,
    mut admit: F,
) -> BatchDownloadResult
where
    F: FnMut(Uuid, Option<vault_domain::Track>) -> Fut,
    Fut: std::future::Future<Output = Result<Download, String>>,
{
    let mut rows = Vec::with_capacity(ids.len());
    let mut accepted = 0;
    for (track_id, track) in ids.into_iter().zip(tracks) {
        if operation.token.is_cancelled() {
            break;
        }
        let result = admit(track_id, track).await;
        let (download, error_code) = match result {
            Ok(info) => {
                accepted += 1;
                (Some(info), None)
            }
            Err(code) => (None, Some(code)),
        };
        let stop = error_code.as_deref().is_some_and(stop_after_error);
        rows.push(BatchDownloadRow {
            track_id: track_id.to_string(),
            download,
            error_code,
        });
        // Never hammer a saturated queue. An omitted suffix was not attempted.
        // The last error may be ambiguous; use the same batch ID to retry it.
        if stop || operation.token.is_cancelled() {
            break;
        }
    }
    BatchDownloadResult { rows, accepted }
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
    fn selection_limits_validate_before_dedup_and_preserve_first_occurrence() {
        let a = Uuid::from_u128(1);
        let b = Uuid::from_u128(2);
        assert_eq!(
            stable_ids(vec![b, a, b, a], MAX_COLLECTION_TRACKS).unwrap(),
            vec![b, a]
        );
        assert_eq!(
            stable_ids(vec![a; MAX_COLLECTION_TRACKS], MAX_COLLECTION_TRACKS).unwrap(),
            vec![a]
        );
        assert!(stable_ids(vec![a; MAX_COLLECTION_TRACKS + 1], MAX_COLLECTION_TRACKS).is_err());
        assert!(stable_ids(vec![a, Uuid::nil()], MAX_COLLECTION_TRACKS).is_err());
        assert!(non_nil_id(&Uuid::nil().to_string()).is_err());
        assert!(non_nil_id("invalid").is_err());
        assert!(
            validate_collection(&DownloadCollection::Favorites {
                set_name: String::new()
            })
            .is_err()
        );
        assert!(
            validate_collection(&DownloadCollection::Catalog {
                album: Some("a".repeat(1025)),
                artist: "a".into()
            })
            .is_err()
        );
        assert!(
            validate_collection(&DownloadCollection::Library {
                query: Some("я".repeat(513)),
                sort: super::super::TrackSort::Title
            })
            .is_err()
        );
    }

    #[tokio::test]
    async fn complete_collection_selection_uses_real_projection_and_stable_membership() {
        use vault_domain::{Action, Event, UserId};
        use vault_protocol::Record;
        let binding = vault_db::Binding {
            vault_id: Uuid::new_v4(),
            owner_id: UserId::new(42).unwrap(),
            chat_id: ChatId::new(-100).unwrap(),
        };
        let mut db = vault_db::Database::memory(binding).unwrap();
        let playlist = Uuid::new_v4();
        let mut index = 10;
        let mut apply = |entity_id, action| {
            index += 1;
            db.apply_record(
                MessageId::new(index).unwrap(),
                &Record::Event(Box::new(Event {
                    vault_id: binding.vault_id,
                    op_id: Uuid::new_v4(),
                    device_id: "collection-test".into(),
                    base_generation: 0,
                    entity_id,
                    action,
                })),
            )
            .unwrap();
        };
        apply(
            playlist,
            Action::PlaylistCreate {
                title: "Large".into(),
            },
        );
        let mut tail = None;
        let mut expected = vec![];
        // >64 distinct IDs and >500 playlist occurrences, with deterministic
        // order and duplicate occurrences spanning the old page boundaries.
        for i in 1..=70 {
            let track_id = Uuid::from_u128(i);
            expected.push(track_id);
            apply(
                track_id,
                Action::TrackRegister {
                    metadata: Metadata {
                        title: format!("Трек {i:03}"),
                        performer: "Artist".into(),
                        album: "Album".into(),
                        ..Default::default()
                    },
                    source: Source {
                        source_id: Uuid::new_v4(),
                        chat_id: binding.chat_id,
                        message_id: MessageId::new(i as i64).unwrap(),
                        sha256: None,
                        size_bytes: Some(1024),
                    },
                },
            );
            apply(
                track_id,
                Action::FavoriteSet {
                    set_name: "liked".into(),
                    value: true,
                },
            );
            for _ in 0..8 {
                let entry_id = Uuid::new_v4();
                apply(
                    playlist,
                    Action::PlaylistTrackAdd {
                        track_id,
                        entry_id,
                        after_entry_id: tail,
                    },
                );
                tail = Some(entry_id);
            }
        }
        let reader = vault_sync::ProjectionReader::new(db);
        let raw = selection_ids(
            &reader,
            DownloadCollection::Playlist {
                playlist_id: playlist.to_string(),
            },
        )
        .await
        .unwrap();
        assert_eq!(raw.len(), 560);
        assert_eq!(stable_ids(raw, MAX_COLLECTION_TRACKS).unwrap(), expected);
        for context in [
            DownloadCollection::Catalog {
                album: Some("Album".into()),
                artist: "Artist".into(),
            },
            DownloadCollection::Catalog {
                album: None,
                artist: "Artist".into(),
            },
            DownloadCollection::Favorites {
                set_name: "liked".into(),
            },
            DownloadCollection::Library {
                query: Some("трек".into()),
                sort: super::super::TrackSort::Title,
            },
        ] {
            assert_eq!(selection_ids(&reader, context).await.unwrap(), expected);
        }
        assert!(
            selection_ids(
                &reader,
                DownloadCollection::Playlist {
                    playlist_id: Uuid::new_v4().to_string()
                }
            )
            .await
            .is_err()
        );
        assert!(
            selection_ids(
                &reader,
                DownloadCollection::Favorites {
                    set_name: "empty".into()
                }
            )
            .await
            .unwrap()
            .is_empty()
        );
    }

    fn receipt(batch: Uuid, track: Uuid) -> Download {
        Download {
            id: bulk_download_id(batch, track).to_string(),
            track_id: track.to_string(),
            state: Availability::Queued,
            bytes_downloaded: 0,
            total_bytes: None,
            pinned: true,
        }
    }

    #[tokio::test]
    async fn partial_admission_stops_at_backpressure_and_replays_same_ids() {
        let batch = Uuid::new_v4();
        let ids: Vec<_> = (1..=6).map(Uuid::from_u128).collect();
        let operation = Operation::new();
        let mut attempted = vec![];
        let result = collect_admissions(ids.clone(), vec![None; ids.len()], &operation, |id, _| {
            attempted.push(id);
            std::future::ready(match id.as_u128() {
                2 => Err("AmbiguousSource".into()),
                4 => Err("Backpressure".into()),
                _ => Ok(receipt(batch, id)),
            })
        })
        .await;
        assert_eq!(attempted, ids[..4]);
        assert_eq!(result.accepted, 2);
        assert_eq!(result.rows.len(), 4);
        assert_eq!(
            result.rows[1].error_code.as_deref(),
            Some("AmbiguousSource")
        );
        assert_eq!(result.rows[3].error_code.as_deref(), Some("Backpressure"));
        let retry = collect_admissions(ids[3..].to_vec(), vec![None; 3], &operation, |id, _| {
            std::future::ready(Ok(receipt(batch, id)))
        })
        .await;
        assert_eq!(retry.accepted, 3);
        assert_eq!(
            retry.rows[0].download.as_ref().unwrap().id,
            bulk_download_id(batch, ids[3]).to_string()
        );
    }

    #[tokio::test]
    async fn cancellation_and_profile_change_preserve_prefix_without_more_submissions() {
        let ids: Vec<_> = (1..=4).map(Uuid::from_u128).collect();
        let batch = Uuid::new_v4();
        for failure in ["ProfileChanged", "Cancelled", "Timeout"] {
            let operation = Operation::new();
            let result = collect_admissions(ids.clone(), vec![None; 4], &operation, |id, _| {
                if id == ids[1] {
                    if failure == "Cancelled" {
                        operation.cancel();
                    }
                    std::future::ready(Err(failure.into()))
                } else {
                    std::future::ready(Ok(receipt(batch, id)))
                }
            })
            .await;
            assert_eq!(result.accepted, 1);
            assert_eq!(result.rows.len(), 2);
            assert_eq!(result.rows[1].error_code.as_deref(), Some(failure));
        }
        let operation = Operation::new();
        operation.cancel();
        let result = collect_admissions(ids, vec![None; 4], &operation, |_, _| {
            panic!("cancelled operation must not submit");
            #[allow(unreachable_code)]
            std::future::ready(Err("unreachable".into()))
        })
        .await;
        assert!(result.rows.is_empty());
        assert_eq!(result.accepted, 0);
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
