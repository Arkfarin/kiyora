use super::*;
use std::{collections::BTreeMap, path::Path};

#[derive(Debug, Clone, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct StorageUsage {
    pub context: Context,
    /// Sum of regular-file lengths in this profile; filesystem compression,
    /// sparse allocation and OS secure storage are outside this measurement.
    pub profile_bytes: u64,
    pub verified_cache: vault_media::CacheStats,
    pub cache_directory_bytes: u64,
    pub tdlib_files_bytes: u64,
    pub tdlib_database_bytes: u64,
    pub projection_bytes: u64,
    pub staged_import_bytes: u64,
    pub staged_import_limit_bytes: u64,
    pub other_profile_bytes: u64,
    pub telegram: Option<vault_telegram::TdStorageStats>,
}

fn usage(path: &Path, depth: usize) -> Result<u64, ApiError> {
    if depth > 32 {
        return Err(ApiError::new(ErrorCode::Integrity));
    }
    let metadata = match std::fs::symlink_metadata(path) {
        Ok(value) => value,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(0),
        Err(error) => return Err(error.into()),
    };
    // Never follow a link outside the owned profile during accounting.
    if metadata.file_type().is_symlink() {
        return Ok(0);
    }
    if metadata.is_file() {
        return Ok(metadata.len());
    }
    if !metadata.is_dir() {
        return Ok(0);
    }
    let mut bytes = 0_u64;
    for entry in std::fs::read_dir(path)? {
        bytes = bytes
            .checked_add(usage(&entry?.path(), depth + 1)?)
            .ok_or_else(|| ApiError::new(ErrorCode::Integrity))?;
    }
    Ok(bytes)
}

