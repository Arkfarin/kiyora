//! Bounded, seekable remote input. Blocking reads belong on a decoder worker,
//! never on the Tokio executor or the OS audio callback.
use crate::{MAX_IMPORT_BYTES, MediaError};
use std::{
    collections::{BTreeMap, VecDeque},
    future::Future,
    io::{self, Read, Seek, SeekFrom},
    pin::Pin,
    sync::{Arc, Mutex, Weak},
    time::Duration,
};
use tokio::io::{AsyncReadExt, AsyncSeekExt};
use tokio_util::sync::CancellationToken;
use vault_telegram::{RemoteFile, Telegram, TelegramError};

pub const STREAM_CHUNK_BYTES: usize = 256 * 1024;
type FetchFuture = Pin<Box<dyn Future<Output = Result<Vec<u8>, MediaError>> + Send>>;
type Fetch = dyn Fn(u64, usize, CancellationToken) -> FetchFuture + Send + Sync;

// A bounded set of shared ranges for one active media source. Exact range
// gates serialize duplicate reads without blocking unrelated seeks on retries.
type RangeKey = (u64, usize);
struct RangeState {
    cached: VecDeque<(RangeKey, Vec<u8>)>,
    pending: BTreeMap<RangeKey, Weak<tokio::sync::Mutex<()>>>,
}
pub(crate) struct SharedRanges {
    state: Mutex<RangeState>,
}
impl SharedRanges {
    pub(crate) fn new() -> Self {
        Self {
            state: Mutex::new(RangeState {
                cached: VecDeque::with_capacity(4),
                pending: BTreeMap::new(),
            }),
        }
    }

    pub(crate) async fn fetch<T: Telegram>(
        &self,
        telegram: &T,
        file: &RemoteFile,
        offset: u64,
        limit: usize,
        cancel: &CancellationToken,
    ) -> Result<Vec<u8>, MediaError> {
        let key = (offset, limit);
        let gate = {
            let mut state = self.state.lock().map_err(|_| MediaError::CacheIndex)?;
            state.pending.retain(|_, gate| gate.strong_count() > 0);
            if let Some(gate) = state.pending.get(&key).and_then(Weak::upgrade) {
                gate
            } else {
                let gate = Arc::new(tokio::sync::Mutex::new(()));
                state.pending.insert(key, Arc::downgrade(&gate));
                gate
            }
        };
        let _guard = tokio::select! {
            biased;
            _ = cancel.cancelled() => return Err(TelegramError::Cancelled.into()),
            guard = gate.lock() => guard,
        };
        {
            let mut state = self.state.lock().map_err(|_| MediaError::CacheIndex)?;
            if let Some(index) = state.cached.iter().position(|(cached, _)| *cached == key)
                && let Some(entry) = state.cached.remove(index)
            {
                let bytes = entry.1.clone();
                state.cached.push_back(entry);
                return Ok(bytes);
            }
        }
        let bytes = fetch_range(telegram, file, offset, limit, cancel).await?;
        let mut state = self.state.lock().map_err(|_| MediaError::CacheIndex)?;
        if state.cached.len() == 4 {
            state.cached.pop_front();
        }
        state.cached.push_back((key, bytes.clone()));
        Ok(bytes)
    }
}

