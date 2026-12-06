//! Decoder producer and nonblocking PCM consumer. Network, filesystem and codec
//! work stay on a dedicated thread, never inside Source::next on the mixer.
use crate::{CacheLease, PlaybackError, RemoteStream};
use rodio::Source;
use std::{
    fs::File,
    io::{self, BufReader, Read, Seek, SeekFrom},
    sync::{
        Arc, Condvar, Mutex, OnceLock,
        atomic::{AtomicBool, AtomicU8, AtomicU32, AtomicU64, AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio_util::sync::CancellationToken;
mod opus;

const CHANNELS: u16 = 2;
const RATE: u32 = 48_000;
const BLOCK_SAMPLES: usize = 4096;
const BLOCKS: usize = 8;

pub enum PlaybackInput {
    Cached(CacheLease),
    Remote(RemoteStream),
}
trait InputRead: Read + Seek + Send + Sync {}
impl<T: Read + Seek + Send + Sync> InputRead for T {}
struct CheckedReader {
    input: Box<dyn InputRead>,
    failed: Arc<AtomicBool>,
}
impl Read for CheckedReader {
    fn read(&mut self, bytes: &mut [u8]) -> io::Result<usize> {
        let result = self.input.read(bytes);
        if result.is_err() {
            self.failed.store(true, Ordering::Release);
        }
        result
    }
}
impl Seek for CheckedReader {
    fn seek(&mut self, pos: SeekFrom) -> io::Result<u64> {
        self.input.seek(pos)
    }
}
// Vorbis can expose an empty initial decoded packet. Prime one sample before
// UniformSourceIterator inspects the span, otherwise it treats that packet as EOF.
struct PrimedDecoder {
    decoder: Box<dyn Source<Item = f32> + Send>,
    first: Option<f32>,
}
impl Iterator for PrimedDecoder {
    type Item = f32;
    fn next(&mut self) -> Option<f32> {
        self.first.take().or_else(|| self.decoder.next())
    }
}
impl Source for PrimedDecoder {
    fn current_span_len(&self) -> Option<usize> {
        self.decoder.current_span_len()
    }
    fn channels(&self) -> u16 {
        self.decoder.channels()
    }
    fn sample_rate(&self) -> u32 {
        self.decoder.sample_rate()
    }
    fn total_duration(&self) -> Option<Duration> {
        self.decoder.total_duration()
    }
}
// Preallocated SPSC slots. Atomics also make an in-flight sample read safe
// when the control thread discards a generation and the producer reuses a slot.
struct RingSlot {
    samples: Box<[AtomicU32]>,
    epoch: AtomicU64,
    len: AtomicUsize,
}
struct PcmRing {
    slots: Box<[RingSlot]>,
    read: AtomicUsize,
    write: AtomicUsize,
}
#[derive(Clone, Copy)]
struct BlockCursor {
    sequence: usize,
    len: usize,
    offset: usize,
}
impl PcmRing {
    fn new() -> Self {
        Self {
            slots: (0..BLOCKS)
                .map(|_| RingSlot {
                    samples: (0..BLOCK_SAMPLES).map(|_| AtomicU32::new(0)).collect(),
                    epoch: AtomicU64::new(0),
                    len: AtomicUsize::new(0),
                })
                .collect(),
            read: AtomicUsize::new(0),
            write: AtomicUsize::new(0),
        }
    }
    fn len(&self) -> usize {
        let read = self.read.load(Ordering::Acquire);
        self.write
            .load(Ordering::Acquire)
            .wrapping_sub(read)
            .min(BLOCKS)
    }
    fn slot(&self, sequence: usize) -> &RingSlot {
        &self.slots[sequence % BLOCKS]
    }
    // Only the producer publishes a block, under the control mutex. Release
    // publishes all sample bits and metadata to the acquiring consumer.
    fn push(&self, epoch: u64, block: &[f32]) {
        let sequence = self.write.load(Ordering::Relaxed);
        debug_assert!(self.len() < BLOCKS);
        debug_assert!(!block.is_empty() && block.len() <= BLOCK_SAMPLES);
        let slot = self.slot(sequence);
        for (target, sample) in slot.samples.iter().zip(block) {
            target.store(sample.to_bits(), Ordering::Release);
        }
        slot.len.store(block.len(), Ordering::Release);
        slot.epoch.store(epoch, Ordering::Release);
        self.write
            .store(sequence.wrapping_add(1), Ordering::Release);
    }
    // The consumer advances the cursor with a CAS so a concurrent seek
    // cannot be undone by a late release of the previous generation.
    fn release(&self, sequence: usize) -> bool {
        self.read
            .compare_exchange(
                sequence,
                sequence.wrapping_add(1),
                Ordering::Release,
                Ordering::Relaxed,
            )
            .is_ok()
    }
    fn discard(&self) {
        // Serialized with producer publication. The consumer can advance only
        // as far as write, so this cannot move the cursor backwards.
        self.read
            .store(self.write.load(Ordering::Relaxed), Ordering::Release);
    }
}
struct Queue {
    seek: Option<u64>,
    cancel: CancellationToken,
    eof: bool,
    failure: Option<&'static str>,
    position_base: u64,
}
struct Shared {
    queue: Mutex<Queue>,
    ring: PcmRing,
    wake: Condvar,
    stopped: AtomicBool,
    epoch: AtomicU64,
    terminal_epoch: AtomicU64,
    terminal_sequence: AtomicUsize,
    clean_end_epoch: AtomicU64,
    consumed_epoch: AtomicU64,
    consumed_samples: AtomicU64,
    listened_samples: AtomicU64,
    underruns: AtomicU64,
    buffering: AtomicBool,
    duration_ms: u64,
    lifetime: CancellationToken,
}
/// Owning controller. Drop cancels network reads and transfers decoder cleanup
/// to a single bounded reaper, so Next/Previous never waits for a decoder join.
pub(crate) struct PcmController {
    shared: Arc<Shared>,
    worker: Option<std::thread::JoinHandle<()>>,
}
pub(crate) struct PcmSource {
    shared: Arc<Shared>,
    current: Option<BlockCursor>,
    epoch: u64,
    consumed: u64,
    listened: u64,
    phase: usize,
    silence_remaining: usize,
    refill_blocks: usize,
    initial_blocks: usize,
    stop_on_drop: bool,
}
impl Shared {
    fn position_samples(&self) -> u64 {
        // Only the non-realtime controller reads this. Serializing with seek
        // keeps the requested base and generation consistent; an in-flight
        // old callback can update its own counter but never the new position.
        let Ok(queue) = self.queue.lock() else {
            return 0;
        };
        let consumed =
            if self.consumed_epoch.load(Ordering::Acquire) == self.epoch.load(Ordering::Acquire) {
                self.consumed_samples.load(Ordering::Relaxed)
            } else {
                0
            };
        queue.position_base.saturating_add(consumed)
    }
}
impl PcmController {
    #[cfg(test)]
    pub fn start(
        input: PlaybackInput,
        duration_ms: u64,
    ) -> Result<(Self, PcmSource), PlaybackError> {
        Self::start_at(input, duration_ms, 0)
    }
    pub fn start_at(
        input: PlaybackInput,
        duration_ms: u64,
        position_ms: u64,
    ) -> Result<(Self, PcmSource), PlaybackError> {
        if duration_ms != 0 && position_ms > duration_ms {
            return Err(PlaybackError::Seek);
        }
        let position_base = position_ms
            .checked_mul(u64::from(RATE) * u64::from(CHANNELS))
            .ok_or(PlaybackError::Seek)?
            / 1000;
        let initial_blocks = match &input {
            PlaybackInput::Cached(_) => 1,
            PlaybackInput::Remote(_) => 2,
        };
        let shared = Arc::new(Shared {
            queue: Mutex::new(Queue {
                seek: Some(position_ms),
                cancel: CancellationToken::new(),
                eof: false,
                failure: None,
                position_base,
            }),
            ring: PcmRing::new(),
            wake: Condvar::new(),
            stopped: AtomicBool::new(false),
            epoch: AtomicU64::new(0),
            terminal_epoch: AtomicU64::new(u64::MAX),
            terminal_sequence: AtomicUsize::new(0),
            clean_end_epoch: AtomicU64::new(u64::MAX),
            consumed_epoch: AtomicU64::new(0),
            consumed_samples: AtomicU64::new(0),
            listened_samples: AtomicU64::new(0),
            underruns: AtomicU64::new(0),
            buffering: AtomicBool::new(true),
            duration_ms,
            lifetime: CancellationToken::new(),
        });
        let state = shared.clone();
        let worker = std::thread::Builder::new()
            .name("kiyora-decoder".into())
            .spawn(move || produce(input, state))
            .map_err(|_| PlaybackError::Closed)?;
        let source = PcmSource::new(shared.clone(), initial_blocks);
        Ok((
            Self {
                shared,
                worker: Some(worker),
            },
            source,
        ))
    }
    pub fn position_ms(&self) -> u64 {
        self.shared.position_samples() / (u64::from(RATE) * u64::from(CHANNELS) / 1000)
    }
    /// Actual decoded PCM consumed by the mixer, monotonically increasing
    /// across seeks. Starting offsets and synthesized underrun silence are
    /// excluded. Paused sinks do not consume this source.
    pub fn listened_ms(&self) -> u64 {
        self.shared.listened_samples.load(Ordering::Relaxed)
            / (u64::from(RATE) * u64::from(CHANNELS) / 1000)
    }
    pub fn seek_revision(&self) -> u64 {
        self.shared.epoch.load(Ordering::Acquire)
    }
    pub fn buffering(&self) -> bool {
        self.shared.consumed_epoch.load(Ordering::Acquire)
            != self.shared.epoch.load(Ordering::Acquire)
            || self.shared.buffering.load(Ordering::Acquire)
    }
    /// Decoder readiness before the source has ever been consumed. The
    /// terminal flag allows short, fully decoded tracks to start immediately.
    pub fn ready(&self) -> bool {
        if self.shared.stopped.load(Ordering::Acquire) || self.failure().is_some() {
            return false;
        }
        let epoch = self.shared.epoch.load(Ordering::Acquire);
        let available = self.shared.ring.len();
        available >= 2
            || (available > 0 && self.shared.terminal_epoch.load(Ordering::Acquire) == epoch)
    }
    /// Count transitions from successfully decoded audio to PCM starvation.
    /// Startup/seek buffering is excluded until the first decoded block.
    pub fn underruns(&self) -> u64 {
        self.shared.underruns.load(Ordering::Relaxed)
    }
    pub fn failure(&self) -> Option<&'static str> {
        self.shared
            .queue
            .lock()
            .ok()
            .and_then(|queue| queue.failure)
    }
    pub fn seek(&self, position_ms: u64) -> Result<(), PlaybackError> {
        if self.shared.duration_ms != 0 && position_ms > self.shared.duration_ms {
            return Err(PlaybackError::Seek);
        }
        let samples = position_ms
            .checked_mul(u64::from(RATE) * u64::from(CHANNELS))
            .ok_or(PlaybackError::Seek)?
            / 1000;
        let mut queue = self
            .shared
            .queue
            .lock()
            .map_err(|_| PlaybackError::Closed)?;
        queue.cancel.cancel();
        queue.seek = Some(position_ms);
        queue.eof = false;
        queue.failure = None;
        queue.position_base = samples;
        self.shared
            .terminal_epoch
            .store(u64::MAX, Ordering::Release);
        self.shared.epoch.fetch_add(1, Ordering::AcqRel);
        self.shared.ring.discard();
        self.shared.wake.notify_all();
        Ok(())
    }
    pub fn stop(&self) {
        stop(&self.shared);
    }
}
fn stop(shared: &Shared) {
    shared.stopped.store(true, Ordering::Release);
    shared.lifetime.cancel();
    shared.wake.notify_all();
}

/// Only one blocking reaper is created for the process. A full queue never
/// holds the playback command path: the discarded handle is detached, while
/// its decoder still has a cancellation token and owns its input lease.
fn retire_decoder(worker: std::thread::JoinHandle<()>) {
    static REAPER: OnceLock<Option<std::sync::mpsc::SyncSender<std::thread::JoinHandle<()>>>> =
        OnceLock::new();
    let sender = REAPER.get_or_init(|| {
        let (sender, receiver) = std::sync::mpsc::sync_channel::<std::thread::JoinHandle<()>>(32);
        std::thread::Builder::new()
            .name("kiyora-decoder-reaper".to_string())
            .spawn(move || {
                while let Ok(thread) = receiver.recv() {
                    let _ = thread.join();
                }
            })
            .ok()
            .map(|_| sender)
    });
    match sender {
        Some(sender) => match sender.try_send(worker) {
            Ok(()) => {}
            Err(std::sync::mpsc::TrySendError::Full(_worker)) => {
                tracing::warn!("decoder reaper saturated; cancelled decoder detached");
            }
            Err(std::sync::mpsc::TrySendError::Disconnected(_worker)) => {
                tracing::warn!("decoder reaper stopped; cancelled decoder detached");
            }
        },
        None => tracing::warn!("decoder reaper unavailable; cancelled decoder detached"),
    }
}
impl Drop for PcmController {
    fn drop(&mut self) {
        self.stop();
        if let Some(worker) = self.worker.take() {
            retire_decoder(worker);
        }
    }
}
impl Iterator for PcmSource {
    type Item = f32;
    fn next(&mut self) -> Option<f32> {
        if self.shared.stopped.load(Ordering::Acquire) {
            return None;
        }
        let epoch = self.shared.epoch.load(Ordering::Acquire);
        if epoch != self.epoch {
            self.current = None;
            self.epoch = epoch;
            self.consumed = 0;
            self.refill_blocks = self.initial_blocks;
            self.shared.consumed_samples.store(0, Ordering::Relaxed);
            self.shared.buffering.store(true, Ordering::Relaxed);
            self.shared.consumed_epoch.store(epoch, Ordering::Release);
            // Finish an interrupted interleaved frame with silence rather
            // than treating the next generation's left sample as right.
            self.silence_remaining = (usize::from(CHANNELS) - self.phase) % usize::from(CHANNELS);
        }
        if self.silence_remaining != 0 {
            self.silence_remaining -= 1;
            self.advance_phase();
            return Some(0.0);
        }
        if self.current.is_none() {
            // Start local tracks immediately; remote tracks accumulate a
            // small reserve. After starvation, resume only when enough PCM
            // is available to avoid repeated short bursts of audio.
            let available = self.shared.ring.len();
            if self.shared.buffering.load(Ordering::Acquire)
                && available < self.refill_blocks
                && self.shared.terminal_epoch.load(Ordering::Acquire) != epoch
            {
                return Some(self.underrun());
            }
            // A seek can invalidate slots during acquisition. Retry on the
            // next frame; no mutex, condition variable, allocation or free.
            {
                let sequence = self.shared.ring.read.load(Ordering::Acquire);
                if sequence == self.shared.ring.write.load(Ordering::Acquire) {
                    if self.shared.terminal_epoch.load(Ordering::Acquire) == epoch
                        && self.shared.terminal_sequence.load(Ordering::Acquire) == sequence
                        && self.shared.ring.len() == 0
                        && self.shared.epoch.load(Ordering::Acquire) == epoch
                    {
                        return None;
                    }
                    return Some(self.underrun());
                }
                let slot = self.shared.ring.slot(sequence);
                let block_epoch = slot.epoch.load(Ordering::Acquire);
                let len = slot.len.load(Ordering::Acquire);
                if !self.valid(sequence) {
                    return Some(self.underrun());
                }
                if block_epoch != epoch {
                    // Do not consume a future generation. Seek itself
                    // retires the previous slots, including when paused.
                    return Some(self.underrun());
                }
                if len == 0 || len > BLOCK_SAMPLES {
                    return Some(self.underrun());
                }
                self.current = Some(BlockCursor {
                    sequence,
                    len,
                    offset: 0,
                });
            }
        }
        let Some(mut block) = self.current else {
            return Some(self.underrun());
        };
        let sample = f32::from_bits(
            self.shared.ring.slot(block.sequence).samples[block.offset].load(Ordering::Acquire),
        );
        if !self.valid(block.sequence) {
            self.current = None;
            return Some(self.underrun());
        }
        if block.offset == 0 {
            self.shared.buffering.store(false, Ordering::Release);
        }
        block.offset += 1;
        if block.offset == block.len {
            self.current = None;
            if !self.shared.ring.release(block.sequence) {
                return Some(self.underrun());
            }
        } else {
            self.current = Some(block);
        }
        self.consumed = self.consumed.saturating_add(1);
        self.shared
            .consumed_samples
            .store(self.consumed, Ordering::Relaxed);
        self.listened = self.listened.saturating_add(1);
        self.shared
            .listened_samples
            .store(self.listened, Ordering::Relaxed);
        self.advance_phase();
        Some(sample)
    }
}
impl PcmSource {
    fn new(shared: Arc<Shared>, initial_blocks: usize) -> Self {
        Self {
            shared,
            current: None,
            epoch: 0,
            consumed: 0,
            listened: 0,
            phase: 0,
            silence_remaining: 0,
            refill_blocks: initial_blocks,
            initial_blocks,
            stop_on_drop: true,
        }
    }

    fn valid(&self, sequence: usize) -> bool {
        self.shared.ring.read.load(Ordering::Acquire) == sequence
            && self.shared.epoch.load(Ordering::Acquire) == self.epoch
    }
    fn advance_phase(&mut self) {
        self.phase = (self.phase + 1) % usize::from(CHANNELS);
    }
    fn underrun(&mut self) -> f32 {
        if !self.shared.buffering.swap(true, Ordering::AcqRel) {
            self.shared.underruns.fetch_add(1, Ordering::Relaxed);
            self.refill_blocks = (self.refill_blocks * 2).min(BLOCKS);
        }
        self.advance_phase();
        self.silence_remaining = (usize::from(CHANNELS) - self.phase) % usize::from(CHANNELS);
        0.0
    }
}
impl Source for PcmSource {
    fn current_span_len(&self) -> Option<usize> {
        None
    }
    fn channels(&self) -> u16 {
        CHANNELS
    }
    fn sample_rate(&self) -> u32 {
        RATE
    }
    fn total_duration(&self) -> Option<Duration> {
        (self.shared.duration_ms != 0).then(|| Duration::from_millis(self.shared.duration_ms))
    }
}
impl Drop for PcmSource {
    fn drop(&mut self) {
        // Rodio may destroy a source on the mixer. Cancellation/waking and
        // joining belong to the controller, not this realtime thread.
        if self.stop_on_drop {
            self.shared.stopped.store(true, Ordering::Release);
        }
    }
}

/// One-shot authorization shared with the queue owner. Cancellation and
/// boundary adoption compete for the same atomic transition. Once adoption
/// wins, transport commands must target the successor or stop the sink.
pub(crate) const BOUNDARY_PENDING: u8 = 0;
pub(crate) const BOUNDARY_ADOPTED: u8 = 1;
pub(crate) const BOUNDARY_CANCELLED: u8 = 2;

/// Retain both sources across the boundary; the mixer neither allocates nor
/// destroys a decoder while switching between their identical PCM formats.
/// The owner must retain both controllers and reconcile the adoption before
/// allowing navigation or publishing progress for the successor.
#[derive(Clone)]
pub(crate) struct BoundaryToken {
    pub state: Arc<AtomicU8>,
    pub switched: Arc<AtomicBool>,
}

impl BoundaryToken {
    pub(crate) fn new() -> Self {
        Self {
            state: Arc::new(AtomicU8::new(BOUNDARY_PENDING)),
            switched: Arc::new(AtomicBool::new(false)),
        }
    }

    /// False means the mixer already won; the owner must reconcile it.
    pub(crate) fn cancel(&self) -> bool {
        self.state
            .compare_exchange(
                BOUNDARY_PENDING,
                BOUNDARY_CANCELLED,
                Ordering::AcqRel,
                Ordering::Acquire,
            )
            .is_ok()
            || self.state.load(Ordering::Acquire) == BOUNDARY_CANCELLED
    }
}

struct StagedPcm {
    shared: Arc<Shared>,
    initial_blocks: usize,
    predecessor_epoch: u64,
    token: BoundaryToken,
    next_slot: Arc<BoundarySlot>,
}

/// A single assignment per occurrence. Publication happens on the control
/// worker; the mixer only reads an initialized OnceLock and atomics. A new
/// slot belongs to each adopted successor, so there is no growing chain.
#[derive(Default)]
pub(crate) struct BoundarySlot {
    successor: OnceLock<StagedPcm>,
    closed: AtomicBool,
}

impl BoundarySlot {
    pub(crate) fn attach(
        &self,
        mut source: PcmSource,
        predecessor_epoch: u64,
        token: BoundaryToken,
        next_slot: Arc<Self>,
    ) -> bool {
        if self.closed.load(Ordering::Acquire)
            || token.state.load(Ordering::Acquire) != BOUNDARY_PENDING
        {
            token.cancel();
            return false;
        }
        let staged = StagedPcm {
            shared: source.shared.clone(),
            initial_blocks: source.initial_blocks,
            predecessor_epoch,
            token: token.clone(),
            next_slot,
        };
        if self.successor.set(staged).is_err() {
            token.cancel();
            return false;
        }
        // The pristine source has never consumed PCM. Transfer its stop
        // responsibility to the mixer source constructed at adoption.
        source.stop_on_drop = false;
        if self.closed.load(Ordering::Acquire) && token.cancel() {
            return false;
        }
        true
    }

    fn close(&self) {
        self.closed.store(true, Ordering::Release);
        if let Some(staged) = self.successor.get() {
            staged.token.cancel();
        }
    }
}

pub(crate) struct PcmSequence {
    current: PcmSource,
    slot: Arc<BoundarySlot>,
    ended: bool,
}

impl PcmSequence {
    pub(crate) fn dynamic(current: PcmSource, slot: Arc<BoundarySlot>) -> Self {
        Self {
            current,
            slot,
            ended: false,
        }
    }

    #[cfg(test)]
    pub(crate) fn new(first: PcmSource, next: Option<(PcmSource, Arc<AtomicU8>)>) -> Self {
        let slot = Arc::new(BoundarySlot::default());
        if let Some((source, state)) = next {
            let token = BoundaryToken {
                state,
                switched: Arc::new(AtomicBool::new(false)),
            };
            let epoch = first.shared.epoch.load(Ordering::Acquire);
            slot.attach(source, epoch, token, Arc::new(BoundarySlot::default()));
        }
        Self::dynamic(first, slot)
    }
}

impl Iterator for PcmSequence {
    type Item = f32;

    fn next(&mut self) -> Option<f32> {
        if self.ended {
            return None;
        }
        if let Some(sample) = self.current.next() {
            return Some(sample);
        }
        self.ended = true;
        self.slot.closed.store(true, Ordering::Release);
        let next = self.slot.successor.get()?;
        let shared = &self.current.shared;
        let next_available = next.shared.ring.len();
        let next_terminal = next.shared.terminal_epoch.load(Ordering::Acquire) == 0;
        let next_clean = next.shared.clean_end_epoch.load(Ordering::Acquire) == 0;
        // Failure, cancellation, seek and partial frames cannot authorize a
        // handoff. No queue mutex or native media API belongs in this path.
        if shared.stopped.load(Ordering::Acquire)
            || shared.epoch.load(Ordering::Acquire) != next.predecessor_epoch
            || shared.clean_end_epoch.load(Ordering::Acquire) != next.predecessor_epoch
            || self.current.phase != 0
            || next.shared.stopped.load(Ordering::Acquire)
            || next.shared.epoch.load(Ordering::Acquire) != 0
            || (next_terminal && !next_clean)
            || next_available == 0
            || (next_available < 2 && !next_terminal)
        {
            next.token.cancel();
            return None;
        }
        if next
            .token
            .state
            .compare_exchange(
                BOUNDARY_PENDING,
                BOUNDARY_ADOPTED,
                Ordering::AcqRel,
                Ordering::Acquire,
            )
            .is_err()
        {
            return None;
        }
        let token = next.token.clone();
        let source = PcmSource::new(next.shared.clone(), next.initial_blocks);
        let slot = next.next_slot.clone();
        self.current = source;
        self.slot = slot;
        self.ended = false;
        // The owner retains the old controller and slot until this store,
        // so replacing these references cannot free their PCM on the mixer.
        token.switched.store(true, Ordering::Release);
        self.current.next()
    }
}

impl Drop for PcmSequence {
    fn drop(&mut self) {
        self.slot.close();
    }
}

impl Source for PcmSequence {
    fn current_span_len(&self) -> Option<usize> {
        None
    }
    fn channels(&self) -> u16 {
        CHANNELS
    }
    fn sample_rate(&self) -> u32 {
        RATE
    }
    fn total_duration(&self) -> Option<Duration> {
        None
    }
}

fn produce(input: PlaybackInput, shared: Arc<Shared>) {
    let failed = Arc::new(AtomicBool::new(false));
    let mut decoder = None;
    let mut lookahead = None;
    let mut block = Vec::with_capacity(BLOCK_SAMPLES);
    loop {
        let (seek, cancel, epoch) = {
            let Ok(mut queue) = shared.queue.lock() else {
                return;
            };
            while !shared.stopped.load(Ordering::Acquire)
                && queue.seek.is_none()
                && (shared.ring.len() >= BLOCKS || queue.eof || queue.failure.is_some())
            {
                // Poll only on the producer. The mixer performs no OS wake
                // operation when freeing a slot; eight blocks buffer 341 ms.
                queue = match shared.wake.wait_timeout(queue, Duration::from_millis(5)) {
                    Ok((queue, _)) => queue,
                    Err(_) => return,
                };
            }
            if shared.stopped.load(Ordering::Acquire) {
                return;
            }
            let seek = queue.seek.take();
            if seek.is_some() {
                queue.cancel = shared.lifetime.child_token();
            }
            (
                seek,
                queue.cancel.clone(),
                shared.epoch.load(Ordering::Acquire),
            )
        };
        let result = (|| {
            if let Some(position_ms) = seek {
                failed.store(false, Ordering::Release);
                lookahead = None;
                if position_ms != 0 && position_ms == shared.duration_ms {
                    decoder = None;
                    block.clear();
                    return Ok(true);
                }
                let (reader, size): (Box<dyn InputRead>, u64) = match &input {
                    PlaybackInput::Cached(lease) => (
                        Box::new(BufReader::new(
                            File::open(&lease.path).map_err(|_| "MEDIA_READ_ERROR")?,
                        )),
                        lease.entry.size_bytes,
                    ),
                    PlaybackInput::Remote(remote) => {
                        (Box::new(remote.reader(cancel.clone())), remote.size())
                    }
                };
                let mut reader = CheckedReader {
                    input: reader,
                    failed: failed.clone(),
                };
                let mut next: Box<dyn Source<Item = f32> + Send> =
                    if opus::is_opus(&mut reader).map_err(|_| "MEDIA_READ_ERROR")? {
                        Box::new(opus::OpusSource::new(reader, size, position_ms)?)
                    } else {
                        let mut next = rodio::Decoder::builder()
                            .with_data(reader)
                            .with_byte_len(size)
                            .with_seekable(true)
                            .build()
                            .map_err(|_| "DECODER_ERROR")?;
                        if position_ms != 0 {
                            next.try_seek(Duration::from_millis(position_ms))
                                .map_err(|_| "SEEK_ERROR")?;
                        }
                        Box::new(next)
                    };
                let first = next.next().ok_or("DECODER_ERROR")?;
                let next = PrimedDecoder {
                    decoder: next,
                    first: Some(first),
                };
                decoder = Some(rodio::source::UniformSourceIterator::new(
                    next, CHANNELS, RATE,
                ));
            }
            let decoder = decoder.as_mut().ok_or("DECODER_ERROR")?;
            block.clear();
            if let Some(sample) = lookahead.take() {
                block.push(sample);
            }
            while block.len() < BLOCK_SAMPLES {
                if cancel.is_cancelled() {
                    break;
                }
                match decoder.next() {
                    Some(sample) => block.push(sample),
                    None => break,
                }
            }
            // Detect even a block-aligned EOF before publishing its last
            // samples. Retain the peeked sample for the following block.
            if block.len() == BLOCK_SAMPLES && !cancel.is_cancelled() {
                lookahead = decoder.next();
            }
            if failed.load(Ordering::Acquire) {
                return Err("STREAM_READ_ERROR");
            }
            Ok(lookahead.is_none())
        })();
        let Ok(mut queue) = shared.queue.lock() else {
            return;
        };
        if epoch != shared.epoch.load(Ordering::Acquire) || cancel.is_cancelled() {
            continue;
        }
        match result {
            Ok(true) => {
                queue.eof = true;
                // Publish the terminal cursor before the final block. The
                // consumer cannot report EOF until that cursor is reached,
                // and never needs a second producer wake after draining it.
                let end = shared
                    .ring
                    .write
                    .load(Ordering::Relaxed)
                    .wrapping_add(usize::from(!block.is_empty()));
                shared.terminal_sequence.store(end, Ordering::Relaxed);
                shared.clean_end_epoch.store(epoch, Ordering::Release);
                shared.terminal_epoch.store(epoch, Ordering::Release);
                if !block.is_empty() {
                    shared.ring.push(epoch, &block);
                }
            }
            Ok(false) => shared.ring.push(epoch, &block),
            Err(error) => {
                queue.failure = Some(if failed.load(Ordering::Acquire) {
                    "STREAM_READ_ERROR"
                } else {
                    error
                });
                shared.ring.discard();
                shared
                    .terminal_sequence
                    .store(shared.ring.write.load(Ordering::Relaxed), Ordering::Relaxed);
                shared.terminal_epoch.store(epoch, Ordering::Release);
            }
        }
        shared.wake.notify_all();
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;
    use sha2::{Digest, Sha256};
    use std::io::Write;

    #[test]
    fn decoder_reaper_returns_before_blocked_decoder_finishes() {
        let (release, blocked) = std::sync::mpsc::channel::<()>();
        let (done, response) = std::sync::mpsc::sync_channel(1);
        let old_decoder = std::thread::spawn(move || {
            let _ = blocked.recv();
        });
        let observer = std::thread::spawn(move || {
            retire_decoder(old_decoder);
            done.send(()).unwrap();
        });
        assert!(response.recv_timeout(Duration::from_secs(2)).is_ok());
        release.send(()).unwrap();
        observer.join().unwrap();
    }

    fn wav(frames: usize) -> Vec<u8> {
        let data: Vec<u8> = (0..frames).flat_map(|_| 8192i16.to_le_bytes()).collect();
        let mut bytes = Vec::new();
        bytes.extend(b"RIFF");
        bytes.extend((36 + data.len() as u32).to_le_bytes());
        bytes.extend(b"WAVEfmt ");
        bytes.extend(16u32.to_le_bytes());
        bytes.extend(1u16.to_le_bytes());
        bytes.extend(1u16.to_le_bytes());
        bytes.extend(48_000u32.to_le_bytes());
        bytes.extend(96_000u32.to_le_bytes());
        bytes.extend(2u16.to_le_bytes());
        bytes.extend(16u16.to_le_bytes());
        bytes.extend(b"data");
        bytes.extend((data.len() as u32).to_le_bytes());
        bytes.extend(data);
        bytes
    }
    fn input() -> (tempfile::TempDir, crate::CacheManager, PlaybackInput) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("tone.wav");
        let bytes = wav(48_000);
        File::create(&path).unwrap().write_all(&bytes).unwrap();
        let cache = crate::CacheManager::open(dir.path().join("cache"), 200_000).unwrap();
        let lease = cache
            .insert(
                "tone".into(),
                &path,
                &hex::encode(Sha256::digest(&bytes)),
                false,
            )
            .unwrap();
        (dir, cache, PlaybackInput::Cached(lease))
    }
    fn wait_block(controller: &PcmController) {
        let queue = controller.shared.queue.lock().unwrap();
        let (queue, timeout) = controller
            .shared
            .wake
            .wait_timeout_while(queue, Duration::from_secs(3), |q| {
                controller.shared.ring.len() == 0 && q.failure.is_none() && !q.eof
            })
            .unwrap();
        assert!(!timeout.timed_out());
        assert!(queue.failure.is_none(), "{:?}", queue.failure);
    }
    #[test]
    fn exact_pcm_boundary_is_published_with_final_block_even_when_ring_is_full() {
        for (frames, stereo) in [
            (1, false),
            (1, true),
            (BLOCK_SAMPLES / 2, false),
            (BLOCK_SAMPLES / 2, true),
            (BLOCK_SAMPLES / 2 + 1, true),
            (BLOCKS * BLOCK_SAMPLES / 2, true),
        ] {
            let dir = tempfile::tempdir().unwrap();
            let cache = crate::CacheManager::open(dir.path().join("cache"), 200_000).unwrap();
            let prepare = |name: &str, frames: usize, sign: i16, stereo: bool| {
                let mut bytes = wav(frames * if stereo { 2 } else { 1 });
                if stereo {
                    bytes[22..24].copy_from_slice(&2u16.to_le_bytes());
                    bytes[28..32].copy_from_slice(&192_000u32.to_le_bytes());
                    bytes[32..34].copy_from_slice(&4u16.to_le_bytes());
                }
                // Use distinct nonzero consecutive frames to expose a lost
                // or duplicated sample, including a stereo channel shift.
                let expected: Vec<_> = bytes[44..]
                    .chunks_exact_mut(2)
                    .enumerate()
                    .flat_map(|(i, sample)| {
                        let value = sign * (1 + (i % 8191) as i16);
                        sample.copy_from_slice(&value.to_le_bytes());
                        std::iter::repeat_n(f32::from(value) / 32768.0, if stereo { 1 } else { 2 })
                    })
                    .collect();
                let path = dir.path().join(name);
                std::fs::write(&path, &bytes).unwrap();
                let lease = cache
                    .insert(
                        name.into(),
                        &path,
                        &hex::encode(Sha256::digest(&bytes)),
                        false,
                    )
                    .unwrap();
                let (controller, source) =
                    PcmController::start(PlaybackInput::Cached(lease), 0).unwrap();
                (controller, source, expected)
            };
            let (first, source, mut expected) = prepare("first.wav", frames, 1, stereo);
            let (second, next, tail) = prepare("next.wav", 13, -1, !stereo);
            expected.extend(tail);
            // Hold both producer locks throughout consumption. Even an EOF
            // exactly at capacity must be known without another decoder turn.
            let wait_eof = |controller: &PcmController| {
                let queue = controller.shared.queue.lock().unwrap();
                let (queue, timeout) = controller
                    .shared
                    .wake
                    .wait_timeout_while(queue, Duration::from_secs(3), |q| {
                        !q.eof && q.failure.is_none()
                    })
                    .unwrap();
                assert!(
                    !timeout.timed_out(),
                    "EOF not published for {frames} frames"
                );
                assert!(queue.eof && queue.failure.is_none());
            };
            wait_eof(&first);
            wait_eof(&second);
            let _first_queue = first.shared.queue.lock().unwrap();
            let _second_queue = second.shared.queue.lock().unwrap();
            let fence = Arc::new(AtomicU8::new(BOUNDARY_PENDING));
            let actual: Vec<_> = PcmSequence::new(source, Some((next, fence.clone())))
                .take(expected.len() + 1)
                .collect();
            assert_eq!(actual, expected, "PCM differs at {frames} frames");
            assert_eq!(fence.load(Ordering::Acquire), BOUNDARY_ADOPTED);
            assert_eq!(first.underruns(), 0);
            assert_eq!(second.underruns(), 0);
            assert_eq!(
                first.shared.listened_samples.load(Ordering::Relaxed),
                (frames * 2) as u64
            );
            assert_eq!(second.shared.listened_samples.load(Ordering::Relaxed), 26);
        }
    }
    fn next_audio(controller: &PcmController, source: &mut PcmSource) -> f32 {
        let deadline = std::time::Instant::now() + Duration::from_secs(3);
        loop {
            let before = controller.shared.position_samples();
            let sample = source.next().unwrap_or_else(|| {
                panic!(
                    "early EOF: failure={:?}, consumed={before}",
                    controller.failure()
                )
            });
            if controller.shared.position_samples() != before {
                return sample;
            }
            assert!(
                std::time::Instant::now() < deadline,
                "decoder did not supply PCM"
            );
            std::thread::yield_now();
        }
    }
    #[test]
    fn producer_decodes_real_audio_with_bounded_queue_and_retains_cache_lease() {
        let (_dir, cache, input) = input();
        let (controller, mut source) = PcmController::start(input, 1000).unwrap();
        wait_block(&controller);
        assert_eq!(next_audio(&controller, &mut source), 0.25);
        assert!(controller.shared.ring.len() <= BLOCKS);
        assert_eq!(cache.clear_unpinned().unwrap(), 0);
        drop(source);
        drop(controller);
        // Decoder cleanup now runs on the bounded reaper so switching tracks
        // doesn't block. The lease remains pinned until that worker exits.
        let deadline = std::time::Instant::now() + Duration::from_secs(3);
        loop {
            if cache.clear_unpinned().unwrap() > 0 {
                break;
            }
            assert!(
                std::time::Instant::now() < deadline,
                "decoder lease was not released"
            );
            std::thread::sleep(Duration::from_millis(5));
        }
    }
    #[test]
    fn initial_position_decodes_from_saved_offset_before_first_audible_sample() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("two-tones.wav");
        let mut bytes = wav(48_000);
        for sample in bytes[44 + 24_000 * 2..].as_chunks_mut::<2>().0 {
            *sample = (-8192i16).to_le_bytes();
        }
        File::create(&path).unwrap().write_all(&bytes).unwrap();
        let cache = crate::CacheManager::open(dir.path().join("cache"), 200_000).unwrap();
        let lease = cache
            .insert(
                "tone".into(),
                &path,
                &hex::encode(Sha256::digest(&bytes)),
                false,
            )
            .unwrap();
        let (controller, mut source) =
            PcmController::start_at(PlaybackInput::Cached(lease), 1000, 750).unwrap();
        assert_eq!(controller.position_ms(), 750);
        wait_block(&controller);
        assert_eq!(next_audio(&controller, &mut source), -0.25);
    }
    #[test]
    fn seek_discards_buffered_audio_and_updates_playback_position() {
        let (_dir, _cache, input) = input();
        let (controller, mut source) = PcmController::start(input, 1000).unwrap();
        wait_block(&controller);
        assert_eq!(next_audio(&controller, &mut source), 0.25);
        controller.seek(500).unwrap();
        assert_eq!(controller.position_ms(), 500);
        wait_block(&controller);
        assert_eq!(next_audio(&controller, &mut source), 0.25);
        assert_eq!(source.epoch, 1);
        assert!(controller.seek(1001).is_err());
        controller.stop();
        assert!(source.next().is_none());
    }
    #[test]
    fn listened_time_counts_pcm_only_across_seek_and_pause() {
        let (_dir, _cache, input) = input();
        let (controller, mut source) = PcmController::start_at(input, 1000, 400).unwrap();
        assert_eq!(controller.position_ms(), 400);
        assert_eq!(controller.listened_ms(), 0);
        wait_block(&controller);
        for _ in 0..96 {
            next_audio(&controller, &mut source);
        }
        assert_eq!(controller.listened_ms(), 1);
        controller.seek(700).unwrap();
        assert_eq!(controller.listened_ms(), 1);
        assert_eq!(controller.position_ms(), 700);
        wait_block(&controller);
        for _ in 0..96 {
            next_audio(&controller, &mut source);
        }
        assert_eq!(controller.listened_ms(), 2);
        let mut paused = source.pausable(true);
        for _ in 0..960 {
            assert_eq!(paused.next(), Some(0.0));
        }
        assert_eq!(controller.listened_ms(), 2);
        paused.set_paused(false);
        for _ in 0..96 {
            assert_eq!(paused.next(), Some(0.25));
        }
        assert_eq!(controller.listened_ms(), 3);
    }
    #[test]
    fn adaptive_refill_waits_for_reserve_and_drains_short_terminal_tail() {
        let (_dir, _cache, input) = input();
        let (controller, mut source) = PcmController::start(input, 1000).unwrap();
        let _queue = controller.shared.queue.lock().unwrap();
        let ring = &controller.shared.ring;
        ring.discard();
        ring.push(0, &[0.25, 0.5]);
        assert_eq!(source.next(), Some(0.25));
        assert_eq!(source.next(), Some(0.5));
        assert_eq!(source.next(), Some(0.0));
        assert_eq!(source.next(), Some(0.0));
        assert_eq!(controller.underruns(), 1);
        ring.push(0, &[0.75, 0.5]);
        assert_eq!(source.next(), Some(0.0));
        assert_eq!(source.next(), Some(0.0));
        ring.push(0, &[0.25, 0.5]);
        assert_eq!(source.next(), Some(0.75));
        assert_eq!(source.next(), Some(0.5));
        assert_eq!(source.next(), Some(0.25));
        assert_eq!(source.next(), Some(0.5));
        assert_eq!(source.next(), Some(0.0));
        assert_eq!(source.next(), Some(0.0));
        assert_eq!(controller.underruns(), 2);
        ring.push(0, &[0.125, 0.25]);
        controller
            .shared
            .terminal_sequence
            .store(ring.write.load(Ordering::Relaxed), Ordering::Relaxed);
        controller.shared.terminal_epoch.store(0, Ordering::Release);
        assert_eq!(source.next(), Some(0.125));
        assert_eq!(source.next(), Some(0.25));
        assert_eq!(source.next(), None);
    }
    #[test]
    fn callback_does_not_wait_for_decoder_lock_or_advance_position_on_silence() {
        let (_dir, _cache, input) = input();
        let (controller, mut source) = PcmController::start(input, 1000).unwrap();
        let queue = controller.shared.queue.lock().unwrap();
        controller.shared.ring.discard();
        assert_eq!(controller.underruns(), 0);
        assert_eq!(source.next(), Some(0.0));
        assert_eq!(controller.underruns(), 0);
        controller.shared.buffering.store(false, Ordering::Release);
        // A stereo underrun completes the current frame with silence. The
        // first follow-up sample may be that zero-filled right channel.
        for _ in 0..4 {
            assert_eq!(source.next(), Some(0.0));
        }
        assert_eq!(controller.underruns(), 1);
        assert_eq!(source.next(), Some(0.0));
        assert_eq!(controller.underruns(), 1);
        drop(queue);
        assert_eq!(controller.position_ms(), 0);
        assert_eq!(controller.listened_ms(), 0);
    }
    async fn remote_input(
        bytes: &[u8],
    ) -> (tempfile::TempDir, vault_testkit::FakeServer, PlaybackInput) {
        use vault_telegram::Telegram;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("stream.audio");
        std::fs::write(&path, bytes).unwrap();
        let chat = vault_domain::ChatId::new(-100).unwrap();
        let server = vault_testkit::FakeServer::new(chat, vault_domain::UserId::new(42).unwrap());
        let telegram = server.client().unwrap();
        let file = telegram
            .send_document(chat, path, String::new(), &CancellationToken::new())
            .await
            .unwrap()
            .file
            .unwrap();
        let remote = crate::RemoteStream::new(telegram, file).unwrap();
        (dir, server, PlaybackInput::Remote(remote))
    }
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn remote_pcm_starts_before_complete_download_and_seeks_across_ranges() {
        let (_dir, server, input) = remote_input(&wav(48_000 * 30)).await;
        let (controller, mut source) = PcmController::start(input, 30_000).unwrap();
        wait_block(&controller);
        assert_eq!(next_audio(&controller, &mut source), 0.25);
        assert!(server.download_calls().unwrap() < 11);
        controller.seek(25_000).unwrap();
        wait_block(&controller);
        assert_eq!(next_audio(&controller, &mut source), 0.25);
        assert_eq!(controller.position_ms(), 25_000);
        controller.seek(1000).unwrap();
        wait_block(&controller);
        assert_eq!(next_audio(&controller, &mut source), 0.25);
        assert_eq!(controller.position_ms(), 1000);
    }
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn stopping_during_remote_probe_cancels_worker_without_waiting_for_network() {
        let (_dir, server, input) = remote_input(&wav(48_000 * 30)).await;
        server
            .set_faults(vault_testkit::Faults {
                download_delay_ms: 60_000,
                ..Default::default()
            })
            .unwrap();
        let (controller, mut source) = PcmController::start(input, 30_000).unwrap();
        tokio::time::timeout(Duration::from_secs(2), async {
            while server.download_calls().unwrap() == 0 {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        assert_eq!(source.next(), Some(0.0));
        assert_eq!(controller.position_ms(), 0);
        tokio::time::timeout(
            Duration::from_secs(2),
            tokio::task::spawn_blocking(move || drop(controller)),
        )
        .await
        .unwrap()
        .unwrap();
        assert!(source.next().is_none());
    }
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn permanent_network_failure_is_reported_instead_of_clean_eof() {
        let (_dir, server, input) = remote_input(&wav(48_000)).await;
        server
            .set_faults(vault_testkit::Faults {
                offline: true,
                ..Default::default()
            })
            .unwrap();
        let (controller, mut source) = PcmController::start(input, 1000).unwrap();
        let queue = controller.shared.queue.lock().unwrap();
        let (queue, timeout) = controller
            .shared
            .wake
            .wait_timeout_while(queue, Duration::from_secs(3), |queue| {
                queue.failure.is_none()
            })
            .unwrap();
        assert!(!timeout.timed_out());
        assert!(queue.failure.is_some());
        assert!(!queue.eof);
        drop(queue);
        assert!(source.next().is_none());
    }
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn remote_decoder_accepts_import_formats_and_seeks() {
        for name in [
            "tone.mp3",
            "tone.flac",
            "tone.m4a",
            "tone.ogg",
            "tone.aac",
            "tone.aiff",
            "tone-alac.m4a",
            "tone.opus",
        ] {
            let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
                .join("../../spec/test-vectors/audio")
                .join(name);
            let bytes = std::fs::read(path).unwrap();
            let (_dir, _server, input) = remote_input(&bytes).await;
            let (controller, mut source) = PcmController::start(input, 250).unwrap();
            wait_block(&controller);
            // AAC may begin with encoder-delay silence; inspect beyond it.
            let samples: Vec<_> = (0..4096)
                .map(|_| next_audio(&controller, &mut source))
                .collect();
            assert!(samples.iter().any(|sample| sample.abs() > 0.001), "{name}");
            controller.seek(100).unwrap();
            wait_block(&controller);
            assert!(next_audio(&controller, &mut source).is_finite(), "{name}");
        }
    }
}
