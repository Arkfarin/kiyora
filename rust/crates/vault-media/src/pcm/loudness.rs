//! Bounded local-only EBU R128 analysis. The mixer observes only atomic gain
//! targets; all file IO, decoding, hashing identity and cache access are off RT.
use super::{
    BLOCK_SAMPLES, CHANNELS, CheckedReader, PEAK_CEILING, PrimedDecoder, RATE, Shared, Source,
    TARGET_LOUDNESS_LUFS, opus,
};
use crate::CacheLease;
use ebur128::{EbuR128, Mode};
use std::{
    cell::Cell,
    collections::VecDeque,
    fs::File,
    io::BufReader,
    sync::{
        Arc, Mutex, OnceLock, Weak,
        atomic::{AtomicBool, Ordering},
        mpsc::{SyncSender, sync_channel},
    },
};

const ALGORITHM_VERSION: u32 = 1;
const CACHE_CAPACITY: usize = 512;
const QUEUE_CAPACITY: usize = 4;

#[derive(Clone, Copy, Debug)]
struct Measurement {
    lufs: f64,
    peak: f64,
}

pub(super) fn gain_for(lufs: f64, peak: f64) -> Option<f32> {
    if !lufs.is_finite() || lufs < -70.0 || !peak.is_finite() || peak <= 0.0 {
        return None;
    }
    // Bound boosts, not attenuation: a very loud but valid track may
    // require more than 12 dB of reduction to reach the target.
    let gain = 10.0_f64.powf((TARGET_LOUDNESS_LUFS - lufs) / 20.0).min(2.0);
    // Apply peak protection last: a lower bound must never undo attenuation.
    let gain = gain.min(PEAK_CEILING / peak) as f32;
    (gain.is_finite() && gain > 0.0).then_some(gain)
}

type Key = (u32, String);
type Results = VecDeque<(Key, Measurement)>;
static RESULTS: Mutex<Results> = Mutex::new(VecDeque::new());

fn cached(key: &Key) -> Option<Measurement> {
    let mut results = RESULTS.lock().ok()?;
    let index = results.iter().position(|(k, _)| k == key)?;
    let entry = results.remove(index)?;
    let result = entry.1;
    results.push_back(entry);
    Some(result)
}

fn remember(key: Key, result: Measurement) {
    if let Ok(mut results) = RESULTS.lock() {
        if let Some(index) = results.iter().position(|(k, _)| *k == key) {
            results.remove(index);
        }
        if results.len() >= CACHE_CAPACITY {
            results.pop_front();
        }
        results.push_back((key, result));
    }
}

struct Job {
    lease: CacheLease,
    target: Weak<Shared>,
}

fn worker() -> Option<&'static SyncSender<Job>> {
    static WORKER: OnceLock<Option<SyncSender<Job>>> = OnceLock::new();
    WORKER
        .get_or_init(|| {
            let (send, receive) = sync_channel::<Job>(QUEUE_CAPACITY);
            std::thread::Builder::new()
                .name("kiyora-loudness".into())
                .spawn(move || {
                    while let Ok(job) = receive.recv() {
                        run(job);
                    }
                })
                .ok()?;
            Some(send)
        })
        .as_ref()
}

pub(super) fn schedule(lease: &CacheLease, target: &Arc<Shared>) {
    if target.full_loudness_gain.load(Ordering::Acquire) != 0
        || target.analysis_failed.load(Ordering::Acquire)
        || target.analysis_pending.load(Ordering::Acquire)
        || target.stopped.load(Ordering::Acquire)
    {
        return;
    }
    let key = (ALGORITHM_VERSION, lease.entry.sha256.clone());
    if let Some(result) = cached(&key) {
        publish(target, result);
        return;
    }
    if target.analysis_pending.swap(true, Ordering::AcqRel) {
        return;
    }
    let (Some(worker), Some(lease)) = (worker(), lease.duplicate()) else {
        target.analysis_failed.store(true, Ordering::Release);
        target.analysis_pending.store(false, Ordering::Release);
        return;
    };
    match worker.try_send(Job {
        lease,
        target: Arc::downgrade(target),
    }) {
        Ok(()) => {}
        Err(std::sync::mpsc::TrySendError::Full(_)) => {
            target.analysis_pending.store(false, Ordering::Release);
        }
        Err(std::sync::mpsc::TrySendError::Disconnected(_)) => {
            target.analysis_failed.store(true, Ordering::Release);
            target.analysis_pending.store(false, Ordering::Release);
        }
    }
}

