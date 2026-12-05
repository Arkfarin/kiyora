use super::*;
#[derive(Debug, Clone, Serialize, Deserialize, schemars::JsonSchema)]
pub struct ArtworkData {
    pub mime_type: String,
    pub sha256: String,
    pub bytes: Vec<u8>,
}
#[derive(Debug, Clone, Serialize, Deserialize, schemars::JsonSchema)]
pub struct ArtworkFile {
    pub path: String,
    pub digest: String,
    pub mime_type: String,
    pub side: u32,
}

fn artwork_file_result(
    path: std::path::PathBuf,
    digest: String,
    mime_type: String,
    side: u32,
) -> Result<ArtworkFile, ApiError> {
    let path = path
        .into_os_string()
        .into_string()
        .map_err(|_| ApiError::new(ErrorCode::InvalidInput))?;
    Ok(ArtworkFile {
        path,
        digest,
        mime_type,
        side,
    })
}

impl Backend {
    /// Return a stable, profile-scoped thumbnail path. The original cover is
    /// decoded at most on a cache miss and its bytes never cross the bridge.
    pub async fn artwork_file(
        &self,
        session_id: Uuid,
        track_id: Uuid,
        side: u32,
        cancel: &CancellationToken,
    ) -> Result<Option<ArtworkFile>, ApiError> {
        if ![64, 128, 256, 512, 1024].contains(&side) {
            return Err(ApiError::new(ErrorCode::InvalidInput));
        }
        let reader = self.local_reader(session_id).await?;
        let track = reader
            .track(track_id)
            .await?
            .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?;
        let Some(artwork) = track.metadata.artwork else {
            return Ok(None);
        };
        let digest = artwork.sha256;
        let root = {
            let guard = self.session.lock().await;
            let session = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(session, session_id)?;
            session
                .lease
                .directory()
                .join("artwork-thumbnails")
                .join("v1")
        };
        let lookup_root = root.clone();
        let lookup_digest = digest.clone();
        let hit = tokio::task::spawn_blocking(move || {
            thumbnail_disk::cached(&lookup_root, &lookup_digest, side)
        })
        .await
        .map_err(|_| ApiError::new(ErrorCode::Internal))??;
        if cancel.is_cancelled() {
            return Err(ApiError::new(ErrorCode::Cancelled));
        }
        if let Some((path, mime_type)) = hit {
            // Cache reads are asynchronous; reject the result if the profile
            // changed while the disk worker was locating the file.
            let guard = self.session.lock().await;
            let session = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(session, session_id)?;
            return artwork_file_result(path, digest, mime_type, side).map(Some);
        }
        let Some(original) = self.artwork(session_id, track_id, cancel).await? else {
            return Ok(None);
        };
        if original.sha256 != digest {
            return Err(ApiError::new(ErrorCode::Conflict));
        }
        static THUMBNAIL_JOBS: std::sync::OnceLock<Arc<tokio::sync::Semaphore>> =
            std::sync::OnceLock::new();
        let semaphore = THUMBNAIL_JOBS
            .get_or_init(|| Arc::new(tokio::sync::Semaphore::new(2)))
            .clone();
        let permit = tokio::select! {
            permit = semaphore.acquire_owned() => permit.map_err(|_| ApiError::new(ErrorCode::Closed))?,
            _ = cancel.cancelled() => return Err(ApiError::new(ErrorCode::Cancelled)),
        };
        let token = cancel.clone();
        let thumbnail_digest = digest.clone();
        let (path, mime_type) = tokio::task::spawn_blocking(move || {
            let _permit = permit;
            if token.is_cancelled() {
                return Err(ApiError::new(ErrorCode::Cancelled));
            }
            // Image resizing and fsync are performed entirely off Tokio's
            // reactor and outside the playback/session mutex.
            let (bytes, mime) =
                vault_media::ui_artwork_thumbnail(&original.bytes, side).map_err(ApiError::from)?;
            if token.is_cancelled() {
                return Err(ApiError::new(ErrorCode::Cancelled));
            }
            let path = thumbnail_disk::store(&root, &thumbnail_digest, side, &bytes, mime)?;
            Ok::<_, ApiError>((path, mime.to_string()))
        })
        .await
        .map_err(|_| ApiError::new(ErrorCode::Internal))??;
        if cancel.is_cancelled() {
            return Err(ApiError::new(ErrorCode::Cancelled));
        }
        {
            let guard = self.session.lock().await;
            let session = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(session, session_id)?;
        }
        artwork_file_result(path, digest, mime_type, side).map(Some)
    }
    pub async fn artwork(
        &self,
        session_id: Uuid,
        track_id: Uuid,
        cancel: &CancellationToken,
    ) -> Result<Option<ArtworkData>, ApiError> {
        let reader = self.local_reader(session_id).await?;
        let track = reader
            .track(track_id)
            .await?
            .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?;
        self.load_artwork(
            session_id,
            reader.binding().chat_id,
            track.metadata.artwork.clone(),
            cancel,
        )
        .await
    }
    pub async fn playlist_artwork(
        &self,
        session_id: Uuid,
        playlist_id: Uuid,
        cancel: &CancellationToken,
    ) -> Result<Option<ArtworkData>, ApiError> {
        let reader = self.local_reader(session_id).await?;
        let playlist = reader
            .playlist_detail(playlist_id, 0, 1)
            .await?
            .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?;
        self.load_artwork(
            session_id,
            reader.binding().chat_id,
            playlist.playlist.artwork,
            cancel,
        )
        .await
    }
    pub(super) async fn load_artwork(
        &self,
        session_id: Uuid,
        chat_id: vault_domain::ChatId,
        artwork: Option<vault_domain::Artwork>,
        cancel: &CancellationToken,
    ) -> Result<Option<ArtworkData>, ApiError> {
        let Some(artwork) = artwork else {
            return Ok(None);
        };
        let (cache, transport, owner) = {
            let guard = self.session.lock().await;
            let s = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(s, session_id)?;
            (
                s.cache.clone(),
                s.native
                    .as_ref()
                    .filter(|n| n.activated)
                    .map(|n| (n.transport.clone(), n.cancel.clone())),
                s.lease.profile().owner_id,
            )
        };
        let key = format!("artwork:{}", artwork.sha256);
        let cache_copy = cache.clone();
        let lookup = key.clone();
        let local = tokio::task::spawn_blocking(move || cache_copy.acquire(&lookup))
            .await
            .map_err(|_| ApiError::new(ErrorCode::Internal))??;
        let lease = match local {
            Some(lease) => lease,
            None => {
                let source = artwork
                    .source
                    .as_ref()
                    .ok_or_else(|| ApiError::new(ErrorCode::MediaSourceMissing))?;
                if source.chat_id != chat_id {
                    return Err(ApiError::new(ErrorCode::Integrity));
                }
                let (transport, lifetime) =
                    transport.ok_or_else(|| ApiError::new(ErrorCode::MediaUnavailable))?;
                let transfer = async {
                    transport
                        .verify_channel(
                            source.chat_id,
                            owner.ok_or_else(|| ApiError::new(ErrorCode::AuthRequired))?,
                            cancel,
                        )
                        .await?;
                    let file = transport
                        .message(source.chat_id, source.message_id, cancel)
                        .await?
                        .and_then(|m| m.file)
                        .ok_or_else(|| ApiError::new(ErrorCode::MediaSourceMissing))?;
                    if file.size <= 0
                        || file.size > vault_media::MAX_ARTWORK_BYTES as i64
                        || source.size_bytes.is_some_and(|n| n != file.size as u64)
                    {
                        return Err(ApiError::new(ErrorCode::Integrity));
                    }
                    vault_media::download_to_cache(
                        &transport,
                        &file,
                        &cache,
                        vault_media::DownloadOptions {
                            cache_key: key,
                            expected_sha256: Some(artwork.sha256.clone()),
                            pinned: false,
                        },
                        cancel,
                        &|_, _| {},
                    )
                    .await
                    .map_err(ApiError::from)
                };
                tokio::select! {_=lifetime.cancelled()=>return Err(ApiError::new(ErrorCode::Cancelled)),result=transfer=>result?}
            }
        };
        let token = cancel.clone();
        tokio::task::spawn_blocking(move || {
            use std::io::Read;
            if token.is_cancelled() {
                return Err(ApiError::new(ErrorCode::Cancelled));
            }
            let mut bytes = Vec::new();
            std::fs::File::open(&lease.path)?
                .take(vault_media::MAX_ARTWORK_BYTES as u64 + 1)
                .read_to_end(&mut bytes)?;
            if bytes.len() > vault_media::MAX_ARTWORK_BYTES
                || vault_snapshot::digest(&bytes) != artwork.sha256
            {
                return Err(ApiError::new(ErrorCode::Integrity));
            }
            Ok(Some(ArtworkData {
                mime_type: artwork.mime_type,
                sha256: artwork.sha256,
                bytes,
            }))
        })
        .await
        .map_err(|_| ApiError::new(ErrorCode::Internal))?
    }
}