impl Backend {
    /// Query the local projection and complete cache index under one profile
    /// lease. Partial transfers never enter the complete cache index.
    pub async fn filtered_library(
        &self,
        session_id: Uuid,
        query: Option<String>,
        downloaded_only: bool,
        sort: vault_db::TrackSort,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<vault_domain::Track>, ApiError> {
        let (reader, cache) = {
            let guard = self.session.lock().await;
            let session = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(session, session_id)?;
            let reader = session
                .service
                .as_ref()
                .map(VaultService::reader)
                .or_else(|| session.reader.clone())
                .ok_or_else(|| {
                    ApiError::new(if session.repair_required {
                        ErrorCode::DatabaseCorrupt
                    } else {
                        ErrorCode::NoVault
                    })
                })?;
            (reader, session.cache.clone())
        };
        let keys = if downloaded_only {
            Some(
                tokio::task::spawn_blocking(move || cache.complete_keys())
                    .await
                    .map_err(|_| ApiError::new(ErrorCode::Internal))??,
            )
        } else {
            None
        };
        let tracks = reader
            .filtered_library(query, keys, sort, offset, limit)
            .await?;
        // The reader owns a connection lease, so profile switches can
        // proceed during SQL. Reject a result produced for a detached profile.
        let guard = self.session.lock().await;
        let active = guard
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(active, session_id)?;
        Ok(tracks)
    }
    /// Rehydrate transfers after a WebView reload without starting any downloads.
    pub async fn downloads(&self, session_id: Uuid) -> Result<Vec<DownloadInfo>, ApiError> {
        self.read_storage_snapshot(
            session_id,
            |session| session.service.clone(),
            |service| service.downloads(),
        )
        .await
    }
    pub async fn cached_media(
        &self,
        session_id: Uuid,
    ) -> Result<Vec<vault_media::CacheEntry>, ApiError> {
        self.read_storage_snapshot(
            session_id,
            |session| Some(session.cache.clone()),
            |cache| Ok(cache.entries()?),
        )
        .await
    }

    /// Clone only the profile-owned handle under the session lock. The cache
    /// and download indexes have synchronous locks of their own; waiting for
    /// them or cloning their contents must not block playback or a profile switch.
    async fn read_storage_snapshot<H: Send + 'static, T: Send + 'static>(
        &self,
        session_id: Uuid,
        select: impl FnOnce(&Session) -> Option<H>,
        read: impl FnOnce(H) -> Result<Vec<T>, ApiError> + Send + 'static,
    ) -> Result<Vec<T>, ApiError> {
        let handle = {
            let guard = self.session.lock().await;
            let session = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(session, session_id)?;
            select(session)
        };
        // A profile without a service has no transfers; avoid scheduling work.
        let Some(handle) = handle else {
            return Ok(Vec::new());
        };
        let result = tokio::task::spawn_blocking(move || read(handle))
            .await
            .map_err(|_| ApiError::new(ErrorCode::Internal))?;
        let guard = self.session.lock().await;
        let session = guard
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(session, session_id)?;
        result
    }
    pub async fn storage_usage(
        &self,
        session_id: Uuid,
        cancel: &CancellationToken,
    ) -> Result<StorageUsage, ApiError> {
        let (context, directory, cache, transport) = {
            let guard = self.session.lock().await;
            let session = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(session, session_id)?;
            (
                session.context.clone(),
                session.lease.directory().to_owned(),
                session.cache.clone(),
                session
                    .native
                    .as_ref()
                    .map(|native| native.transport.clone()),
            )
        };
        let verified_cache = cache.stats()?;
        let sizes = tokio::task::spawn_blocking(move || {
            let mut sizes = BTreeMap::new();
            for entry in std::fs::read_dir(directory)? {
                let entry = entry?;
                sizes.insert(
                    entry.file_name().to_string_lossy().into_owned(),
                    usage(&entry.path(), 0)?,
                );
            }
            Ok::<_, ApiError>(sizes)
        })
        .await
        .map_err(|_| ApiError::new(ErrorCode::Internal))??;
        let profile_bytes = sizes
            .values()
            .try_fold(0_u64, |a, b| a.checked_add(*b))
            .ok_or_else(|| ApiError::new(ErrorCode::Integrity))?;
        let size = |name: &str| sizes.get(name).copied().unwrap_or_default();
        let projection_bytes =
            size("vault.sqlite") + size("vault.sqlite-wal") + size("vault.sqlite-shm");
        let cache_directory_bytes = size("cache");
        let tdlib_files_bytes = size("files");
        let tdlib_database_bytes = size("tdlib");
        let staged_import_bytes = size("vault.sqlite.imports");
        let other_profile_bytes = profile_bytes
            - projection_bytes
            - cache_directory_bytes
            - tdlib_files_bytes
            - tdlib_database_bytes
            - staged_import_bytes;
        let telegram = match transport {
            Some(transport) => Some(transport.storage_stats(cancel).await?),
            None => None,
        };
        Ok(StorageUsage {
            context,
            profile_bytes,
            verified_cache,
            cache_directory_bytes,
            tdlib_files_bytes,
            tdlib_database_bytes,
            projection_bytes,
            staged_import_bytes,
            staged_import_limit_bytes: vault_media::MAX_IMPORT_BYTES,
            other_profile_bytes,
            telegram,
        })
    }

    /// Explicit local cleanup, independent of remote GC and the pinned cache.
    pub async fn trim_telegram_storage(
        &self,
        session_id: Uuid,
        target_bytes: u64,
        cancel: &CancellationToken,
    ) -> Result<StorageUsage, ApiError> {
        let transport = {
            let guard = self.session.lock().await;
            let session = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(session, session_id)?;
            session
                .native
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::AuthRequired))?
                .transport
                .clone()
        };
        transport.trim_storage(target_bytes, cancel).await?;
        self.storage_usage(session_id, cancel).await
    }
}

