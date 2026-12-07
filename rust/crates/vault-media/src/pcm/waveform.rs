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
    let result = peaks(source.as_mut(), cancel);
    if failed.load(Ordering::Acquire) {
        None
    } else {
        result
    }
}

fn peaks(source: &mut dyn Source<Item = f32>, cancel: &CancellationToken) -> Option<Vec<f32>> {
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
    let mut bins = vec![0.0_f32; WAVEFORM_BINS];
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
        if sample.is_finite() {
            let bin = ((count * WAVEFORM_BINS as u64 / expected) as usize).min(WAVEFORM_BINS - 1);
            bins[bin] = bins[bin].max(sample.abs().min(1.0));
        }
        count += 1;
    }
    if cancel.is_cancelled() || count == 0 || count.abs_diff(expected) > tolerance {
        return None;
    }
    Some(bins)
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
        let waveform = peaks(&mut source, &CancellationToken::new()).ok_or("missing waveform")?;
        assert_eq!(waveform.len(), WAVEFORM_BINS);
        assert!(waveform[..WAVEFORM_BINS / 2].iter().all(|x| *x == 0.0));
        assert!(waveform[WAVEFORM_BINS / 2..].iter().all(|x| *x == 0.75));
        Ok(())
    }

    #[test]
    fn canceled_decode_has_no_partial_waveform() {
        let cancel = CancellationToken::new();
        cancel.cancel();
        let mut source = SamplesBuffer::new(1, 8_000, vec![0.5; 8_000]);
        assert!(peaks(&mut source, &cancel).is_none());
    }
}