fn publish(target: &Shared, result: Measurement) {
    // A valid silent file gets unity, never artificial amplification.
    let gain = gain_for(result.lufs, result.peak).unwrap_or(1.0);
    target
        .full_loudness_gain
        .store(gain.to_bits(), Ordering::Release);
}

fn run(job: Job) {
    let Some(target) = job.target.upgrade() else {
        return;
    };
    // Remember if the decoder observed cancellation, even if the user
    // re-enables normalization before this worker releases the pending flag.
    let observed_cancel = Cell::new(false);
    let cancelled = || {
        let stop = observed_cancel.get()
            || target.stopped.load(Ordering::Acquire)
            || !target.analysis_requested.load(Ordering::Acquire);
        observed_cancel.set(stop);
        stop
    };
    if !cancelled() {
        let key = (ALGORITHM_VERSION, job.lease.entry.sha256.clone());
        let result = cached(&key).or_else(|| {
            let result = analyze(&job.lease, cancelled)?;
            remember(key.clone(), result);
            Some(result)
        });
        if let Some(result) = result {
            // A completed whole-file measurement remains valid across a
            // seek or a settings toggle; the mixer still gates its use.
            if !target.stopped.load(Ordering::Acquire) {
                publish(&target, result);
            }
        } else if !observed_cancel.get() {
            // A corrupt or unsupported file must not be retried every tick.
            target.analysis_failed.store(true, Ordering::Release);
        }
    }
    target.analysis_pending.store(false, Ordering::Release);
}

