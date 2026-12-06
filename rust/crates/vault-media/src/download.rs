use crate::{
    CacheLease, CacheManager, DOWNLOAD_CHUNK_BYTES, MAX_IMPORT_BYTES, MediaError,
    STREAM_CHUNK_BYTES,
};
use sha2::{Digest, Sha256};
use std::io::{self, SeekFrom};
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt};
use tokio_util::sync::CancellationToken;
use vault_telegram::{RemoteFile, Telegram};

#[derive(Debug, Clone)]
pub struct DownloadOptions {
    pub cache_key: String,
    pub expected_sha256: Option<String>,
    pub pinned: bool,
}

/// Fetches a complete file in bounded ranges, hashes it while streaming, then
/// publishes it to the cache only after size and optional digest verification.
/// The callback receives monotonic byte progress and can publish job events.
pub async fn download_to_cache<T: Telegram>(
    telegram: &T,
    file: &RemoteFile,
    cache: &CacheManager,
    options: DownloadOptions,
    cancel: &CancellationToken,
    progress: &(dyn Fn(u64, u64) + Sync),
) -> Result<CacheLease, MediaError> {
    if file.file_id <= 0
        || file.size <= 0
        || u64::try_from(file.size).map_or(true, |size| size > MAX_IMPORT_BYTES)
        || options
            .expected_sha256
            .as_deref()
            .is_some_and(|hash| !valid_digest(hash))
    {
        return Err(MediaError::Range);
    }
    if cancel.is_cancelled() {
        return Err(vault_telegram::TelegramError::Cancelled.into());
    }
    // Manual and automatic downloads must use the same aligned ranges as
    // playback. Otherwise pinning a playing track bypasses the shared cache
    // and holds TDLib's per-file gate for a larger, redundant request.
    let ranges = cache.shared_ranges(&options.cache_key, file)?;
    let total = u64::try_from(file.size).map_err(|_| MediaError::Range)?;
    let partial = {
        let cache = cache.clone();
        let key = options.cache_key.clone();
        let remote_id = i64::from(file.file_id);
        let digest = options.expected_sha256.clone();
        tokio::task::spawn_blocking(move || {
            cache.prepare_partial_download(&key, remote_id, total, digest.as_deref())
        })
        .await
        .map_err(io::Error::other)??
    };
    let staged_path = partial.path();
    let resumed = partial.offset();
    let mut staged = tokio::fs::File::open(staged_path).await?;
    let mut hasher = Sha256::new();
    let mut hashed = 0u64;
    let mut hash_buffer = vec![0u8; 256 * 1024];
    while hashed < resumed {
        if cancel.is_cancelled() {
            return Err(vault_telegram::TelegramError::Cancelled.into());
        }
        let remaining = usize::try_from((resumed - hashed).min(hash_buffer.len() as u64))
            .map_err(|_| MediaError::Range)?;
        let read = staged.read(&mut hash_buffer[..remaining]).await?;
        if read == 0 {
            return Err(MediaError::Range);
        }
        hasher.update(&hash_buffer[..read]);
        hashed = hashed.checked_add(read as u64).ok_or(MediaError::Range)?;
    }
    drop(staged);
    let mut output = tokio::fs::OpenOptions::new()
        .write(true)
        .open(staged_path)
        .await?;
    output.seek(SeekFrom::Start(resumed)).await?;
    let mut offset = resumed;
    progress(resumed, total);
    while offset < total {
        if cancel.is_cancelled() {
            return Err(MediaError::Telegram(
                vault_telegram::TelegramError::Cancelled,
            ));
        }
        let limit = (total - offset).min(STREAM_CHUNK_BYTES as u64);
        let bytes = ranges
            .fetch(telegram, file, offset, limit as usize, cancel)
            .await?;
        hasher.update(&bytes);
        output.write_all(&bytes).await?;
        offset = offset.checked_add(limit).ok_or(MediaError::Range)?;
        // Keep the existing persistent-download fsync cadence and durable
        // resume boundary; splitting network requests must not quadruple
        // synchronous disk writes for pinned downloads.
        if !options.pinned || offset % DOWNLOAD_CHUNK_BYTES == 0 || offset == total {
            output.sync_data().await?;
            progress(offset, total);
        }
        tokio::task::yield_now().await;
    }
    output.flush().await?;
    output.sync_all().await?;
    drop(output);
    let digest = hex::encode(hasher.finalize());
    if options
        .expected_sha256
        .as_deref()
        .is_some_and(|expected| expected != digest)
    {
        tokio::task::spawn_blocking(move || partial.discard())
            .await
            .map_err(io::Error::other)??;
        return Err(MediaError::Range);
    }
    if cancel.is_cancelled() {
        return Err(vault_telegram::TelegramError::Cancelled.into());
    }
    tokio::task::spawn_blocking(move || partial.publish(&digest, options.pinned))
        .await
        .map_err(io::Error::other)?
}

fn valid_digest(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|byte| byte.is_ascii_hexdigit())
}
