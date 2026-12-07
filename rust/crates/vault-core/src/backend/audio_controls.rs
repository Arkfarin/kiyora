use super::*;
use std::{
    io::{Read, Write},
    time::Duration,
};
use vault_media::{EqualizerConfig, MAX_SLEEP_TIMER, PlaybackState, SleepTimerState};

const EQUALIZER_FILE: &str = "audio-equalizer.json";

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct EqualizerStatus {
    /// Durable desired configuration, even when no audio device is open.
    pub configured: EqualizerConfig,
    /// Actual engine snapshot; asynchronous commands can still be pending.
    pub applied: Option<EqualizerConfig>,
    /// Set calls report command admission; None means no engine or a read call.
    pub runtime_update_accepted: Option<bool>,
}

fn read_equalizer(lease: &ProfileLease) -> Result<EqualizerConfig, ApiError> {
    let path = lease.directory().join(EQUALIZER_FILE);
    let metadata = match std::fs::symlink_metadata(&path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Ok(EqualizerConfig::default());
        }
        Err(error) => return Err(error.into()),
    };
    if !metadata.is_file() || metadata.len() > 4096 {
        return Err(ApiError::new(ErrorCode::Integrity));
    }
    let mut bytes = Vec::new();
    std::fs::File::open(path)?
        .take(4097)
        .read_to_end(&mut bytes)?;
    if bytes.len() > 4096 {
        return Err(ApiError::new(ErrorCode::Integrity));
    }
    let config: EqualizerConfig =
        serde_json::from_slice(&bytes).map_err(|_| ApiError::new(ErrorCode::Integrity))?;
    if !config.validate() {
        return Err(ApiError::new(ErrorCode::Integrity));
    }
    Ok(config)
}

pub(super) fn load_equalizer(lease: &ProfileLease) -> EqualizerConfig {
    read_equalizer(lease).unwrap_or_else(|error| {
        tracing::warn!(code = ?error.code, "optional equalizer settings unavailable");
        EqualizerConfig::default()
    })
}

fn save_equalizer(lease: &ProfileLease, config: EqualizerConfig) -> Result<(), ApiError> {
    let bytes = serde_json::to_vec(&config).map_err(|_| ApiError::new(ErrorCode::Internal))?;
    let mut file = tempfile::NamedTempFile::new_in(lease.directory())?;
    file.write_all(&bytes)?;
    file.as_file().sync_all()?;
    file.persist(lease.directory().join(EQUALIZER_FILE))
        .map_err(|error| ApiError::from(error.error))?;
    #[cfg(unix)]
    std::fs::File::open(lease.directory())?.sync_all()?;
    Ok(())
}

fn equalizer_status(session: &Session, runtime_update_accepted: Option<bool>) -> EqualizerStatus {
    EqualizerStatus {
        configured: session.equalizer_config,
        applied: session.playback.as_ref().map(|engine| engine.equalizer()),
        runtime_update_accepted,
    }
}

impl Backend {
    pub async fn equalizer(&self, session_id: Uuid) -> Result<EqualizerStatus, ApiError> {
        let guard = self.session.lock().await;
        let session = guard
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(session, session_id)?;
        Ok(equalizer_status(session, None))
    }

    /// Persist the desired setting independently of the device command queue.
    /// If runtime admission fails, report it explicitly with the actual state;
    /// the saved preference will be used on the next engine creation.
    pub async fn set_equalizer(
        &self,
        session_id: Uuid,
        config: EqualizerConfig,
    ) -> Result<EqualizerStatus, ApiError> {
        if !config.validate() {
            return Err(ApiError::new(ErrorCode::InvalidInput));
        }
        let mut guard = self.session.clone().lock_owned().await;
        tokio::task::spawn_blocking(move || {
            let session = guard
                .as_mut()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(session, session_id)?;
            if config != session.equalizer_config {
                save_equalizer(&session.lease, config)?;
                session.equalizer_config = config;
            }
            let accepted = session
                .playback
                .as_ref()
                .map(|engine| engine.set_equalizer(config).is_ok());
            Ok(equalizer_status(session, accepted))
        })
        .await
        .map_err(|_| ApiError::new(ErrorCode::Internal))?
    }

    pub async fn sleep_timer(&self, session_id: Uuid) -> Result<SleepTimerState, ApiError> {
        let guard = self.session.lock().await;
        let session = guard
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(session, session_id)?;
        Ok(session
            .playback
            .as_ref()
            .map(|engine| engine.sleep_timer())
            .unwrap_or_default())
    }