fn analyze(lease: &CacheLease, cancelled: impl Fn() -> bool) -> Option<Measurement> {
    if cancelled() {
        return None;
    }
    let file = File::open(&lease.path).ok()?;
    if file.metadata().ok()?.len() != lease.entry.size_bytes {
        return None;
    }
    let failed = Arc::new(AtomicBool::new(false));
    let mut reader = CheckedReader {
        input: Box::new(BufReader::new(file)),
        failed: failed.clone(),
    };
    let mut decoder: Box<dyn Source<Item = f32> + Send> = if opus::is_opus(&mut reader).ok()? {
        Box::new(opus::OpusSource::new(reader, lease.entry.size_bytes, 0).ok()?)
    } else {
        Box::new(
            rodio::Decoder::builder()
                .with_data(reader)
                .with_byte_len(lease.entry.size_bytes)
                .with_seekable(true)
                .build()
                .ok()?,
        )
    };
    let expected_duration = decoder.total_duration();
    let first = decoder.next()?;
    let mut decoder = rodio::source::UniformSourceIterator::new(
        PrimedDecoder {
            decoder,
            first: Some(first),
        },
        CHANNELS,
        RATE,
    );
    // Histogram mode bounds memory independently of track duration.
    let mut meter = EbuR128::new(
        u32::from(CHANNELS),
        RATE,
        Mode::I | Mode::TRUE_PEAK | Mode::HISTOGRAM,
    )
    .ok()?;
    let mut block = Vec::with_capacity(BLOCK_SAMPLES);
    let mut frames = 0u64;
    let mut blocks = 0u32;
    loop {
        if cancelled() {
            return None;
        }
        block.clear();
        block.extend(decoder.by_ref().take(BLOCK_SAMPLES));
        if block.is_empty() {
            break;
        }
        if block.len() % usize::from(CHANNELS) != 0 || block.iter().any(|x| !x.is_finite()) {
            return None;
        }
        frames = frames.saturating_add((block.len() / usize::from(CHANNELS)) as u64);
        meter.add_frames_f32(&block).ok()?;
        blocks = blocks.wrapping_add(1);
        if blocks.is_multiple_of(32) {
            // Yield to playback/other work on a constrained CPU. There is
            // no polling or timed wakeup while the worker queue is empty.
            std::thread::yield_now();
        }
    }
    if cancelled() || failed.load(Ordering::Acquire) || frames == 0 {
        return None;
    }
    // Rodio's iterator can end without exposing every codec error. Reject
    // materially truncated results when the decoder provides duration.
    let decoded_seconds = frames as f64 / f64::from(RATE);
    if expected_duration.is_some_and(|expected| {
        let seconds = expected.as_secs_f64();
        seconds - decoded_seconds > 2.0 && decoded_seconds < seconds * 0.95
    }) {
        return None;
    }
    let lufs = meter.loudness_global().ok()?;
    let mut peak = 0.0_f64;
    for channel in 0..u32::from(CHANNELS) {
        peak = peak
            .max(meter.true_peak(channel).ok()?)
            .max(meter.sample_peak(channel).ok()?);
    }
    if (!lufs.is_finite() && lufs != f64::NEG_INFINITY) || !peak.is_finite() {
        return None;
    }
    Some(Measurement { lufs, peak })
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;
    use crate::{
        CacheManager,
        pcm::{LoudnessAnalyzer, PcmController, PlaybackInput},
    };
    use sha2::{Digest, Sha256};
    use std::time::{Duration, Instant};

    fn generated_wav(
        dir: &std::path::Path,
        quiet: f32,
        loud: f32,
        seconds: usize,
    ) -> (CacheManager, CacheLease) {
        let frames = seconds * RATE as usize;
        let data_len = u32::try_from(frames * 2).unwrap();
        let mut bytes = Vec::with_capacity(44 + data_len as usize);
        bytes.extend(b"RIFF");
        bytes.extend((36 + data_len).to_le_bytes());
        bytes.extend(b"WAVEfmt ");
        bytes.extend(16u32.to_le_bytes());
        bytes.extend(1u16.to_le_bytes());
        bytes.extend(1u16.to_le_bytes());
        bytes.extend(RATE.to_le_bytes());
        bytes.extend((RATE * 2).to_le_bytes());
        bytes.extend(2u16.to_le_bytes());
        bytes.extend(16u16.to_le_bytes());
        bytes.extend(b"data");
        bytes.extend(data_len.to_le_bytes());
        for frame in 0..frames {
            let amplitude = if frame < RATE as usize * 3 {
                quiet
            } else {
                loud
            };
            let sample =
                amplitude * (std::f32::consts::TAU * 440.0 * frame as f32 / RATE as f32).sin();
            bytes.extend(((sample * 32767.0) as i16).to_le_bytes());
        }
        let path = dir.join("generated.wav");
        std::fs::write(&path, &bytes).unwrap();
        let cache = CacheManager::open(dir.join("cache"), 4_000_000).unwrap();
        let lease = cache
            .insert(
                "tone".into(),
                &path,
                &hex::encode(Sha256::digest(&bytes)),
                false,
            )
            .unwrap();
        (cache, lease)
    }

    #[test]
    fn peak_protection_overrides_minimum_gain_and_rejects_bad_values() {
        let gain = gain_for(-10.0, 10.0).unwrap();
        assert!(gain < 0.25);
        assert!(f64::from(gain) * 10.0 <= PEAK_CEILING + 1e-7);
        assert_eq!(gain_for(-100.0, 0.0), None);
        assert_eq!(gain_for(f64::NAN, 1.0), None);
        assert_eq!(gain_for(-18.0, f64::INFINITY), None);
        assert_eq!(gain_for(-40.0, 0.01), Some(2.0));
    }

    #[test]
    fn full_file_measurement_includes_loud_tail_and_cancels() {
        let dir = tempfile::tempdir().unwrap();
        let (_cache, lease) = generated_wav(dir.path(), 0.035, 0.92, 7);
        let mut prefix = LoudnessAnalyzer::new();
        let mut prefix_gain = None;
        let mut samples = Vec::with_capacity(BLOCK_SAMPLES);
        for frame in 0..3 * RATE as usize {
            let sample = 0.035 * (std::f32::consts::TAU * 440.0 * frame as f32 / RATE as f32).sin();
            samples.extend([sample, sample]);
            if samples.len() == BLOCK_SAMPLES {
                prefix_gain = prefix.update(&samples).or(prefix_gain);
                samples.clear();
            }
        }
        let start = Instant::now();
        let full = analyze(&lease, || false).unwrap();
        let elapsed = start.elapsed();
        let full_gain = gain_for(full.lufs, full.peak).unwrap();
        eprintln!(
            "synthetic 7s WAV full analysis: {elapsed:?}; LUFS={:.3}, peak={:.6}, prefix gain={:?}, full gain={full_gain:.6}",
            full.lufs, full.peak, prefix_gain
        );
        assert!(full.peak >= 0.90);
        assert!(prefix_gain.unwrap() > full_gain * 2.0);
        assert!(
            (full.lufs + 20.0 * f64::from(full_gain).log10() - TARGET_LOUDNESS_LUFS).abs() < 1e-5
        );
        assert!(f64::from(full_gain) * full.peak <= PEAK_CEILING + 1e-7);
        let calls = Cell::new(0);
        assert!(
            analyze(&lease, || {
                calls.set(calls.get() + 1);
                calls.get() > 3
            })
            .is_none()
        );
        assert!(calls.get() >= 4);
    }

    #[test]
    fn background_result_reused_by_sha256_across_seek_and_playback() {
        let dir = tempfile::tempdir().unwrap();
        let (cache, lease) = generated_wav(dir.path(), 0.041, 0.81, 5);
        let key = (ALGORITHM_VERSION, lease.entry.sha256.clone());
        let (controller, _source) =
            PcmController::start(PlaybackInput::Cached(lease), 5000).unwrap();
        assert_eq!(
            controller.shared.full_loudness_gain.load(Ordering::Acquire),
            0
        );
        assert!(!controller.shared.analysis_pending.load(Ordering::Acquire));
        controller.set_normalization_analysis(true);
        let deadline = Instant::now() + Duration::from_secs(8);
        let gain = loop {
            let gain = controller.shared.full_loudness_gain.load(Ordering::Acquire);
            if gain != 0 {
                break gain;
            }
            assert!(
                Instant::now() < deadline,
                "background analysis did not publish"
            );
            controller.ensure_normalization_analysis();
            std::thread::sleep(Duration::from_millis(5));
        };
        assert!(cached(&key).is_some());
        assert!(cached(&(ALGORITHM_VERSION + 1, key.1.clone())).is_none());
        controller.seek(2500).unwrap();
        assert_eq!(
            controller.shared.full_loudness_gain.load(Ordering::Acquire),
            gain
        );
        controller.set_normalization_analysis(false);
        controller.set_normalization_analysis(true);
        assert_eq!(
            controller.shared.full_loudness_gain.load(Ordering::Acquire),
            gain
        );
        let second = cache.acquire("tone").unwrap().unwrap();
        let (second, _source2) = PcmController::start(PlaybackInput::Cached(second), 5000).unwrap();
        second.set_normalization_analysis(true);
        assert_eq!(
            second.shared.full_loudness_gain.load(Ordering::Acquire),
            gain
        );
        assert!(!second.shared.analysis_pending.load(Ordering::Acquire));
    }
}