#[cfg(test)]
#[allow(
    clippy::unwrap_used,
    reason = "temporary storage fixtures and synchronization assertions fail the test on error"
)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn storage_reads_leave_session_available_while_blocking_worker_is_busy() {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .max_blocking_threads(1)
            .build()
            .unwrap();
        runtime.block_on(async {
            let root = tempfile::tempdir().unwrap();
            let backend = Backend::new(ProfileStore::at(root.path()).unwrap(), "missing-tdjson.so");
            let profile = backend.create_profile("Cache".into()).unwrap();
            let session_id = backend
                .switch_profile(profile.profile_id)
                .await
                .unwrap()
                .context
                .session_id;
            let source = root.path().join("audio");
            std::fs::write(&source, b"abc").unwrap();
            let cache = backend.session.lock().await.as_ref().unwrap().cache.clone();
            let entry = cache
                .insert(
                    "track/source".into(),
                    &source,
                    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
                    true,
                )
                .unwrap()
                .entry
                .clone();
            let binding = Binding {
                vault_id: Uuid::new_v4(),
                owner_id: vault_domain::UserId::new(42).unwrap(),
                chat_id: vault_domain::ChatId::new(-100).unwrap(),
            };
            let server = vault_testkit::FakeServer::new(binding.chat_id, binding.owner_id);
            let context = backend.context().await.unwrap();
            let service = VaultService::start(
                SyncEngine::new(
                    server.client().unwrap(),
                    Database::memory(binding).unwrap(),
                    "fixture".into(),
                ),
                context,
                EventBus::default(),
            );
            let (started_tx, started_rx) = tokio::sync::oneshot::channel();
            let (release_tx, release_rx) = std::sync::mpsc::channel();
            let blocker = tokio::task::spawn_blocking(move || {
                started_tx.send(()).unwrap();
                release_rx.recv_timeout(Duration::from_secs(10)).unwrap();
            });
            started_rx.await.unwrap();
            let mut cached = Box::pin(backend.cached_media(session_id));
            tokio::select! {
                biased;
                _ = &mut cached => panic!("cache scan ran on async executor"),
                _ = std::future::ready(()) => {}
            }
            assert!(backend.downloads(session_id).await.unwrap().is_empty());
            backend.session.lock().await.as_mut().unwrap().service = Some(service);
            let mut downloads = Box::pin(backend.downloads(session_id));
            tokio::select! {
                biased;
                _ = &mut downloads => panic!("download snapshot ran on async executor"),
                _ = std::future::ready(()) => {}
            }
            let state =
                tokio::time::timeout(Duration::from_secs(3), backend.playback_state(session_id))
                    .await
                    .unwrap()
                    .unwrap();
            assert!(matches!(state, vault_media::PlaybackState::Idle));
            release_tx.send(()).unwrap();
            blocker.await.unwrap();
            assert_eq!(cached.await.unwrap(), vec![entry]);
            assert!(downloads.await.unwrap().is_empty());
            backend.shutdown().await.unwrap();
        });
    }

    #[tokio::test]
    async fn blocked_storage_snapshot_allows_playback_and_rejects_detached_profile() {
        let root = tempfile::tempdir().unwrap();
        let backend = Backend::new(ProfileStore::at(root.path()).unwrap(), "missing-tdjson.so");
        let first = backend.create_profile("First".into()).unwrap();
        let second = backend.create_profile("Second".into()).unwrap();
        let session_id = backend
            .switch_profile(first.profile_id)
            .await
            .unwrap()
            .context
            .session_id;
        let (started_tx, started_rx) = tokio::sync::oneshot::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let worker = backend.clone();
        let snapshot = tokio::spawn(async move {
            worker
                .read_storage_snapshot(
                    session_id,
                    |session| Some(session.cache.clone()),
                    move |cache| {
                        started_tx.send(()).unwrap();
                        release_rx.recv_timeout(Duration::from_secs(10)).unwrap();
                        Ok(cache.entries()?)
                    },
                )
                .await
        });
        tokio::time::timeout(Duration::from_secs(3), started_rx)
            .await
            .unwrap()
            .unwrap();
        let state =
            tokio::time::timeout(Duration::from_secs(3), backend.playback_state(session_id))
                .await
                .unwrap()
                .unwrap();
        assert!(matches!(state, vault_media::PlaybackState::Idle));
        assert!(!snapshot.is_finished());
        let next = tokio::time::timeout(
            Duration::from_secs(3),
            backend.switch_profile(second.profile_id),
        )
        .await
        .unwrap()
        .unwrap();
        assert_ne!(next.context.session_id, session_id);
        release_tx.send(()).unwrap();
        assert_eq!(
            snapshot.await.unwrap().unwrap_err().code,
            ErrorCode::Conflict
        );
        assert!(
            backend
                .cached_media(next.context.session_id)
                .await
                .unwrap()
                .is_empty()
        );
        assert!(
            backend
                .downloads(next.context.session_id)
                .await
                .unwrap()
                .is_empty()
        );
        assert_eq!(
            backend.downloads(session_id).await.unwrap_err().code,
            ErrorCode::Conflict
        );
        backend.shutdown().await.unwrap();
    }

    #[test]
    fn accounting_includes_nested_files_but_never_follows_links()
    -> Result<(), Box<dyn std::error::Error>> {
        let root = tempfile::tempdir()?;
        let outside = tempfile::tempdir()?;
        std::fs::create_dir(root.path().join("files"))?;
        std::fs::write(root.path().join("files/audio"), [0_u8; 9])?;
        std::fs::write(outside.path().join("private"), [0_u8; 20])?;
        #[cfg(unix)]
        std::os::unix::fs::symlink(outside.path(), root.path().join("outside"))?;
        assert_eq!(super::usage(root.path(), 0)?, 9);
        Ok(())
    }
}
