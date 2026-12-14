use ebur128::{EbuR128, Mode};

const TARGET_LUFS: f64 = -14.0;
const PEAK_LIMIT: f64 = 0.891_250_938; // -1 dBTP

/// Incremental BS.1770 analysis of audio already decoded for playback. The
/// histogram has bounded storage regardless of track length. No audio is read
/// ahead solely for this meter; it is never called from the output callback.
pub(super) struct LoudnessMeter {
    inner: EbuR128,
    channels: u32,
    rate: u32,
    frames_until_check: usize,
}

impl LoudnessMeter {
    pub(super) fn new(channels: u32, rate: u32) -> Option<Self> {
        let inner =
            EbuR128::new(channels, rate, Mode::I | Mode::TRUE_PEAK | Mode::HISTOGRAM).ok()?;
        Some(Self {
            inner,
            channels,
            rate,
            // BS.1770 gated integration requires an initial 400 ms block.
            frames_until_check: rate as usize * 2 / 5,
        })
    }

    pub(super) fn update(&mut self, samples: &[f32]) -> Option<f32> {
        let channels = self.channels as usize;
        let frames = samples.len() / channels;
        let samples = &samples[..frames * channels];
        if frames == 0 || !samples.iter().all(|sample| sample.is_finite()) {
            return None;
        }
        self.inner.add_frames_f32(samples).ok()?;
        if frames < self.frames_until_check {
            self.frames_until_check -= frames;
            return None;
        }
        self.frames_until_check = self.rate as usize / 2;
        let loudness = self.inner.loudness_global().ok()?;
        if !loudness.is_finite() {
            return None;
        }
        let peak = (0..self.channels)
            .filter_map(|channel| self.inner.true_peak(channel).ok())
            .fold(0.0_f64, f64::max);
        let gain = 10.0_f64.powf((TARGET_LUFS - loudness) / 20.0);
        Some(
            gain.clamp(0.25, 2.0)
                .min(PEAK_LIMIT / peak.max(PEAK_LIMIT / 2.0)) as f32,
        )
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;

    fn tone(amplitude: f32, frames: usize) -> Vec<f32> {
        (0..frames)
            .flat_map(|frame| {
                let phase = frame as f32 * std::f32::consts::TAU * 1_000.0 / 48_000.0;
                let sample = phase.sin() * amplitude;
                [sample, sample]
            })
            .collect()
    }

    #[test]
    fn gated_analysis_does_not_normalize_an_intro_or_silence() {
        let mut meter = LoudnessMeter::new(2, 48_000).unwrap();
        assert_eq!(meter.update(&tone(0.08, 2048)), None);
        let mut silence = LoudnessMeter::new(2, 48_000).unwrap();
        assert_eq!(silence.update(&vec![0.0; 96_000]), None);
    }

    #[test]
    fn normalization_boosts_quiet_tones_and_attenuates_loud_tones() {
        let gain = |amplitude| {
            LoudnessMeter::new(2, 48_000)
                .unwrap()
                .update(&tone(amplitude, 48_000))
                .unwrap()
        };
        assert!(gain(0.05) > 1.0);
        assert!(gain(0.65) < 1.0);
        assert!(gain(0.98) * 0.98 < PEAK_LIMIT as f32);
    }
}
