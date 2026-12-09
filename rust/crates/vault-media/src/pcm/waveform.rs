//! An optional UI preview decoded only from a complete local cache lease.
//! No audio device, network, mixer state, or playback callback is involved.
use super::{CheckedReader, Source, opus};
use crate::CacheLease;
use std::{
    fs::File,
    io::BufReader,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};
use tokio_util::sync::CancellationToken;

pub const WAVEFORM_BINS: usize = 160;
/// Envelope algorithm version; bump when its amplitude semantics change.
pub const WAVEFORM_VERSION: u32 = 2;
pub const WAVEFORM_MAX_BYTES: u64 = 128 * 1024 * 1024;
const MAX_DURATION: Duration = Duration::from_secs(30 * 60);
const MAX_CPU_WINDOW: Duration = Duration::from_secs(4);

pub fn cached_waveform(lease: &CacheLease, cancel: &CancellationToken) -> Option<Vec<f32>> {
    if cancel.is_cancelled() || lease.entry.size_bytes > WAVEFORM_MAX_BYTES {
        return None;
    }
    let failed = Arc::new(AtomicBool::new(false));
    let mut reader = CheckedReader {
        input: Box::new(BufReader::new(File::open(&lease.path).ok()?)),
        failed: failed.clone(),
    };
    let mut source: Box<dyn Source<Item = f32> + Send> = if opus::is_opus(&mut reader).ok()? {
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
    let result = envelope(source.as_mut(), cancel);
    if failed.load(Ordering::Acquire) {
        None
    } else {
        result
    }
}

fn envelope(source: &mut dyn Source<Item = f32>, cancel: &CancellationToken) -> Option<Vec<f32>> {
    let duration = source.total_duration()?;
    if duration.is_zero() || duration > MAX_DURATION || cancel.is_cancelled() {
        return None;
    }
    // Variable-rate/channels midstream are not a reliable time mapping. The
    // normal seek bar remains the fallback if a format cannot supply it.
    let channels = source.channels();
    let rate = source.sample_rate();
    let samples_per_second = u64::from(channels) * u64::from(rate);
    if channels == 0 || rate == 0 || samples_per_second > 768_000 {
        return None;
    }
    let expected = (duration.as_secs_f64() * samples_per_second as f64).round() as u64;
    if expected == 0 {
        return None;
    }
    let tolerance = (expected / 20).max(samples_per_second);
    // Peak alone saturates nearly every interval in mastered music. Use
    // interval energy as the main signal, retaining a small transient term.
    let mut bins = [Interval::default(); WAVEFORM_BINS];
    let mut count = 0_u64;
    let started = Instant::now();
    while let Some(sample) = source.next() {
        if count.is_multiple_of(8192)
            && (cancel.is_cancelled()
                || started.elapsed() > MAX_CPU_WINDOW
                || source.channels() != channels
                || source.sample_rate() != rate)
        {
            return None;
        }
        if count > expected.saturating_add(tolerance) {
            return None;
        }
        let bin = ((count * WAVEFORM_BINS as u64 / expected) as usize).min(WAVEFORM_BINS - 1);
        bins[bin].push(sample);
        count += 1;
    }
    if cancel.is_cancelled() || count == 0 || count.abs_diff(expected) > tolerance {
        return None;
    }
    Some(bins.into_iter().map(Interval::amplitude).collect())
}

#[derive(Clone, Copy, Default)]
struct Interval {
    sum_squares: f64,
    peak: f32,
    count: u64,
}

impl Interval {
    fn push(&mut self, sample: f32) {
        let magnitude = if sample.is_finite() {
            sample.abs().min(1.0)
        } else {
            0.0
        };
        self.sum_squares += f64::from(magnitude).powi(2);
        self.peak = self.peak.max(magnitude);
        self.count += 1;
    }

    fn amplitude(self) -> f32 {
        if self.count == 0 {
            return 0.0;
        }
        let rms = (self.sum_squares / self.count as f64).sqrt() as f32;
        // No track-wide auto-gain: absolute silence and differences between
        // quiet and loud material survive, including fully compressed tracks.
        (0.9 * rms + 0.1 * self.peak).clamp(0.0, 1.0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rodio::buffer::SamplesBuffer;

    #[test]
    fn reflects_actual_silence_and_loud_half() -> Result<(), &'static str> {
        let mut audio = vec![0.0_f32; 8_000];
        audio.extend(vec![0.75; 8_000]);
        let mut source = SamplesBuffer::new(1, 8_000, audio);
        let waveform =
            envelope(&mut source, &CancellationToken::new()).ok_or("missing waveform")?;
        assert_eq!(waveform.len(), WAVEFORM_BINS);
        assert!(waveform[..WAVEFORM_BINS / 2].iter().all(|x| *x == 0.0));
        assert!(
            waveform[WAVEFORM_BINS / 2..]
                .iter()
                .all(|x| (*x - 0.75).abs() < 1e-6)
        );
        Ok(())
    }

    #[test]
    fn sparse_full_scale_transients_do_not_saturate_bins() -> Result<(), &'static str> {
        let mut audio = Vec::new();
        for level in [0.05_f32, 0.25, 0.6, 0.0] {
            for _ in 0..40 {
                audio.push(1.0);
                audio.extend(std::iter::repeat_n(level, 99));
            }
        }
        let mut source = SamplesBuffer::new(1, 8_000, audio);
        let waveform =
            envelope(&mut source, &CancellationToken::new()).ok_or("missing waveform")?;
        assert!(waveform[..40].iter().all(|v| *v < 0.22));
        assert!(waveform[40..80].iter().all(|v| *v > 0.3 && *v < 0.4));
        assert!(waveform[80..120].iter().all(|v| *v > 0.6 && *v < 0.7));
        assert!(waveform[120..].iter().all(|v| *v < 0.2));
        Ok(())
    }

    #[test]
    fn compressed_signal_keeps_energy_variation_without_auto_gain() -> Result<(), &'static str> {
        let mut audio = Vec::new();
        for level in [0.35_f32, 0.55, 0.75, 0.0] {
            for i in 0..4_000 {
                audio.push(if i % 2 == 0 { level } else { -level });
            }
        }
        let mut source = SamplesBuffer::new(2, 8_000, audio);
        let waveform =
            envelope(&mut source, &CancellationToken::new()).ok_or("missing waveform")?;
        let (chunks, remainder) = waveform.as_chunks::<40>();
        assert!(remainder.is_empty());
        for (bins, level) in chunks.iter().zip([0.35, 0.55, 0.75, 0.0]) {
            assert!(bins.iter().all(|v| (*v - level).abs() < 1e-6));
        }
        Ok(())
    }

    #[test]
    fn invalid_samples_are_bounded_and_do_not_create_energy() {
        let mut interval = Interval::default();
        for sample in [f32::NAN, f32::INFINITY, f32::NEG_INFINITY, 0.0] {
            interval.push(sample);
        }
        assert_eq!(interval.amplitude(), 0.0);
        interval.push(-2.0);
        assert!((0.0..=1.0).contains(&interval.amplitude()));
    }

    #[test]
    fn canceled_decode_has_no_partial_waveform() {
        let cancel = CancellationToken::new();
        cancel.cancel();
        let mut source = SamplesBuffer::new(1, 8_000, vec![0.5; 8_000]);
        assert!(envelope(&mut source, &cancel).is_none());
    }
}
