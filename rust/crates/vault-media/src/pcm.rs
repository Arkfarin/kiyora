//! Decoder producer and nonblocking PCM consumer. Network, filesystem and codec
//! work stay on a dedicated thread, never inside Source::next on the mixer.
use crate::{
    CacheLease, PlaybackError, RemoteStream,
    equalizer::{EqualizerDsp, EqualizerShared},
};
use ebur128::{EbuR128, Mode};
use rodio::Source;
use std::{
    fs::File,
    io::{self, BufReader, Read, Seek, SeekFrom},
    sync::{
        Arc, Condvar, Mutex, OnceLock,
        atomic::{AtomicBool, AtomicU8, AtomicU32, AtomicU64, AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};
use tokio_util::sync::CancellationToken;
mod loudness;
mod opus;
pub(crate) mod waveform;

const CHANNELS: u16 = 2;
const RATE: u32 = 48_000;
const BLOCK_SAMPLES: usize = 4096;
const BLOCKS: usize = 8;
pub(crate) const MAX_CROSSFADE_MS: u32 = 5_000;
// The physical ring never changes on the mixer. Keep the ordinary 8-block
// logical limit unless a fade is enabled. Two extra blocks cover a partially
// consumed outgoing block and the incoming conservative reserve calculation.
const MAX_FADE_FRAMES: usize = MAX_CROSSFADE_MS as usize * RATE as usize / 1000;
const MAX_RESERVE_BLOCKS: usize = (MAX_FADE_FRAMES * CHANNELS as usize).div_ceil(BLOCK_SAMPLES) + 2;
// Power-of-two physical capacity keeps cursor-to-slot mapping correct even
// when the wrapping usize sequence rolls over, and makes hot indexing cheap.
const MAX_BLOCKS: usize = MAX_RESERVE_BLOCKS.next_power_of_two();
fn reserve_blocks(frames: usize) -> usize {
    ((frames.min(MAX_FADE_FRAMES) * CHANNELS as usize).div_ceil(BLOCK_SAMPLES) + 2).max(BLOCKS)
}
const GAIN_SLEW: f32 = 1.0 / 4800.0;
const TARGET_LOUDNESS_LUFS: f64 = -18.0;
const PEAK_CEILING: f64 = 0.8912509381337456; // -1 dBFS / dBTP
const LOUDNESS_ANALYSIS_SAMPLES: usize = 3 * RATE as usize * CHANNELS as usize;
const LOUDNESS_CHECK_SAMPLES: usize = RATE as usize * CHANNELS as usize / 2;

/// Analyze the first three seconds of decoded PCM on the decoder thread.
/// EBU R128 uses K-weighting and gating, unlike the previous one-block RMS
/// estimate. Measurements are incremental so playback startup never waits for
/// a full-track analysis; no allocations or analysis run on the audio callback.
struct LoudnessAnalyzer {
    meter: Option<EbuR128>,
    sampled: usize,
    next_check: usize,
}

impl LoudnessAnalyzer {
    fn new() -> Self {
        Self {
            meter: EbuR128::new(u32::from(CHANNELS), RATE, Mode::I | Mode::SAMPLE_PEAK).ok(),
            sampled: 0,
            next_check: LOUDNESS_CHECK_SAMPLES,
        }
    }

    fn update(&mut self, samples: &[f32]) -> Option<f32> {
        if self.sampled >= LOUDNESS_ANALYSIS_SAMPLES {
            return None;
        }
        let len = samples.len().min(LOUDNESS_ANALYSIS_SAMPLES - self.sampled)
            / usize::from(CHANNELS)
            * usize::from(CHANNELS);
        if len == 0 {
            return None;
        }
        let meter = self.meter.as_mut()?;
        if meter.add_frames_f32(&samples[..len]).is_err() {
            self.meter = None;
            return None;
        }
        self.sampled += len;
        if self.sampled < self.next_check {
            return None;
        }
        self.next_check = self.next_check.saturating_add(LOUDNESS_CHECK_SAMPLES);
        let lufs = meter.loudness_global().ok()?;
        if !lufs.is_finite() || lufs < -70.0 {
            return None;
        }
        let mut peak = 0.0_f64;
        for channel in 0..u32::from(CHANNELS) {
            peak = peak.max(meter.sample_peak(channel).ok()?);
        }
        loudness::gain_for(lufs, peak)
    }
}

#[derive(Default)]
pub(crate) struct AudioEffects(AtomicU32, pub(crate) EqualizerShared);
impl AudioEffects {
    pub(crate) fn set(&self, crossfade_ms: u32, normalization: bool) {
        self.0.store(
            crossfade_ms.min(MAX_CROSSFADE_MS) | ((normalization as u32) << 31),
            Ordering::Release,
        );
    }
    pub(crate) fn get(&self) -> (usize, bool) {
        let value = self.0.load(Ordering::Acquire);
        (
            ((value & 0x7fff_ffff) as usize * RATE as usize / 1000).min(MAX_FADE_FRAMES),
            value >> 31 != 0,
        )
    }
}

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
    epoch: AtomicU64,
    len: AtomicUsize,
    peak_gain: AtomicU32,
}
struct PcmRing {
    slots: Box<[RingSlot]>,
    samples: Box<[AtomicU32]>,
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
            slots: (0..MAX_BLOCKS)
                .map(|_| RingSlot {
                    epoch: AtomicU64::new(0),
                    len: AtomicUsize::new(0),
                    peak_gain: AtomicU32::new(2.0f32.to_bits()),
                })
                .collect(),
            samples: (0..MAX_BLOCKS * BLOCK_SAMPLES)
                .map(|_| AtomicU32::new(0))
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
            .min(MAX_BLOCKS)
    }
    fn slot(&self, sequence: usize) -> &RingSlot {
        &self.slots[sequence % MAX_BLOCKS]
    }
    fn samples(&self, sequence: usize) -> &[AtomicU32] {
        let offset = (sequence % MAX_BLOCKS) * BLOCK_SAMPLES;
        &self.samples[offset..offset + BLOCK_SAMPLES]
    }
    // Only the producer publishes a block, under the control mutex. Release
    // publishes all sample bits and metadata to the acquiring consumer.
    fn push(&self, epoch: u64, block: &[f32]) {
        let sequence = self.write.load(Ordering::Relaxed);
        debug_assert!(self.len() < MAX_BLOCKS);
        debug_assert!(!block.is_empty() && block.len() <= BLOCK_SAMPLES);
        let slot = self.slot(sequence);
        let mut peak = 0.0_f32;
        for (target, sample) in self.samples(sequence).iter().zip(block) {
            peak = peak.max(sample.abs());
            target.store(sample.to_bits(), Ordering::Release);
        }
        // Compute once off the mixer, without touching the audio samples.
        // A loud future block must not clip just because a prefix was quiet.
        let peak_gain = ((PEAK_CEILING as f32) / peak).min(2.0);
        slot.peak_gain.store(peak_gain.to_bits(), Ordering::Release);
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
    reserve_blocks: AtomicUsize,
    wake: Condvar,
    stopped: AtomicBool,
    paused: AtomicBool,
    epoch: AtomicU64,
    terminal_epoch: AtomicU64,
    terminal_sequence: AtomicUsize,
    terminal_samples: AtomicU64,
    loudness_gain: AtomicU32,
    full_loudness_gain: AtomicU32, // zero means no verified full-file result
    analysis_requested: AtomicBool,
    analysis_pending: AtomicBool,
    analysis_failed: AtomicBool,
    normalization_requested: AtomicBool,
    clean_end_epoch: AtomicU64,
    consumed_epoch: AtomicU64,
    consumed_samples: AtomicU64,
    listened_samples: AtomicU64,
    underruns: AtomicU64,
    #[cfg(test)]
    worker_wakes: AtomicU64,
    buffering: AtomicBool,
    duration_ms: u64,
    lifetime: CancellationToken,
}
/// Owning controller. Drop cancels network reads and transfers decoder cleanup
/// to a single bounded reaper, so Next/Previous never waits for a decoder join.
pub(crate) struct PcmController {
    shared: Arc<Shared>,
    worker: Option<std::thread::JoinHandle<()>>,
    local_analysis: Option<CacheLease>,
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
    gain: f32,
    block_peak_gain: f32,
    frame_normalization: bool,
    normalization_requested: bool,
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
        let local_analysis = match &input {
            PlaybackInput::Cached(lease) => lease.duplicate(),
            PlaybackInput::Remote(_) => None,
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
            reserve_blocks: AtomicUsize::new(BLOCKS),
            wake: Condvar::new(),
            stopped: AtomicBool::new(false),
            paused: AtomicBool::new(false),
            epoch: AtomicU64::new(0),
            terminal_epoch: AtomicU64::new(u64::MAX),
            terminal_sequence: AtomicUsize::new(0),
            terminal_samples: AtomicU64::new(0),
            loudness_gain: AtomicU32::new(1.0f32.to_bits()),
            full_loudness_gain: AtomicU32::new(0),
            analysis_requested: AtomicBool::new(false),
            analysis_pending: AtomicBool::new(false),
            analysis_failed: AtomicBool::new(false),
            normalization_requested: AtomicBool::new(false),
            clean_end_epoch: AtomicU64::new(u64::MAX),
            consumed_epoch: AtomicU64::new(0),
            consumed_samples: AtomicU64::new(0),
            listened_samples: AtomicU64::new(0),
            underruns: AtomicU64::new(0),
            #[cfg(test)]
            worker_wakes: AtomicU64::new(0),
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
                local_analysis,
            },
            source,
        ))
    }
    /// Control-thread only. Decreasing the target drains existing PCM without
    /// discarding it or moving either cursor; producer waits for room.
    pub(crate) fn set_fade_reserve(&self, frames: usize) {
        // A paused worker can wait indefinitely; hold the predicate mutex
        // when changing a reserve that may require further decoding.
        let _queue = self.shared.queue.lock();
        self.shared
            .reserve_blocks
            .store(reserve_blocks(frames), Ordering::Release);
        self.shared.wake.notify_all();
    }
    /// Audio-control thread only. No work is scheduled for remote inputs
    /// or while normalization is disabled.
    pub(crate) fn set_normalization_analysis(&self, enabled: bool) {
        self.shared
            .analysis_requested
            .store(enabled, Ordering::Release);
        self.shared
            .normalization_requested
            .store(enabled, Ordering::Release);
        self.ensure_normalization_analysis();
    }

    /// Called on the existing non-realtime progress tick. A saturated queue
    /// or an off/on toggle can be retried without adding a periodic thread.
    pub(crate) fn ensure_normalization_analysis(&self) {
        if self.shared.analysis_requested.load(Ordering::Acquire)
            && let Some(lease) = &self.local_analysis
        {
            loudness::schedule(lease, &self.shared);
        }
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
    /// Audio-control thread only. A paused decoder may fill its bounded
    /// reserve once, then park until playback, seek or shutdown notifies it.
    pub(crate) fn set_paused(&self, paused: bool) {
        // Match the producer's condvar mutex, so resume notification cannot
        // race between its condition check and wait registration.
        let _queue = self.shared.queue.lock();
        if self.shared.paused.swap(paused, Ordering::AcqRel) != paused {
            self.shared.wake.notify_all();
        }
    }
}
fn stop(shared: &Shared) {
    // Synchronize shutdown with the producer's indefinite EOF/pause wait.
    let queue = shared.queue.lock();
    shared.stopped.store(true, Ordering::Release);
    shared.wake.notify_all();
    drop(queue);
    shared.lifetime.cancel();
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
            self.block_peak_gain = 2.0;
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
                let peak_gain = f32::from_bits(slot.peak_gain.load(Ordering::Acquire));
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
                self.block_peak_gain = peak_gain;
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
            self.shared.ring.samples(block.sequence)[block.offset].load(Ordering::Acquire),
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
            gain: 1.0,
            block_peak_gain: 2.0,
            frame_normalization: false,
            normalization_requested: false,
        }
    }

    fn clean_remaining(&self) -> Option<usize> {
        let epoch = self.shared.epoch.load(Ordering::Acquire);
        if self.epoch != epoch
            || self.shared.clean_end_epoch.load(Ordering::Acquire) != epoch
            || self.shared.terminal_epoch.load(Ordering::Acquire) != epoch
            || self.shared.terminal_sequence.load(Ordering::Acquire)
                != self.shared.ring.write.load(Ordering::Acquire)
            || self.shared.stopped.load(Ordering::Acquire)
        {
            return None;
        }
        usize::try_from(
            self.shared
                .terminal_samples
                .load(Ordering::Acquire)
                .checked_sub(self.consumed)?,
        )
        .ok()
    }

    fn effect_sample(&mut self, normalize: bool) -> Option<f32> {
        // One release store per effect toggle, not per sample. Skip EBU R128
        // entirely when the effect is disabled, including after toggling off.
        if normalize != self.normalization_requested {
            self.shared
                .normalization_requested
                .store(normalize, Ordering::Release);
            self.normalization_requested = normalize;
        }
        // Update gain once per stereo frame. Disabled steady state is bit exact.
        if self.phase == 0 {
            self.frame_normalization = normalize;
            let target = if normalize {
                {
                    let full = self.shared.full_loudness_gain.load(Ordering::Acquire);
                    f32::from_bits(if full != 0 {
                        full
                    } else {
                        self.shared.loudness_gain.load(Ordering::Acquire)
                    })
                }
            } else {
                1.0
            };
            self.gain += (target - self.gain).clamp(-GAIN_SLEW, GAIN_SLEW);
        }
        let sample = self.next()?;
        if self.frame_normalization {
            // Instant attenuation only when a new block would otherwise
            // exceed the safety ceiling; recovery retains the frame slew.
            // The block peak is shared by both channels.
            self.gain = self.gain.min(self.block_peak_gain);
        }
        if self.frame_normalization || self.gain != 1.0 {
            Some(if sample.is_finite() {
                (sample * self.gain).clamp(-1.0, 1.0)
            } else {
                0.0
            })
        } else {
            Some(sample)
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
    sleep_gate: AtomicU64,
}

// One atomic decision arbitrates timer arming and audio adoption. A hold is
// reversible without burning the one-shot successor token. The upper bits
// change on every transition: a callback that observed EOF before a seek
// cannot claim the new generation's re-armed boundary (ABA).
const GATE_OPEN: u64 = 0;
const GATE_ARMED: u64 = 1;
const GATE_CLAIMED: u64 = 2;
const GATE_HELD: u64 = 3;
const GATE_PAUSED: u64 = 4;
const GATE_SEEKING: u64 = 5;
const GATE_MASK: u64 = 7;

fn next_gate(previous: u64, state: u64) -> u64 {
    (previous & !GATE_MASK).wrapping_add(GATE_MASK + 1) | state
}

impl BoundarySlot {
    fn gate(&self) -> u64 {
        self.sleep_gate.load(Ordering::Acquire)
    }
    fn transition_gate(&self, previous: u64, state: u64) -> bool {
        self.sleep_gate
            .compare_exchange(
                previous,
                next_gate(previous, state),
                Ordering::AcqRel,
                Ordering::Acquire,
            )
            .is_ok()
    }
    // Only the control side retries. The callback attempts each transition
    // once and emits a silent frame if the control side won.
    fn change_gate(&self, allowed: impl Fn(u64) -> bool, state: u64) -> bool {
        loop {
            let previous = self.gate();
            if !allowed(previous & GATE_MASK) {
                return false;
            }
            if self.transition_gate(previous, state) {
                return true;
            }
        }
    }
    pub(crate) fn arm_sleep(&self) -> bool {
        !self.closed.load(Ordering::Acquire)
            && (self.change_gate(|state| state == GATE_OPEN, GATE_ARMED)
                || self.gate() & GATE_MASK == GATE_ARMED)
    }
    pub(crate) fn disarm_sleep(&self) {
        // A pending hold is not a committed pause. Cancellation/replacement
        // wins if the worker has not yet acknowledged the hold.
        self.change_gate(|state| matches!(state, GATE_ARMED | GATE_HELD), GATE_OPEN);
    }
    pub(crate) fn acknowledge_sleep(&self) -> bool {
        self.change_gate(|state| state == GATE_HELD, GATE_PAUSED)
    }
    pub(crate) fn sleep_held(&self) -> bool {
        matches!(self.gate() & GATE_MASK, GATE_HELD | GATE_PAUSED)
    }
    pub(crate) fn release_sleep(&self) {
        self.change_gate(|state| matches!(state, GATE_HELD | GATE_PAUSED), GATE_OPEN);
    }
    pub(crate) fn begin_seek(&self) {
        self.change_gate(
            |state| matches!(state, GATE_OPEN | GATE_ARMED | GATE_HELD | GATE_PAUSED),
            GATE_SEEKING,
        );
    }
    pub(crate) fn finish_seek(&self, armed: bool) {
        self.change_gate(
            |state| state == GATE_SEEKING,
            if armed { GATE_ARMED } else { GATE_OPEN },
        );
    }
    fn claim_overlap(&self) -> bool {
        let previous = self.gate();
        previous & GATE_MASK == GATE_OPEN && self.transition_gate(previous, GATE_CLAIMED)
    }
    fn abandon_overlap(&self) {
        let previous = self.gate();
        // No control operation may modify a claimed boundary.
        self.transition_gate(previous, GATE_OPEN);
    }
    // False means produce one silent frame and retry, either because a hold
    // won or because a concurrent arming/cancellation changed the gate.
    fn claim_end(&self, previous: u64, clean: bool) -> bool {
        match previous & GATE_MASK {
            GATE_OPEN => self.transition_gate(previous, GATE_CLAIMED),
            GATE_ARMED if clean => {
                self.transition_gate(previous, GATE_HELD);
                false
            }
            GATE_ARMED => self.transition_gate(previous, GATE_CLAIMED),
            _ => false,
        }
    }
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
    effects: Arc<AudioEffects>,
    overlap: Option<Overlap>,
    equalizer: EqualizerDsp,
    boundary_silence: usize,
}

struct Overlap {
    outgoing: PcmSource,
    token: BoundaryToken,
    incoming_epoch: u64,
    total_frames: usize,
    samples: usize,
}

impl PcmSequence {
    #[cfg(test)]
    pub(crate) fn dynamic(current: PcmSource, slot: Arc<BoundarySlot>) -> Self {
        Self::with_effects(current, slot, Arc::new(AudioEffects::default()))
    }

    pub(crate) fn with_effects(
        current: PcmSource,
        slot: Arc<BoundarySlot>,
        effects: Arc<AudioEffects>,
    ) -> Self {
        Self {
            current,
            slot,
            ended: false,
            effects,
            overlap: None,
            equalizer: EqualizerDsp::default(),
            boundary_silence: 0,
        }
    }

    fn finish_overlap(&mut self) {
        if let Some(overlap) = self.overlap.take() {
            let token = overlap.token.clone();
            drop(overlap);
            token.switched.store(true, Ordering::Release);
        }
    }

    fn try_overlap(&mut self, requested: usize) {
        if requested < 2 || self.current.phase != 0 || self.overlap.is_some() {
            return;
        }
        let Some(remaining) = self.current.clean_remaining() else {
            return;
        };
        if remaining % CHANNELS as usize != 0 {
            return;
        }
        let frames = remaining / CHANNELS as usize;
        if frames < 2 || frames > requested {
            return;
        }
        let Some(next) = self.slot.successor.get() else {
            return;
        };
        if self.current.epoch != next.predecessor_epoch
            || self.current.shared.epoch.load(Ordering::Acquire) != next.predecessor_epoch
            || next.shared.stopped.load(Ordering::Acquire)
            || next.shared.epoch.load(Ordering::Acquire) != 0
        {
            return;
        }
        // The last ring block may be partial. Count only definitely published
        // full blocks, or the exact clean terminal count for short tracks.
        let blocks = next.shared.ring.len();
        if next.shared.terminal_epoch.load(Ordering::Acquire) == 0
            && next.shared.clean_end_epoch.load(Ordering::Acquire) != 0
        {
            return;
        }
        let reserve = if next.shared.clean_end_epoch.load(Ordering::Acquire) == 0
            && next.shared.terminal_sequence.load(Ordering::Acquire)
                == next.shared.ring.write.load(Ordering::Acquire)
        {
            next.shared.terminal_samples.load(Ordering::Acquire) as usize
        } else {
            blocks.saturating_sub(1) * BLOCK_SAMPLES
        };
        // Keep at least one frame beyond the overlap; never swallow a short
        // successor completely or deliberately introduce incoming starvation.
        if reserve < remaining + CHANNELS as usize {
            return;
        }
        if !self.slot.claim_overlap() {
            return;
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
            self.slot.abandon_overlap();
            return;
        }
        let token = next.token.clone();
        let incoming = PcmSource::new(next.shared.clone(), next.initial_blocks);
        let slot = next.next_slot.clone();
        let outgoing = std::mem::replace(&mut self.current, incoming);
        self.slot.closed.store(true, Ordering::Release);
        self.slot = slot;
        self.overlap = Some(Overlap {
            outgoing,
            token,
            incoming_epoch: 0,
            total_frames: frames,
            samples: 0,
        });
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
        let sample = self.next_raw()?;
        Some(self.equalizer.process(&self.effects.1, sample))
    }
}

impl PcmSequence {
    fn next_raw(&mut self) -> Option<f32> {
        if self.ended {
            return None;
        }
        // Complete the whole silent stereo frame even if resume/seek releases
        // the hold between its two samples.
        if self.boundary_silence > 0 {
            self.boundary_silence -= 1;
            return Some(0.0);
        }
        if matches!(
            self.slot.gate() & GATE_MASK,
            GATE_HELD | GATE_PAUSED | GATE_SEEKING
        ) {
            self.boundary_silence = usize::from(CHANNELS) - 1;
            return Some(0.0);
        }
        let (fade_frames, normalize) = self.effects.get();
        if self.overlap.is_none() {
            self.try_overlap(fade_frames);
        }
        if let Some(overlap) = &self.overlap
            && (self.current.shared.stopped.load(Ordering::Acquire)
                || self.current.shared.epoch.load(Ordering::Acquire) != overlap.incoming_epoch
                || overlap.outgoing.shared.stopped.load(Ordering::Acquire))
        {
            self.finish_overlap();
        }
        if let Some(overlap) = &mut self.overlap {
            let incoming = self.current.effect_sample(normalize);
            let outgoing = overlap.outgoing.effect_sample(normalize).unwrap_or(0.0);
            let frame = overlap.samples / CHANNELS as usize;
            let alpha = frame as f32 / (overlap.total_frames - 1) as f32;
            overlap.samples += 1;
            let done =
                overlap.samples == overlap.total_frames * CHANNELS as usize || incoming.is_none();
            let sample =
                incoming.map(|sample| (outgoing * (1.0 - alpha) + sample * alpha).clamp(-1.0, 1.0));
            if done {
                self.finish_overlap();
            }
            if sample.is_some() {
                return sample;
            }
        }
        let gate = self.slot.gate();
        if let Some(sample) = self.current.effect_sample(normalize) {
            return Some(sample);
        }
        let clean = self.current.clean_remaining() == Some(0) && self.current.phase == 0
            // A seek straight to EOF is not natural completion of audible PCM.
            && (self.current.epoch == 0 || self.current.consumed != 0);
        if !self.slot.claim_end(gate, clean) {
            self.boundary_silence = usize::from(CHANNELS) - 1;
            return Some(0.0);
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
        self.current.effect_sample(normalize)
    }
}

impl Drop for PcmSequence {
    fn drop(&mut self) {
        self.slot.close();
        self.finish_overlap();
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
    let mut loudness = None;
    let mut loudness_epoch = u64::MAX;
    let mut prefix_measured = false;
    let mut decoder = None;
    let mut lookahead = None;
    let mut block = Vec::with_capacity(BLOCK_SAMPLES);
    let mut produced = 0u64;
    let mut last_consumed = shared.consumed_samples.load(Ordering::Relaxed);
    let mut last_consumption = Instant::now();
    loop {
        let (seek, cancel, epoch) = {
            let Ok(mut queue) = shared.queue.lock() else {
                return;
            };
            while !shared.stopped.load(Ordering::Acquire)
                && queue.seek.is_none()
                && (shared.ring.len() >= shared.reserve_blocks.load(Ordering::Acquire)
                    || queue.eof
                    || queue.failure.is_some())
            {
                if queue.eof || queue.failure.is_some() || shared.paused.load(Ordering::Acquire) {
                    // The terminal condition can only change through seek or
                    // stop. Both notify this condition variable from the
                    // control thread; no periodic wakeup is necessary.
                    queue = match shared.wake.wait(queue) {
                        Ok(queue) => queue,
                        Err(_) => return,
                    };
                } else {
                    // The realtime mixer must never take a lock or make an OS
                    // wake call on block release. Observe its atomic cursor
                    // instead. Eight PCM blocks cover ~341 ms; the short
                    // bounded wait reserves ample time to refill a streaming
                    // decoder when playback resumes after an idle period.
                    let consumed = shared.consumed_samples.load(Ordering::Relaxed);
                    if consumed != last_consumed {
                        last_consumed = consumed;
                        last_consumption = Instant::now();
                    }
                    let idle = last_consumption.elapsed() >= Duration::from_millis(120);
                    let wait = if idle {
                        Duration::from_millis(64)
                    } else {
                        Duration::from_millis(24)
                    };
                    queue = match shared.wake.wait_timeout(queue, wait) {
                        Ok((queue, _)) => queue,
                        Err(_) => return,
                    };
                }
                #[cfg(test)]
                shared.worker_wakes.fetch_add(1, Ordering::Relaxed);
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
                produced = 0;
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
        let measured_gain = if result.is_ok()
            && shared.normalization_requested.load(Ordering::Acquire)
            && shared.full_loudness_gain.load(Ordering::Acquire) == 0
        {
            if loudness_epoch != epoch {
                loudness = if prefix_measured {
                    None
                } else {
                    Some(LoudnessAnalyzer::new())
                };
                loudness_epoch = epoch;
            }
            loudness.as_mut().and_then(|meter| meter.update(&block))
        } else {
            None
        };
        let Ok(mut queue) = shared.queue.lock() else {
            return;
        };
        if epoch != shared.epoch.load(Ordering::Acquire) || cancel.is_cancelled() {
            continue;
        }
        if result.is_ok() {
            if let Some(gain) = measured_gain {
                prefix_measured = true;
                shared
                    .loudness_gain
                    .store(gain.to_bits(), Ordering::Release);
            }
            produced = produced.saturating_add(block.len() as u64);
        }
        match result {
            Ok(true) => {
                shared.terminal_samples.store(produced, Ordering::Relaxed);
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
                    .as_chunks_mut::<2>()
                    .0
                    .iter_mut()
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
    fn effect_tone(
        cache: &crate::CacheManager,
        dir: &std::path::Path,
        name: &str,
        frames: usize,
        sample: i16,
    ) -> (PcmController, PcmSource) {
        let mut bytes = wav(frames);
        for data in bytes[44..].as_chunks_mut::<2>().0 {
            data.copy_from_slice(&sample.to_le_bytes());
        }
        let path = dir.join(name);
        std::fs::write(&path, &bytes).unwrap();
        let lease = cache
            .insert(
                name.into(),
                &path,
                &hex::encode(Sha256::digest(&bytes)),
                false,
            )
            .unwrap();
        let (controller, source) = PcmController::start(PlaybackInput::Cached(lease), 0).unwrap();
        let queue = controller.shared.queue.lock().unwrap();
        let (queue, timeout) = controller
            .shared
            .wake
            .wait_timeout_while(queue, Duration::from_secs(3), |q| {
                !q.eof && q.failure.is_none()
            })
            .unwrap();
        assert!(!timeout.timed_out() && queue.eof && queue.failure.is_none());
        drop(queue);
        (controller, source)
    }

    fn patterned_sample(frame: usize, channel: usize, sign: i16) -> i16 {
        let value = 1024 + (frame % 8191) as i16;
        if channel == 0 {
            sign * value
        } else {
            -sign * (value / 2)
        }
    }

    fn patterned_tone(
        cache: &crate::CacheManager,
        dir: &std::path::Path,
        name: &str,
        frames: usize,
        sign: i16,
    ) -> (PcmController, PcmSource) {
        let mut bytes = wav(frames * 2);
        bytes[22..24].copy_from_slice(&2u16.to_le_bytes());
        bytes[28..32].copy_from_slice(&192_000u32.to_le_bytes());
        bytes[32..34].copy_from_slice(&4u16.to_le_bytes());
        for (i, sample) in bytes[44..].as_chunks_mut::<2>().0.iter_mut().enumerate() {
            sample.copy_from_slice(&patterned_sample(i / 2, i % 2, sign).to_le_bytes());
        }
        let path = dir.join(name);
        std::fs::write(&path, &bytes).unwrap();
        let lease = cache
            .insert(
                name.into(),
                &path,
                &hex::encode(Sha256::digest(&bytes)),
                false,
            )
            .unwrap();
        PcmController::start(PlaybackInput::Cached(lease), 0).unwrap()
    }

    fn await_pcm(controller: &PcmController, condition: impl Fn() -> bool) {
        let deadline = std::time::Instant::now() + Duration::from_secs(10);
        while !condition() {
            assert_eq!(controller.failure(), None);
            assert!(
                std::time::Instant::now() < deadline,
                "PCM reserve not published"
            );
            std::thread::sleep(Duration::from_millis(1));
        }
    }

    fn await_terminal(controller: &PcmController) {
        await_pcm(controller, || {
            let shared = &controller.shared;
            shared.clean_end_epoch.load(Ordering::Acquire) == shared.epoch.load(Ordering::Acquire)
                && shared.terminal_epoch.load(Ordering::Acquire)
                    == shared.epoch.load(Ordering::Acquire)
                && shared.terminal_sequence.load(Ordering::Acquire)
                    == shared.ring.write.load(Ordering::Acquire)
        });
    }

    fn raw_pattern(frame: usize, channel: usize, sign: i16) -> f32 {
        f32::from(patterned_sample(frame, channel, sign)) / 32768.0
    }

    #[test]
    fn physical_ring_cursor_rollover_keeps_every_slot_distinct() {
        let ring = PcmRing::new();
        let start = usize::MAX - MAX_BLOCKS / 2;
        ring.read.store(start, Ordering::Relaxed);
        ring.write.store(start, Ordering::Relaxed);
        for i in 0..MAX_BLOCKS {
            ring.push(0, &[i as f32]);
        }
        assert_eq!(ring.len(), MAX_BLOCKS);
        for i in 0..MAX_BLOCKS {
            let seq = start.wrapping_add(i);
            assert_eq!(
                f32::from_bits(ring.samples(seq)[0].load(Ordering::Acquire)),
                i as f32
            );
            assert!(ring.release(seq));
        }
        assert_eq!(ring.len(), 0);
        assert_eq!(
            ring.read.load(Ordering::Acquire),
            ring.write.load(Ordering::Acquire)
        );
    }

    #[test]
    fn one_and_five_second_crossfades_are_exact_across_ring_wrap() {
        for ms in [1000, 5000] {
            let dir = tempfile::tempdir().unwrap();
            let cache = crate::CacheManager::open(dir.path().join("cache"), 8_000_000).unwrap();
            let fade = ms as usize * RATE as usize / 1000;
            let prefix = 12 * BLOCK_SAMPLES / 2;
            let suffix = 1000;
            let (first, source) = patterned_tone(&cache, dir.path(), "a.wav", prefix + fade, 1);
            let (second, next) = patterned_tone(&cache, dir.path(), "b.wav", fade + suffix, -1);
            // Both producers initially obey the old eight-block default.
            for c in [&first, &second] {
                await_pcm(c, || c.shared.ring.len() == BLOCKS);
                assert_eq!(c.shared.reserve_blocks.load(Ordering::Acquire), BLOCKS);
                c.set_fade_reserve(fade);
            }
            await_pcm(&first, || first.shared.ring.len() == reserve_blocks(fade));
            await_terminal(&second);
            let slot = Arc::new(BoundarySlot::default());
            let token = BoundaryToken::new();
            assert!(slot.attach(next, 0, token.clone(), Arc::new(BoundarySlot::default())));
            let effects = Arc::new(AudioEffects::default());
            effects.set(ms, false);
            let mut seq = PcmSequence::with_effects(source, slot, effects);
            assert_eq!(cache.clear_unpinned().unwrap(), 0);
            for frame in 0..prefix {
                for channel in 0..2 {
                    assert_eq!(seq.next(), Some(raw_pattern(frame, channel, 1)));
                }
            }
            // Predecessor is longer than its ring. Wait for exact terminal
            // publication after wrapping, without consuming the overlap.
            await_terminal(&first);
            assert!(first.shared.ring.write.load(Ordering::Acquire) > reserve_blocks(fade));
            if ms == 5000 {
                assert!(first.shared.ring.write.load(Ordering::Acquire) > MAX_BLOCKS);
            }
            assert_eq!(token.state.load(Ordering::Acquire), BOUNDARY_PENDING);
            // Freeze producers, proving the complete overlap is already
            // resident and the mixer never touches their mutexes.
            let _a = first.shared.queue.lock().unwrap();
            let _b = second.shared.queue.lock().unwrap();
            for frame in 0..fade {
                let alpha = frame as f32 / (fade - 1) as f32;
                for channel in 0..2 {
                    let expected = raw_pattern(prefix + frame, channel, 1) * (1.0 - alpha)
                        + raw_pattern(frame, channel, -1) * alpha;
                    assert_eq!(
                        seq.next(),
                        Some(expected),
                        "{ms}ms frame {frame} channel {channel}"
                    );
                }
                if frame == 0 {
                    assert_eq!(token.state.load(Ordering::Acquire), BOUNDARY_ADOPTED);
                    assert!(!token.switched.load(Ordering::Acquire));
                    assert!(!token.cancel());
                    assert_eq!(cache.clear_unpinned().unwrap(), 0);
                }
            }
            assert!(token.switched.load(Ordering::Acquire));
            for frame in fade..fade + suffix {
                for channel in 0..2 {
                    assert_eq!(seq.next(), Some(raw_pattern(frame, channel, -1)));
                }
            }
            assert_eq!(seq.next(), None);
            assert_eq!(
                first.shared.listened_samples.load(Ordering::Relaxed),
                ((prefix + fade) * 2) as u64
            );
            assert_eq!(
                second.shared.listened_samples.load(Ordering::Relaxed),
                ((fade + suffix) * 2) as u64
            );
            assert_eq!(first.underruns(), 0);
            assert_eq!(second.underruns(), 0);
        }
    }

    #[test]
    fn long_fade_cancellation_and_predecessor_seek_never_consume_successor() {
        for seek in [false, true] {
            let dir = tempfile::tempdir().unwrap();
            let cache = crate::CacheManager::open(dir.path().join("cache"), 8_000_000).unwrap();
            let fade = MAX_FADE_FRAMES;
            let frames = fade + 1000;
            let (first, source) = patterned_tone(&cache, dir.path(), "a.wav", frames, 1);
            let (second, next) = patterned_tone(&cache, dir.path(), "b.wav", frames, -1);
            for c in [&first, &second] {
                c.set_fade_reserve(fade);
                await_terminal(c);
            }
            let slot = Arc::new(BoundarySlot::default());
            let token = BoundaryToken::new();
            assert!(slot.attach(next, 0, token.clone(), Arc::new(BoundarySlot::default())));
            let effects = Arc::new(AudioEffects::default());
            effects.set(MAX_CROSSFADE_MS, false);
            let mut seq = PcmSequence::with_effects(source, slot, effects);
            let start = if seek {
                first.seek(20).unwrap();
                await_terminal(&first);
                960
            } else {
                assert!(token.cancel());
                0
            };
            for frame in start..frames {
                for channel in 0..2 {
                    assert_eq!(seq.next(), Some(raw_pattern(frame, channel, 1)));
                }
            }
            assert_eq!(seq.next(), None);
            assert_eq!(token.state.load(Ordering::Acquire), BOUNDARY_CANCELLED);
            assert_eq!(second.shared.listened_samples.load(Ordering::Relaxed), 0);
        }
    }

    #[test]
    fn seeking_successor_mid_five_second_overlap_stops_outgoing_pcm() {
        let dir = tempfile::tempdir().unwrap();
        let cache = crate::CacheManager::open(dir.path().join("cache"), 8_000_000).unwrap();
        let fade = MAX_FADE_FRAMES;
        let prefix = 1000;
        let (first, source) = patterned_tone(&cache, dir.path(), "a.wav", prefix + fade, 1);
        let (second, next) = patterned_tone(&cache, dir.path(), "b.wav", prefix + fade, -1);
        for c in [&first, &second] {
            c.set_fade_reserve(fade);
            await_terminal(c);
        }
        let slot = Arc::new(BoundarySlot::default());
        let token = BoundaryToken::new();
        assert!(slot.attach(next, 0, token.clone(), Arc::new(BoundarySlot::default())));
        let effects = Arc::new(AudioEffects::default());
        effects.set(MAX_CROSSFADE_MS, false);
        let mut seq = PcmSequence::with_effects(source, slot, effects);
        // Consume one second of the full five-second overlap.
        for _ in 0..(prefix + RATE as usize) * 2 {
            seq.next().unwrap();
        }
        assert_eq!(token.state.load(Ordering::Acquire), BOUNDARY_ADOPTED);
        assert!(!token.switched.load(Ordering::Acquire));
        assert_eq!(cache.clear_unpinned().unwrap(), 0);
        let outgoing = first.shared.listened_samples.load(Ordering::Acquire);
        assert_eq!(outgoing, ((prefix + RATE as usize) * 2) as u64);
        second.seek(2000).unwrap();
        await_terminal(&second);
        assert_eq!(seq.next(), Some(raw_pattern(2 * RATE as usize, 0, -1)));
        assert_eq!(seq.next(), Some(raw_pattern(2 * RATE as usize, 1, -1)));
        assert!(token.switched.load(Ordering::Acquire));
        assert_eq!(
            first.shared.listened_samples.load(Ordering::Acquire),
            outgoing
        );
        assert_eq!(second.seek_revision(), 1);
        for frame in 2 * RATE as usize + 1..prefix + fade {
            for channel in 0..2 {
                assert_eq!(seq.next(), Some(raw_pattern(frame, channel, -1)));
            }
        }
        assert_eq!(seq.next(), None);
    }

    #[test]
    fn reducing_reserve_does_not_discard_already_decoded_samples() {
        let dir = tempfile::tempdir().unwrap();
        let cache = crate::CacheManager::open(dir.path().join("cache"), 8_000_000).unwrap();
        let frames = MAX_FADE_FRAMES + 1000;
        let (first, source) = patterned_tone(&cache, dir.path(), "a.wav", frames, 1);
        first.set_fade_reserve(MAX_FADE_FRAMES);
        await_terminal(&first);
        let buffered = first.shared.ring.len();
        assert!(buffered > BLOCKS);
        first.set_fade_reserve(0);
        assert_eq!(first.shared.ring.len(), buffered);
        assert_eq!(first.shared.reserve_blocks.load(Ordering::Acquire), BLOCKS);
        let mut seq = PcmSequence::dynamic(source, Arc::new(BoundarySlot::default()));
        for frame in 0..frames {
            for channel in 0..2 {
                assert_eq!(seq.next(), Some(raw_pattern(frame, channel, 1)));
            }
        }
        assert_eq!(seq.next(), None);
        assert_eq!(first.underruns(), 0);
    }

    #[test]
    fn sleep_boundary_holds_exact_pcm_before_gapless_or_crossfade() {
        for fade in [0, 10] {
            for cancel in [false, true] {
                let dir = tempfile::tempdir().unwrap();
                let cache = crate::CacheManager::open(dir.path().join("cache"), 200_000).unwrap();
                let (first, source) = effect_tone(&cache, dir.path(), "a.wav", 960, 8192);
                let (second, next) = effect_tone(&cache, dir.path(), "b.wav", 960, -8192);
                let slot = Arc::new(BoundarySlot::default());
                let token = BoundaryToken::new();
                assert!(slot.attach(next, 0, token.clone(), Arc::new(BoundarySlot::default())));
                let effects = Arc::new(AudioEffects::default());
                effects.set(fade, false);
                assert!(slot.arm_sleep());
                if cancel {
                    slot.disarm_sleep();
                }
                let mut seq = PcmSequence::with_effects(source, slot.clone(), effects);
                if cancel {
                    let samples: Vec<_> = seq.collect();
                    assert_eq!(samples.len(), if fade == 0 { 3840 } else { 2880 });
                    assert!(token.switched.load(Ordering::Acquire));
                } else {
                    for _ in 0..1920 {
                        assert_eq!(seq.next(), Some(0.25));
                    }
                    assert_eq!(seq.next(), Some(0.0));
                    assert!(slot.acknowledge_sleep());
                    assert!(!slot.acknowledge_sleep());
                    assert_eq!(second.shared.listened_samples.load(Ordering::Relaxed), 0);
                    assert_eq!(token.state.load(Ordering::Acquire), BOUNDARY_PENDING);
                    slot.release_sleep();
                    assert_eq!(seq.next(), Some(0.0)); // complete held stereo frame
                    assert_eq!(seq.next(), Some(-0.25));
                    assert!(token.switched.load(Ordering::Acquire));
                }
                assert_eq!(first.shared.listened_samples.load(Ordering::Relaxed), 1920);
            }
        }
    }

    #[test]
    fn runtime_crossfade_mixes_exact_stereo_frames_and_preserves_counts() {
        for cancel in [false, true] {
            let dir = tempfile::tempdir().unwrap();
            let cache = crate::CacheManager::open(dir.path().join("cache"), 200_000).unwrap();
            let (first, source) = effect_tone(&cache, dir.path(), "a.wav", 960, 8192);
            let (second, next) = effect_tone(&cache, dir.path(), "b.wav", 960, -8192);
            let slot = Arc::new(BoundarySlot::default());
            let token = BoundaryToken::new();
            assert!(slot.attach(next, 0, token.clone(), Arc::new(BoundarySlot::default())));
            let effects = Arc::new(AudioEffects::default());
            let mut seq = PcmSequence::with_effects(source, slot, effects.clone());
            for _ in 0..960 {
                assert_eq!(seq.next(), Some(0.25));
            }
            effects.set(10, false);
            if cancel {
                assert!(token.cancel());
            }
            let samples: Vec<_> = seq.collect();
            if cancel {
                assert_eq!(samples, vec![0.25; 960]);
                assert_eq!(second.shared.listened_samples.load(Ordering::Relaxed), 0);
            } else {
                assert_eq!(samples.len(), 1920);
                for frame in 0..480 {
                    let expected = 0.25 * (1.0 - 2.0 * frame as f32 / 479.0);
                    assert!((samples[frame * 2] - expected).abs() < 1e-6);
                    assert_eq!(samples[frame * 2], samples[frame * 2 + 1]);
                }
                assert!(samples[960..].iter().all(|sample| *sample == -0.25));
                assert!(token.switched.load(Ordering::Acquire));
                assert_eq!(second.shared.listened_samples.load(Ordering::Relaxed), 1920);
            }
            assert_eq!(first.shared.listened_samples.load(Ordering::Relaxed), 1920);
        }
    }

    #[test]
    fn normalized_crossfade_retains_exact_frames_and_peak_ceiling() {
        let dir = tempfile::tempdir().unwrap();
        let cache = crate::CacheManager::open(dir.path().join("cache"), 200_000).unwrap();
        let (first, source) = effect_tone(&cache, dir.path(), "a.wav", 960, i16::MAX);
        let (second, next) = effect_tone(&cache, dir.path(), "b.wav", 960, -i16::MAX);
        for controller in [&first, &second] {
            controller
                .shared
                .loudness_gain
                .store(2.0f32.to_bits(), Ordering::Release);
        }
        let slot = Arc::new(BoundarySlot::default());
        let token = BoundaryToken::new();
        assert!(slot.attach(next, 0, token.clone(), Arc::new(BoundarySlot::default())));
        let effects = Arc::new(AudioEffects::default());
        effects.set(10, true);
        let samples: Vec<_> = PcmSequence::with_effects(source, slot, effects).collect();
        assert_eq!(samples.len(), 2880);
        assert!(
            samples
                .iter()
                .all(|sample| f64::from(sample.abs()) <= PEAK_CEILING + 1e-6)
        );
        assert!(
            samples
                .as_chunks::<2>()
                .0
                .iter()
                .all(|pair| pair[0] == pair[1])
        );
        assert!(token.switched.load(Ordering::Acquire));
        assert_eq!(first.shared.listened_samples.load(Ordering::Relaxed), 1920);
        assert_eq!(second.shared.listened_samples.load(Ordering::Relaxed), 1920);
    }

    #[test]
    fn normalized_seek_keeps_track_gain_and_stereo_phase() {
        let (_dir, _cache, input) = input();
        let (controller, mut source) = PcmController::start(input, 1000).unwrap();
        controller
            .shared
            .full_loudness_gain
            .store(0.4f32.to_bits(), Ordering::Release);
        source.gain = 0.4;
        wait_block(&controller);
        assert_eq!(source.effect_sample(true), Some(0.1));
        assert_eq!(source.effect_sample(true), Some(0.1));
        controller.seek(500).unwrap();
        wait_block(&controller);
        assert_eq!(source.effect_sample(true), Some(0.1));
        assert_eq!(source.effect_sample(true), Some(0.1));
        assert_eq!(source.epoch, 1);
        assert_eq!(source.gain, 0.4);
    }

    #[test]
    fn seek_during_overlap_drops_outgoing_and_keeps_successor_identity() {
        let dir = tempfile::tempdir().unwrap();
        let cache = crate::CacheManager::open(dir.path().join("cache"), 200_000).unwrap();
        let (first, source) = effect_tone(&cache, dir.path(), "a.wav", 960, 8192);
        let (second, next) = effect_tone(&cache, dir.path(), "b.wav", 960, -8192);
        let slot = Arc::new(BoundarySlot::default());
        let token = BoundaryToken::new();
        assert!(slot.attach(next, 0, token.clone(), Arc::new(BoundarySlot::default())));
        let effects = Arc::new(AudioEffects::default());
        effects.set(10, false);
        let mut seq = PcmSequence::with_effects(source, slot, effects);
        for _ in 0..962 {
            seq.next().unwrap();
        }
        assert_eq!(token.state.load(Ordering::Acquire), BOUNDARY_ADOPTED);
        assert!(!token.switched.load(Ordering::Acquire));
        let old_samples = first.shared.listened_samples.load(Ordering::Relaxed);
        second.seek(0).unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(3);
        loop {
            let sample = seq.next().unwrap();
            assert!(sample <= 0.0, "outgoing PCM leaked after seek");
            if sample == -0.25 {
                break;
            }
            assert!(std::time::Instant::now() < deadline);
            std::thread::yield_now();
        }
        assert!(token.switched.load(Ordering::Acquire));
        assert_eq!(
            first.shared.listened_samples.load(Ordering::Relaxed),
            old_samples
        );
    }

    #[test]
    fn loudness_analyzer_uses_weighted_audio_not_dc_or_silence() {
        fn gain_for_tone(amplitude: f32) -> Option<f32> {
            let mut analyzer = LoudnessAnalyzer::new();
            let mut last_gain = None;
            for start in (0..RATE as usize).step_by(BLOCK_SAMPLES / 2) {
                let frames = (RATE as usize - start).min(BLOCK_SAMPLES / 2);
                let mut samples = Vec::with_capacity(frames * 2);
                for frame in start..start + frames {
                    let sample = amplitude
                        * (std::f32::consts::TAU * 440.0 * frame as f32 / RATE as f32).sin();
                    samples.extend_from_slice(&[sample, sample]);
                }
                last_gain = analyzer.update(&samples).or(last_gain);
            }
            last_gain
        }

        let Some(loud_gain) = gain_for_tone(0.25) else {
            panic!("R128 must measure audible tone");
        };
        let Some(quiet_gain) = gain_for_tone(0.0625) else {
            panic!("R128 must measure quiet tone");
        };
        assert!(quiet_gain > loud_gain, "quiet audio should gain more");
        assert!((0.25..=2.0).contains(&quiet_gain));
        assert!((0.25..=2.0).contains(&loud_gain));
        assert!(
            gain_for_tone(0.0).is_none(),
            "silence must not be amplified"
        );
    }

    #[test]
    fn loudness_gain_smoothly_reaches_target_without_amplifying_silence() {
        for sample in [8192, 2048, 0] {
            let dir = tempfile::tempdir().unwrap();
            let cache = crate::CacheManager::open(dir.path().join("cache"), 200_000).unwrap();
            let (controller, source) = effect_tone(&cache, dir.path(), "tone.wav", 6000, sample);
            controller
                .shared
                .loudness_gain
                .store(0.5f32.to_bits(), Ordering::Release);
            let effects = Arc::new(AudioEffects::default());
            let mut seq = PcmSequence::with_effects(
                source,
                Arc::new(BoundarySlot::default()),
                effects.clone(),
            );
            assert!(
                !controller
                    .shared
                    .normalization_requested
                    .load(Ordering::Acquire)
            );
            let raw = f32::from(sample) / 32768.0;
            assert_eq!(seq.next(), Some(raw));
            assert_eq!(seq.next(), Some(raw));
            effects.set(0, true);
            let samples: Vec<_> = seq.collect();
            assert!(
                controller
                    .shared
                    .normalization_requested
                    .load(Ordering::Acquire)
            );
            assert_eq!(samples.len(), 11998);
            assert!((samples[0] - raw).abs() <= 0.0001);
            assert!(
                samples
                    .as_chunks::<2>()
                    .0
                    .iter()
                    .all(|frame| frame[0] == frame[1])
            );
            assert!((samples[samples.len() - 1] - raw * 0.5).abs() < 1e-5);
        }
    }

    #[test]
    fn loudness_late_peak_protection_is_stereo_consistent_and_bypass_exact() {
        let dir = tempfile::tempdir().unwrap();
        let cache = crate::CacheManager::open(dir.path().join("cache"), 200_000).unwrap();
        let (controller, mut source) = effect_tone(&cache, dir.path(), "peak.wav", 6000, i16::MAX);
        controller
            .shared
            .loudness_gain
            .store(2.0f32.to_bits(), Ordering::Release);
        source.gain = 2.0; // a quiet prefix has already reached its boost
        let first = source.effect_sample(true).unwrap();
        // A toggle between left/right must not change the frame's gain.
        let second = source.effect_sample(false).unwrap();
        assert_eq!(first, second);
        assert!((f64::from(first) - PEAK_CEILING).abs() < 1e-6);
        let raw = f32::from(i16::MAX) / 32768.0;
        let remaining = (0..11998)
            .map(|_| source.effect_sample(false).unwrap())
            .collect::<Vec<_>>();
        assert_eq!(remaining.last(), Some(&raw));
        assert!(
            remaining
                .as_chunks::<2>()
                .0
                .iter()
                .all(|pair| pair[0] == pair[1])
        );
        assert!(source.effect_sample(false).is_none());
    }

    #[test]
    fn loudness_analysis_tracks_normalization_toggle() {
        let dir = tempfile::tempdir().unwrap();
        let cache = crate::CacheManager::open(dir.path().join("cache"), 200_000).unwrap();
        let (controller, source) = effect_tone(&cache, dir.path(), "tone.wav", 6000, 8192);
        let effects = Arc::new(AudioEffects::default());
        let mut seq =
            PcmSequence::with_effects(source, Arc::new(BoundarySlot::default()), effects.clone());
        assert!(seq.next().is_some());
        assert!(
            !controller
                .shared
                .normalization_requested
                .load(Ordering::Acquire)
        );
        effects.set(0, true);
        assert!(seq.next().is_some());
        assert!(
            controller
                .shared
                .normalization_requested
                .load(Ordering::Acquire)
        );
        effects.set(0, false);
        assert!(seq.next().is_some());
        assert!(
            !controller
                .shared
                .normalization_requested
                .load(Ordering::Acquire)
        );
    }

    /// Manual same-host CPU comparison. RMS and EBU R128 measure different
    /// quantities; elapsed time compares costs, not equivalent algorithms.
    #[test]
    #[ignore = "manual synthetic loudness timing, CPU load varies"]
    fn benchmark_normalization_analysis_cost() {
        use std::hint::black_box;
        let mut pcm = Vec::with_capacity(3 * RATE as usize * CHANNELS as usize);
        for frame in 0..3 * RATE as usize {
            let wave = 0.125 * (std::f32::consts::TAU * 440.0 * frame as f32 / RATE as f32).sin();
            pcm.extend_from_slice(&[wave, wave]);
        }
        const ITERATIONS: usize = 20;
        let before = Instant::now();
        for _ in 0..ITERATIONS {
            let block = &pcm[..BLOCK_SAMPLES];
            let power = block
                .iter()
                .map(|sample| f64::from(*sample).powi(2))
                .sum::<f64>()
                / block.len() as f64;
            black_box(power.sqrt());
        }
        let old_rms = before.elapsed();
        let before = Instant::now();
        for _ in 0..ITERATIONS {
            let mut analyzer = LoudnessAnalyzer::new();
            let mut gain = None;
            for block in pcm.chunks(BLOCK_SAMPLES) {
                gain = analyzer.update(block).or(gain);
            }
            black_box(gain);
        }
        let ebur128 = before.elapsed();
        println!(
            "normalization CPU: old_first_block_rms_ns={} ebur128_3s_window_ns={} iterations={ITERATIONS}",
            old_rms.as_nanos() / ITERATIONS as u128,
            ebur128.as_nanos() / ITERATIONS as u128,
        );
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
    fn paused_pcm_worker_parks_until_resume_or_seek() {
        let (_dir, _cache, input) = input();
        let (controller, mut source) = PcmController::start(input, 1000).unwrap();
        let deadline = Instant::now() + Duration::from_secs(3);
        while controller.shared.ring.len() < BLOCKS {
            assert!(Instant::now() < deadline);
            std::thread::yield_now();
        }
        controller.set_paused(true);
        std::thread::sleep(Duration::from_millis(80));
        let before = controller.shared.worker_wakes.load(Ordering::Relaxed);
        std::thread::sleep(Duration::from_millis(250));
        assert_eq!(
            controller.shared.worker_wakes.load(Ordering::Relaxed),
            before,
            "paused decoder must remain parked"
        );
        controller.seek(250).unwrap();
        wait_block(&controller);
        controller.set_paused(false);
        assert_eq!(next_audio(&controller, &mut source), 0.25);
        assert_eq!(controller.underruns(), 0);
    }
    #[test]
    fn full_pcm_buffer_idle_worker_wakeups_are_bounded() {
        let (_dir, _cache, input) = input();
        let (controller, source) = PcmController::start(input, 1000).unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(3);
        while controller.shared.ring.len() < BLOCKS {
            assert!(std::time::Instant::now() < deadline);
            std::thread::yield_now();
        }
        let before = controller.shared.worker_wakes.load(Ordering::Relaxed);
        std::thread::sleep(Duration::from_millis(300));
        let observed = controller.shared.worker_wakes.load(Ordering::Relaxed) - before;
        eprintln!("idle full ring PCM worker wakeups/300ms: {observed}");
        assert!(observed <= 12, "producer has unexpectedly high wakeups");
        drop(source);
        drop(controller);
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
        controller.set_normalization_analysis(true);
        assert!(controller.local_analysis.is_none());
        assert!(!controller.shared.analysis_pending.load(Ordering::Acquire));
        assert_eq!(
            controller.shared.full_loudness_gain.load(Ordering::Acquire),
            0
        );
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
