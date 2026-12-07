//! Ten-band stereo equalizer; coefficients are prepared on the control thread.
use serde::{Deserialize, Serialize};
use std::sync::atomic::{AtomicU32, Ordering};

pub const EQ_FREQUENCIES_HZ: [u32; 10] = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000];
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize, schemars::JsonSchema)]
pub struct EqualizerConfig {
    pub enabled: bool,
    pub preamp_db: f32,
    pub bands_db: [f32; 10],
    pub anti_clipping: bool,
}
impl Default for EqualizerConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            preamp_db: 0.0,
            bands_db: [0.0; 10],
            anti_clipping: true,
        }
    }
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum EqualizerPreset {
    Flat,
    BassBoost,
    TrebleBoost,
    Vocal,
    Rock,
    Pop,
    Jazz,
    Classical,
}
impl EqualizerConfig {
    pub fn validate(&self) -> bool {
        (-12.0..=12.0).contains(&self.preamp_db)
            && self.bands_db.iter().all(|v| (-12.0..=12.0).contains(v))
    }
    pub fn preset(preset: EqualizerPreset) -> Self {
        let bands_db = match preset {
            EqualizerPreset::Flat => [0.; 10],
            EqualizerPreset::BassBoost => [5., 5., 4., 2., 0., 0., 0., 0., 0., 0.],
            EqualizerPreset::TrebleBoost => [0., 0., 0., 0., 0., 0., 1., 3., 4., 4.],
            EqualizerPreset::Vocal => [-3., -2., -1., 0., 2., 3., 3., 1., 0., -1.],
            EqualizerPreset::Rock => [4., 3., 1., -1., -2., 0., 2., 3., 3., 2.],
            EqualizerPreset::Pop => [-1., 0., 1., 2., 3., 2., 0., -1., 0., 1.],
            EqualizerPreset::Jazz => [2., 2., 1., 1., -1., -1., 0., 1., 2., 2.],
            EqualizerPreset::Classical => [2., 1., 0., 0., 0., 0., -1., 1., 2., 2.],
        };
        Self {
            enabled: true,
            bands_db,
            ..Self::default()
        }
    }
}
#[derive(Clone, Copy)]
struct Coeff {
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,
}
impl Coeff {
    const ID: Self = Self {
        b0: 1.,
        b1: 0.,
        b2: 0.,
        a1: 0.,
        a2: 0.,
    };
    fn peak(freq: u32, db: f32) -> Self {
        if db == 0. {
            return Self::ID;
        }
        let a = 10f64.powf(f64::from(db) / 40.);
        let w = 2. * std::f64::consts::PI * f64::from(freq) / 48000.;
        let alpha = w.sin() / (2. * 1.414);
        let c = -2. * w.cos();
        let a0 = 1. + alpha / a;
        Self {
            b0: ((1. + alpha * a) / a0) as f32,
            b1: (c / a0) as f32,
            b2: ((1. - alpha * a) / a0) as f32,
            a1: (c / a0) as f32,
            a2: ((1. - alpha / a) / a0) as f32,
        }
    }
}
#[derive(Clone, Copy)]
struct Prepared {
    enabled: bool,
    limit: bool,
    gain: f32,
    coeff: [Coeff; 10],
}
impl Prepared {
    fn new(config: EqualizerConfig) -> Self {
        // Conservative headroom: each peaking stage can boost at most its positive gain.
        let boost = config.bands_db.iter().map(|v| v.max(0.)).sum::<f32>();
        let gain_db = if config.anti_clipping {
            config.preamp_db.min(-boost)
        } else {
            config.preamp_db
        };
        Self {
            enabled: config.enabled,
            limit: config.anti_clipping,
            gain: 10f32.powf(gain_db / 20.),
            coeff: std::array::from_fn(|i| Coeff::peak(EQ_FREQUENCIES_HZ[i], config.bands_db[i])),
        }
    }
    fn words(self) -> [u32; 53] {
        let mut w = [0; 53];
        w[0] = self.enabled as u32;
        w[1] = self.limit as u32;
        w[2] = self.gain.to_bits();
        for (i, c) in self.coeff.iter().enumerate() {
            for (j, v) in [c.b0, c.b1, c.b2, c.a1, c.a2].into_iter().enumerate() {
                w[3 + i * 5 + j] = v.to_bits();
            }
        }
        w
    }
    fn from_words(w: [u32; 53]) -> Self {
        Self {
            enabled: w[0] != 0,
            limit: w[1] != 0,
            gain: f32::from_bits(w[2]),
            coeff: std::array::from_fn(|i| {
                let j = 3 + i * 5;
                Coeff {
                    b0: f32::from_bits(w[j]),
                    b1: f32::from_bits(w[j + 1]),
                    b2: f32::from_bits(w[j + 2]),
                    a1: f32::from_bits(w[j + 3]),
                    a2: f32::from_bits(w[j + 4]),
                }
            }),
        }
    }
}
/// Single control writer, bounded reader. SeqCst ensures coherent snapshots;
/// the callback keeps its prior coefficients when the writer is in flight.
pub(crate) struct EqualizerShared {
    revision: AtomicU32,
    words: [AtomicU32; 53],
}
impl Default for EqualizerShared {
    fn default() -> Self {
        Self {
            revision: AtomicU32::new(0),
            words: Prepared::new(EqualizerConfig::default())
                .words()
                .map(AtomicU32::new),
        }
    }
}
impl EqualizerShared {
    pub(crate) fn set(&self, config: EqualizerConfig) {
        let words = Prepared::new(config).words();
        self.revision.fetch_add(1, Ordering::SeqCst);
        for (slot, value) in self.words.iter().zip(words) {
            slot.store(value, Ordering::SeqCst);
        }
        self.revision.fetch_add(1, Ordering::SeqCst);
    }
}
#[derive(Clone, Copy, Default)]
struct Delay {
    z1: f32,
    z2: f32,
}
pub(crate) struct EqualizerDsp {
    current: Prepared,
    previous: Prepared,
    revision: u32,
    frame: u32,
    channel: usize,
    delay: [[Delay; 10]; 2],
    old_delay: [[Delay; 10]; 2],
    ramp: u32,
}
impl Default for EqualizerDsp {
    fn default() -> Self {
        let p = Prepared::new(EqualizerConfig::default());
        Self {
            current: p,
            previous: p,
            revision: 0,
            frame: 0,
            channel: 0,
            delay: [[Delay::default(); 10]; 2],
            old_delay: [[Delay::default(); 10]; 2],
            ramp: 0,
        }
    }
}
impl EqualizerDsp {
    fn run(p: Prepared, delay: &mut [Delay; 10], x: f32) -> f32 {
        if !p.enabled {
            return x;
        }
        let mut y = x * p.gain;
        for (c, d) in p.coeff.iter().zip(delay) {
            let out = c.b0 * y + d.z1;
            d.z1 = c.b1 * y - c.a1 * out + d.z2;
            d.z2 = c.b2 * y - c.a2 * out;
            // Avoid denormal CPU spikes; recover locally from nonfinite state.
            if !out.is_finite() || !d.z1.is_finite() || !d.z2.is_finite() {
                *d = Delay::default();
                return 0.;
            }
            if d.z1.abs() < 1e-20 {
                d.z1 = 0.;
            }
            if d.z2.abs() < 1e-20 {
                d.z2 = 0.;
            }
            y = out;
        }
        if p.limit { y.clamp(-1., 1.) } else { y }
    }
    pub(crate) fn process(&mut self, shared: &EqualizerShared, x: f32) -> f32 {
        if self.channel == 0 && self.frame.is_multiple_of(64) && self.ramp == 0 {
            let rev = shared.revision.load(Ordering::SeqCst);
            if rev != self.revision && rev.is_multiple_of(2) {
                let w = std::array::from_fn(|i| shared.words[i].load(Ordering::SeqCst));
                if shared.revision.load(Ordering::SeqCst) == rev {
                    self.previous = self.current;
                    self.old_delay = self.delay;
                    self.current = Prepared::from_words(w);
                    self.delay = [[Delay::default(); 10]; 2];
                    self.revision = rev;
                    self.ramp = 480;
                }
            }
        }
        let ch = self.channel;
        let new = Self::run(self.current, &mut self.delay[ch], x);
        let out = if self.ramp > 0 {
            let old = Self::run(self.previous, &mut self.old_delay[ch], x);
            let t = (480 - self.ramp) as f32 / 480.;
            old + (new - old) * t
        } else {
            new
        };
        self.channel ^= 1;
        if self.channel == 0 {
            self.frame = self.frame.wrapping_add(1);
            self.ramp = self.ramp.saturating_sub(1);
        }
        if self.current.enabled && self.current.limit {
            out.clamp(-1., 1.)
        } else {
            out
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn bypass_is_exact_and_presets_valid() {
        let s = EqualizerShared::default();
        let mut d = EqualizerDsp::default();
        for x in [0.0, 0.1, -0.99, 0.7] {
            assert_eq!(d.process(&s, x).to_bits(), x.to_bits());
        }
        for p in [
            EqualizerPreset::Flat,
            EqualizerPreset::BassBoost,
            EqualizerPreset::TrebleBoost,
            EqualizerPreset::Vocal,
            EqualizerPreset::Rock,
            EqualizerPreset::Pop,
            EqualizerPreset::Jazz,
            EqualizerPreset::Classical,
        ] {
            assert!(EqualizerConfig::preset(p).validate());
        }
        assert!(
            !EqualizerConfig {
                preamp_db: f32::NAN,
                ..Default::default()
            }
            .validate()
        );
    }
    fn rms(freq: f32, config: EqualizerConfig) -> f32 {
        let shared = EqualizerShared::default();
        shared.set(config);
        let mut dsp = EqualizerDsp::default();
        let mut sum = 0.;
        for i in 0..48000 {
            let x = 0.1 * (2. * std::f32::consts::PI * freq * i as f32 / 48000.).sin();
            let y = dsp.process(&shared, x);
            let right = dsp.process(&shared, 0.);
            assert_eq!(right, 0.);
            if i >= 24000 {
                sum += y * y;
            }
        }
        (sum / 24000.).sqrt()
    }
    #[test]
    fn actual_frequency_response_preamp_and_headroom() {
        let mut c = EqualizerConfig {
            enabled: true,
            anti_clipping: false,
            ..Default::default()
        };
        c.bands_db[5] = 6.;
        assert!(rms(1000., c) > 0.13);
        assert!(rms(100., c) < 0.08);
        c.bands_db = [0.; 10];
        c.preamp_db = -6.;
        assert!((rms(1000., c) - 0.0354).abs() < 0.002);
        let s = EqualizerShared::default();
        s.set(EqualizerConfig {
            enabled: true,
            preamp_db: 12.,
            bands_db: [12.; 10],
            anti_clipping: true,
        });
        let mut d = EqualizerDsp::default();
        for i in 0..100000 {
            let x = if i % 7 == 0 { -1. } else { 1. };
            let y = d.process(&s, x);
            assert!(y.is_finite() && y.abs() <= 1.);
        }
    }
}