#[derive(Clone)]
pub struct RemoteStream {
    size: u64,
    fetch: Arc<Fetch>,
    runtime: tokio::runtime::Handle,
    lifetime: CancellationToken,
}
impl RemoteStream {
    /// Captures a live Tokio runtime; only the resulting reader's blocking worker
    /// waits for network data. At most the current and one prefetched chunk live.
    pub fn new<T: Telegram + Clone + 'static>(
        telegram: T,
        file: RemoteFile,
    ) -> Result<Self, MediaError> {
        Self::new_inner(telegram, file, None)
    }
    pub fn new_cached<T: Telegram + Clone + 'static>(
        telegram: T,
        file: RemoteFile,
        cache: &crate::CacheManager,
        key: &str,
    ) -> Result<Self, MediaError> {
        let ranges = cache.shared_ranges(key, &file)?;
        Self::new_inner(telegram, file, Some(ranges))
    }
    fn new_inner<T: Telegram + Clone + 'static>(
        telegram: T,
        file: RemoteFile,
        ranges: Option<Arc<SharedRanges>>,
    ) -> Result<Self, MediaError> {
        let size = u64::try_from(file.size).map_err(|_| MediaError::Range)?;
        if file.file_id <= 0 || size == 0 || size > MAX_IMPORT_BYTES {
            return Err(MediaError::Range);
        }
        let runtime = tokio::runtime::Handle::try_current().map_err(|_| MediaError::Range)?;
        let fetch = Arc::new(
            move |offset: u64, limit: usize, cancel: CancellationToken| -> FetchFuture {
                let telegram = telegram.clone();
                let file = file.clone();
                let ranges = ranges.clone();
                Box::pin(async move {
                    match ranges {
                        Some(ranges) => {
                            ranges.fetch(&telegram, &file, offset, limit, &cancel).await
                        }
                        None => fetch_range(&telegram, &file, offset, limit, &cancel).await,
                    }
                })
            },
        );
        Ok(Self {
            size,
            fetch,
            runtime,
            lifetime: CancellationToken::new(),
        })
    }
    pub fn with_lifetime(mut self, lifetime: CancellationToken) -> Self {
        self.lifetime = lifetime;
        self
    }
    pub fn size(&self) -> u64 {
        self.size
    }
    pub fn reader(&self, cancel: CancellationToken) -> RemoteReader {
        RemoteReader {
            source: self.clone(),
            cancel,
            position: 0,
            chunk_start: 0,
            chunk: Vec::new(),
            previous_chunk: None,
            prefetch: None,
        }
    }
}
struct Prefetch {
    offset: u64,
    cancel: CancellationToken,
    task: tokio::task::JoinHandle<Result<Vec<u8>, MediaError>>,
}
impl Drop for Prefetch {
    fn drop(&mut self) {
        self.cancel.cancel();
    }
}
pub struct RemoteReader {
    source: RemoteStream,
    cancel: CancellationToken,
    position: u64,
    chunk_start: u64,
    chunk: Vec<u8>,
    // One already-consumed range is retained across short backward seeks.
    // Together with current+prefetch, compressed buffering is <=768 KiB.
    previous_chunk: Option<(u64, Vec<u8>)>,
    prefetch: Option<Prefetch>,
}
impl RemoteReader {
    fn request(&self, offset: u64) -> Prefetch {
        let cancel = self.source.lifetime.child_token();
        let limit = (self.source.size - offset).min(STREAM_CHUNK_BYTES as u64) as usize;
        let future = (self.source.fetch)(offset, limit, cancel.clone());
        let reader_cancel = self.cancel.clone();
        let request_cancel = cancel.clone();
        // A reader can be cancelled while it is paused and not calling fill.
        // Release its speculative request without waiting for another read or
        // for the reader to be dropped. Keep polling the fetch so TDLib can
        // finish its cancellation handshake and release its per-file gate.
        let task = self.source.runtime.spawn(async move {
            tokio::pin!(future);
            tokio::select! {
                biased;
                _ = reader_cancel.cancelled() => {
                    request_cancel.cancel();
                    let _ = future.await;
                    Err(TelegramError::Cancelled.into())
                }
                result = &mut future => result,
            }
        });
        Prefetch {
            offset,
            cancel,
            task,
        }
    }
    fn fill(&mut self) -> io::Result<()> {
        if self.cancel.is_cancelled() || self.source.lifetime.is_cancelled() {
            return Err(cancelled());
        }
        let offset = self.position / STREAM_CHUNK_BYTES as u64 * STREAM_CHUNK_BYTES as u64;
        if self.previous_chunk.as_ref().is_some_and(|(start, chunk)| {
            self.position >= *start && self.position < *start + chunk.len() as u64
        }) {
            let Some((start, cached)) = self.previous_chunk.take() else {
                return Err(io::Error::other("cached stream range disappeared"));
            };
            let old = std::mem::replace(&mut self.chunk, cached);
            let old_start = std::mem::replace(&mut self.chunk_start, start);
            if !old.is_empty() {
                self.previous_chunk = Some((old_start, old));
            }
            let next = self.chunk_start + self.chunk.len() as u64;
            if self
                .prefetch
                .as_ref()
                .is_some_and(|request| request.offset != next)
            {
                self.prefetch = None;
            }
            if next < self.source.size
                && self.prefetch.is_none()
                && self
                    .previous_chunk
                    .as_ref()
                    .is_none_or(|(start, _)| *start != next)
            {
                self.prefetch = Some(self.request(next));
            }
            return Ok(());
        }
        let mut pending = match self.prefetch.take() {
            Some(pending) if pending.offset == offset => pending,
            _ => self.request(offset),
        };
        let result = self.source.runtime.block_on(async {
            tokio::select! {
                biased;
                _ = self.cancel.cancelled() => Err(cancelled()),
                _ = self.source.lifetime.cancelled() => Err(cancelled()),
                value = &mut pending.task => value.map_err(|_| io::Error::other("stream worker closed"))?
                    .map_err(|_| io::Error::other("stream range unavailable")),
            }
        });
        let bytes = result?;
        let old = std::mem::replace(&mut self.chunk, bytes);
        let old_start = std::mem::replace(&mut self.chunk_start, offset);
        if !old.is_empty() {
            self.previous_chunk = Some((old_start, old));
        }
        let next = offset + self.chunk.len() as u64;
        if next < self.source.size
            && self
                .previous_chunk
                .as_ref()
                .is_none_or(|(start, _)| *start != next)
        {
            self.prefetch = Some(self.request(next));
        }
        Ok(())
    }
}
impl Read for RemoteReader {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        if self.cancel.is_cancelled() || self.source.lifetime.is_cancelled() {
            return Err(cancelled());
        }
        if output.is_empty() || self.position == self.source.size {
            return Ok(0);
        }
        if self.position < self.chunk_start
            || self.position >= self.chunk_start + self.chunk.len() as u64
        {
            self.fill()?;
        }
        let index = (self.position - self.chunk_start) as usize;
        let count = output.len().min(self.chunk.len() - index);
        output[..count].copy_from_slice(&self.chunk[index..index + count]);
        self.position += count as u64;
        Ok(count)
    }
}
impl Seek for RemoteReader {
    fn seek(&mut self, from: SeekFrom) -> io::Result<u64> {
        let next = match from {
            SeekFrom::Start(offset) => i128::from(offset),
            SeekFrom::End(offset) => i128::from(self.source.size) + i128::from(offset),
            SeekFrom::Current(offset) => i128::from(self.position) + i128::from(offset),
        };
        if next < 0 || next > i128::from(self.source.size) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "seek outside remote file",
            ));
        }
        self.position = next as u64;
        let chunk = self.position / STREAM_CHUNK_BYTES as u64 * STREAM_CHUNK_BYTES as u64;
        let within_current = self.position >= self.chunk_start
            && self.position < self.chunk_start + self.chunk.len() as u64;
        if self.position == self.source.size
            || (!within_current
                && self
                    .prefetch
                    .as_ref()
                    .is_some_and(|pending| pending.offset != chunk))
        {
            // Drop cancels immediately, even if playback remains paused after
            // seeking. Do not request the new range until a decoder reads it.
            self.prefetch = None;
        }
        Ok(self.position)
    }
}
fn cancelled() -> io::Error {
    io::Error::new(io::ErrorKind::ConnectionAborted, "stream cancelled")
}

