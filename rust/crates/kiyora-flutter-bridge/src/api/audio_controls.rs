//! Device-local audio controls; no remote vault mutations.
use super::{BridgeError, id, runtime};
use vault_core::{ApiError, ErrorCode};

#[derive(Debug, Clone)]
pub struct EqualizerConfig {
    pub enabled: bool,
    pub preamp_db: f32,
    pub bands_db: Vec<f32>,
    pub anti_clipping: bool,
}

impl From<vault_media::EqualizerConfig> for EqualizerConfig {
    fn from(config: vault_media::EqualizerConfig) -> Self {
        Self {
            enabled: config.enabled,
            preamp_db: config.preamp_db,
            bands_db: config.bands_db.to_vec(),
            anti_clipping: config.anti_clipping,
        }
    }
}

impl TryFrom<EqualizerConfig> for vault_media::EqualizerConfig {
    type Error = BridgeError;
    fn try_from(config: EqualizerConfig) -> Result<Self, Self::Error> {
        let value = Self {
            enabled: config.enabled,
            preamp_db: config.preamp_db,
            bands_db: config
                .bands_db
                .try_into()
                .map_err(|_| ApiError::new(ErrorCode::InvalidInput))?,
            anti_clipping: config.anti_clipping,
        };
        if !value.validate() {
            return Err(ApiError::new(ErrorCode::InvalidInput).into());
        }
        Ok(value)
    }
}

#[derive(Debug, Clone, Copy)]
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

pub fn equalizer_preset(preset: EqualizerPreset) -> EqualizerConfig {
    use vault_media::EqualizerPreset as P;
    vault_media::EqualizerConfig::preset(match preset {
        EqualizerPreset::Flat => P::Flat,
        EqualizerPreset::BassBoost => P::BassBoost,
        EqualizerPreset::TrebleBoost => P::TrebleBoost,
        EqualizerPreset::Vocal => P::Vocal,
        EqualizerPreset::Rock => P::Rock,
        EqualizerPreset::Pop => P::Pop,
        EqualizerPreset::Jazz => P::Jazz,
        EqualizerPreset::Classical => P::Classical,
    })
    .into()
}

pub fn equalizer_frequencies_hz() -> Vec<u32> {
    vault_media::EQ_FREQUENCIES_HZ.to_vec()
}

#[derive(Debug, Clone)]
pub struct EqualizerStatus {
    pub configured: EqualizerConfig,
    pub applied: Option<EqualizerConfig>,
    pub runtime_update_accepted: Option<bool>,
}

impl From<vault_core::EqualizerStatus> for EqualizerStatus {
    fn from(status: vault_core::EqualizerStatus) -> Self {
        Self {
            configured: status.configured.into(),
            applied: status.applied.map(Into::into),
            runtime_update_accepted: status.runtime_update_accepted,
        }
    }
}

pub async fn equalizer(session_id: String) -> Result<EqualizerStatus, BridgeError> {
    Ok(runtime()
        .await?
        .backend
        .equalizer(id(&session_id)?)
        .await?
        .into())
}

pub async fn set_equalizer(
    session_id: String,
    config: EqualizerConfig,
) -> Result<EqualizerStatus, BridgeError> {
    Ok(runtime()
        .await?
        .backend
        .set_equalizer(id(&session_id)?, config.try_into()?)
        .await?
        .into())
}

#[derive(Debug, Clone)]
pub struct SleepTimerState {
    pub remaining_ms: u64,
    pub active: bool,
    pub expired: bool,
    pub end_of_track: bool,
}

impl From<vault_media::SleepTimerState> for SleepTimerState {
    fn from(state: vault_media::SleepTimerState) -> Self {
        Self {
            remaining_ms: state.remaining_ms,
            active: state.active,
            expired: state.expired,
            end_of_track: state.end_of_track,
        }
    }
}

pub async fn sleep_timer(session_id: String) -> Result<SleepTimerState, BridgeError> {
    Ok(runtime()
        .await?
        .backend
        .sleep_timer(id(&session_id)?)
        .await?
        .into())
}

/// Successful return means the command was admitted; poll sleep_timer for
/// the engine's actual countdown, including asynchronous cancellation.
pub async fn set_sleep_timer(session_id: String, duration_ms: u64) -> Result<(), BridgeError> {
    Ok(runtime()
        .await?
        .backend
        .set_sleep_timer(id(&session_id)?, duration_ms)
        .await?)
}

pub async fn set_sleep_timer_end_of_track(session_id: String) -> Result<(), BridgeError> {
    Ok(runtime()
        .await?
        .backend
        .set_sleep_timer_end_of_track(id(&session_id)?)
        .await?)
}

pub async fn cancel_sleep_timer(session_id: String) -> Result<(), BridgeError> {
    Ok(runtime()
        .await?
        .backend
        .cancel_sleep_timer(id(&session_id)?)
        .await?)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn equalizer_dto_rejects_bad_band_count_and_nonfinite_values() {
        let mut config = equalizer_preset(EqualizerPreset::Rock);
        assert_eq!(config.bands_db.len(), equalizer_frequencies_hz().len());
        assert!(vault_media::EqualizerConfig::try_from(config.clone()).is_ok());
        config.bands_db.pop();
        assert!(vault_media::EqualizerConfig::try_from(config).is_err());
        let mut config = equalizer_preset(EqualizerPreset::Flat);
        config.preamp_db = f32::INFINITY;
        assert!(vault_media::EqualizerConfig::try_from(config).is_err());
    }
}