    /// Arm the existing worker only. A stopped/pending/restored queue cannot
    /// create an audio device or resurrect a cancelled playback generation.
    pub async fn set_sleep_timer(
        &self,
        session_id: Uuid,
        duration_ms: u64,
    ) -> Result<(), ApiError> {
        let duration = Duration::from_millis(duration_ms);
        if duration.is_zero() || duration > MAX_SLEEP_TIMER {
            return Err(ApiError::new(ErrorCode::InvalidInput));
        }
        let guard = self.session.lock().await;
        let session = guard
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(session, session_id)?;
        let engine = session
            .playback
            .as_ref()
            .filter(|engine| {
                session.playback_id.is_some()
                    && matches!(
                        engine.state(),
                        PlaybackState::Playing { .. }
                            | PlaybackState::Paused { .. }
                            | PlaybackState::Buffering { .. }
                    )
            })
            .ok_or_else(|| ApiError::new(ErrorCode::PlaybackUnavailable))?;
        Ok(engine.set_sleep_timer(duration)?)
    }

    pub async fn set_sleep_timer_end_of_track(&self, session_id: Uuid) -> Result<(), ApiError> {
        let mut guard = self.session.lock().await;
        let session = guard
            .as_mut()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(session, session_id)?;
        self.reconcile_staged_successor(session, false);
        let occurrence = session
            .playback_id
            .ok_or_else(|| ApiError::new(ErrorCode::PlaybackUnavailable))?;
        let engine = session
            .playback
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::PlaybackUnavailable))?;
        engine.set_sleep_timer_end_for_occurrence(Some(occurrence))?;
        Ok(())
    }

    pub async fn cancel_sleep_timer(&self, session_id: Uuid) -> Result<(), ApiError> {
        let guard = self.session.lock().await;
        let session = guard
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(session, session_id)?;
        if let Some(engine) = &session.playback {
            engine.cancel_sleep_timer()?;
        }
        Ok(())
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;
    use vault_media::EqualizerPreset;

    #[tokio::test]
    async fn equalizer_is_durable_profile_local_without_opening_playback() {
        let root = tempfile::tempdir().unwrap();
        let backend = Backend::new(ProfileStore::at(root.path()).unwrap(), "missing-tdjson.so");
        let first = backend.create_profile("First".into()).unwrap();
        let second = backend.create_profile("Second".into()).unwrap();
        let a = backend
            .switch_profile(first.profile_id)
            .await
            .unwrap()
            .context
            .session_id;
        let config = EqualizerConfig::preset(EqualizerPreset::Rock);
        let status = backend.set_equalizer(a, config).await.unwrap();
        assert_eq!(status.configured, config);
        assert_eq!(status.applied, None);
        assert_eq!(status.runtime_update_accepted, None);
        assert_eq!(
            backend.sleep_timer(a).await.unwrap(),
            SleepTimerState::default()
        );
        assert_eq!(
            backend.set_sleep_timer(a, 60_000).await.unwrap_err().code,
            ErrorCode::PlaybackUnavailable
        );
        assert_eq!(
            backend.set_sleep_timer(a, 0).await.unwrap_err().code,
            ErrorCode::InvalidInput
        );
        backend.cancel_sleep_timer(a).await.unwrap();
        assert_eq!(
            backend
                .set_sleep_timer_end_of_track(a)
                .await
                .unwrap_err()
                .code,
            ErrorCode::PlaybackUnavailable
        );
        let invalid = EqualizerConfig {
            preamp_db: f32::NAN,
            ..config
        };
        assert_eq!(
            backend.set_equalizer(a, invalid).await.unwrap_err().code,
            ErrorCode::InvalidInput
        );
        assert!(
            backend
                .session
                .lock()
                .await
                .as_ref()
                .unwrap()
                .playback
                .is_none()
        );
        let b = backend
            .switch_profile(second.profile_id)
            .await
            .unwrap()
            .context
            .session_id;
        assert_eq!(
            backend.equalizer(b).await.unwrap().configured,
            EqualizerConfig::default()
        );
        assert!(backend.equalizer(a).await.is_err());
        assert!(backend.cancel_sleep_timer(a).await.is_err());
        assert!(backend.set_sleep_timer_end_of_track(a).await.is_err());
        let a2 = backend
            .switch_profile(first.profile_id)
            .await
            .unwrap()
            .context
            .session_id;
        assert_eq!(backend.equalizer(a2).await.unwrap().configured, config);
        assert_eq!(backend.equalizer(a2).await.unwrap().applied, None);
        backend.shutdown().await.unwrap();
    }
}