async fn fetch_range<T: Telegram>(
    telegram: &T,
    file: &RemoteFile,
    offset: u64,
    limit: usize,
    cancel: &CancellationToken,
) -> Result<Vec<u8>, MediaError> {
    let mut last = TelegramError::Timeout;
    for attempt in 0..3 {
        let request_cancel = cancel.child_token();
        let request = telegram.download(file.clone(), offset as i64, limit as i64, &request_cancel);
        tokio::pin!(request);
        let range = tokio::select! {
            biased;
            _ = cancel.cancelled() => {
                request_cancel.cancel();
                let _ = request.await;
                return Err(TelegramError::Cancelled.into());
            },
            _ = tokio::time::sleep(Duration::from_secs(30)) => {
                request_cancel.cancel();
                let _ = request.await;
                Err(TelegramError::Timeout)
            },
            result = &mut request => result,
        };
        match range {
            Ok(range) => {
                let _lease = range.storage_lease;
                if range.offset != offset as i64
                    || range.file_offset < 0
                    || range.file_offset > range.offset
                    || range.available < limit as i64
                {
                    return Err(MediaError::Range);
                }
                let local = (range.offset - range.file_offset) as u64;
                let metadata = tokio::fs::symlink_metadata(&range.path).await?;
                if !metadata.is_file()
                    || metadata.file_type().is_symlink()
                    || metadata.len() < local + limit as u64
                {
                    return Err(MediaError::Range);
                }
                let mut input = tokio::fs::File::open(range.path).await?;
                input.seek(SeekFrom::Start(local)).await?;
                let mut bytes = vec![0u8; limit];
                input.read_exact(&mut bytes).await?;
                return Ok(bytes);
            }
            Err(
                error @ (TelegramError::Timeout
                | TelegramError::Backpressure
                | TelegramError::Closed
                | TelegramError::Request {
                    code: 408 | 500..=599,
                }
                | TelegramError::RateLimited { .. }),
            ) => last = error,
            Err(error) => return Err(error.into()),
        }
        if attempt < 2 {
            let wait = match last {
                TelegramError::RateLimited {
                    retry_after_seconds,
                } => Duration::from_secs(retry_after_seconds),
                _ => Duration::from_millis(150 * (attempt + 1)),
            };
            tokio::select! { _ = cancel.cancelled() => return Err(TelegramError::Cancelled.into()), _ = tokio::time::sleep(wait) => {} }
        }
    }
    Err(last.into())
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[tokio::test]
    async fn cancelling_idle_reader_releases_prefetch_without_another_read() {
        let (started, mut starts) = tokio::sync::mpsc::unbounded_channel();
        let (cancelled, mut cancellations) = tokio::sync::mpsc::unbounded_channel();
        let source = RemoteStream {
            size: (STREAM_CHUNK_BYTES * 2) as u64,
            runtime: tokio::runtime::Handle::current(),
            lifetime: CancellationToken::new(),
            fetch: Arc::new(move |offset, limit, cancel| {
                let started = started.clone();
                let cancelled = cancelled.clone();
                Box::pin(async move {
                    if offset == 0 {
                        return Ok(vec![1; limit]);
                    }
                    started.send(offset).unwrap();
                    cancel.cancelled().await;
                    cancelled.send(offset).unwrap();
                    Err(TelegramError::Cancelled.into())
                })
            }),
        };
        let cancel = CancellationToken::new();
        let mut reader = source.reader(cancel.clone());
        let reader = tokio::task::spawn_blocking(move || {
            reader.read_exact(&mut [0]).unwrap();
            reader
        })
        .await
        .unwrap();
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(2), starts.recv())
                .await
                .unwrap(),
            Some(STREAM_CHUNK_BYTES as u64)
        );
        cancel.cancel();
        // Keep the reader alive and idle until the transport acknowledges
        // cancellation, as happens when playback is paused.
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(2), cancellations.recv())
                .await
                .unwrap(),
            Some(STREAM_CHUNK_BYTES as u64)
        );
        drop(reader);
        assert!(!source.lifetime.is_cancelled());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn dropping_prepared_track_cancels_inflight_remote_probe() {
        let (started, mut starts) = tokio::sync::mpsc::unbounded_channel();
        let (cancelled, mut cancellations) = tokio::sync::mpsc::unbounded_channel();
        let source = RemoteStream {
            size: STREAM_CHUNK_BYTES as u64,
            runtime: tokio::runtime::Handle::current(),
            lifetime: CancellationToken::new(),
            fetch: Arc::new(move |offset, _, cancel| {
                let started = started.clone();
                let cancelled = cancelled.clone();
                Box::pin(async move {
                    started.send(offset).unwrap();
                    cancel.cancelled().await;
                    cancelled.send(offset).unwrap();
                    Err(TelegramError::Cancelled.into())
                })
            }),
        };
        let candidate = crate::PreparedPlayback::start(
            crate::PlaybackMetadata {
                track_id: uuid::Uuid::new_v4(),
                title: String::new(),
                performer: String::new(),
                duration_ms: 1000,
            },
            crate::PlaybackInput::Remote(source),
            0,
        )
        .unwrap();
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(2), starts.recv())
                .await
                .unwrap(),
            Some(0)
        );
        assert!(!candidate.is_ready());
        drop(candidate);
        assert_eq!(
            tokio::time::timeout(Duration::from_secs(2), cancellations.recv())
                .await
                .unwrap(),
            Some(0)
        );
    }

    #[tokio::test]
    async fn recently_read_ranges_are_reused_after_short_backward_seek() {
        let requested = Arc::new(std::sync::Mutex::new(Vec::new()));
        let observed = requested.clone();
        let source = RemoteStream {
            size: (STREAM_CHUNK_BYTES * 3) as u64,
            runtime: tokio::runtime::Handle::current(),
            lifetime: CancellationToken::new(),
            fetch: Arc::new(move |offset, limit, _cancel| {
                observed.lock().unwrap().push(offset);
                Box::pin(
                    async move { Ok(vec![(offset / STREAM_CHUNK_BYTES as u64) as u8 + 1; limit]) },
                )
            }),
        };
        tokio::task::spawn_blocking(move || {
            let mut reader = source.reader(CancellationToken::new());
            let mut byte = [0u8; 1];
            reader.read_exact(&mut byte).unwrap();
            assert_eq!(byte, [1]);
            reader
                .seek(SeekFrom::Start(STREAM_CHUNK_BYTES as u64))
                .unwrap();
            reader.read_exact(&mut byte).unwrap();
            assert_eq!(byte, [2]);
            reader.seek(SeekFrom::Start(0)).unwrap();
            reader.read_exact(&mut byte).unwrap();
            assert_eq!(byte, [1]);
            reader
                .seek(SeekFrom::Start(STREAM_CHUNK_BYTES as u64))
                .unwrap();
            reader.read_exact(&mut byte).unwrap();
            assert_eq!(byte, [2]);
        })
        .await
        .unwrap();
        let requests = requested.lock().unwrap();
        assert_eq!(requests.iter().filter(|&&offset| offset == 0).count(), 1);
        assert_eq!(
            requests
                .iter()
                .filter(|&&offset| offset == STREAM_CHUNK_BYTES as u64)
                .count(),
            1
        );
    }

    #[tokio::test]
    async fn distant_seek_cancels_stale_prefetch_before_another_read() {
        let calls = Arc::new(AtomicUsize::new(0));
        let observed = calls.clone();
        let (started, mut starts) = tokio::sync::mpsc::unbounded_channel();
        let (cancelled, mut cancellations) = tokio::sync::mpsc::unbounded_channel();
        let source = RemoteStream {
            size: (STREAM_CHUNK_BYTES * 10) as u64,
            runtime: tokio::runtime::Handle::current(),
            lifetime: CancellationToken::new(),
            fetch: Arc::new(move |offset, limit, cancel| {
                observed.fetch_add(1, Ordering::Relaxed);
                let started = started.clone();
                let cancelled = cancelled.clone();
                Box::pin(async move {
                    if offset == 0 {
                        return Ok(vec![42; limit]);
                    }
                    started.send(offset).unwrap();
                    cancel.cancelled().await;
                    cancelled.send(offset).unwrap();
                    Err(TelegramError::Cancelled.into())
                })
            }),
        };
        let (seek, commands) = std::sync::mpsc::channel();
        let (done, completed) = tokio::sync::oneshot::channel();
        let worker = tokio::task::spawn_blocking(move || {
            let mut reader = source.reader(CancellationToken::new());
            let mut first = [0];
            reader.read_exact(&mut first).unwrap();
            assert_eq!(first, [42]);
            commands.recv().unwrap();
            for index in 0..100 {
                reader
                    .seek(SeekFrom::Start((STREAM_CHUNK_BYTES * 8 + index) as u64))
                    .unwrap();
            }
            done.send(()).unwrap();
            commands.recv().unwrap();
            drop(reader);
        });
        assert_eq!(starts.recv().await, Some(STREAM_CHUNK_BYTES as u64));
        seek.send(()).unwrap();
        completed.await.unwrap();
        let cancellation = tokio::time::timeout(Duration::from_secs(2), cancellations.recv()).await;
        let count = calls.load(Ordering::Relaxed);
        seek.send(()).unwrap();
        worker.await.unwrap();
        assert_eq!(cancellation.unwrap(), Some(STREAM_CHUNK_BYTES as u64));
        assert_eq!(count, 2, "seek alone must not start more requests");
    }
}
