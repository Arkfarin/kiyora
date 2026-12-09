//! Bounded, local-only waveform cache. Cache keys include the exact audio
//! digest, never just a title or mutable track revision.
use super::*;
use std::collections::VecDeque;

const MAX_ENTRIES: usize = 64;
#[derive(Default)]
pub(super) struct WaveformCache {
    values: VecDeque<(String, u32, Vec<f32>)>,
}
impl WaveformCache {
    fn get(&mut self, digest: &str) -> Option<Vec<f32>> {
        let position = self.values.iter().position(|(id, _, _)| id == digest)?;
        let pair = self.values.remove(position)?;
        if pair.1 != vault_media::WAVEFORM_VERSION || !valid_envelope(&pair.2) {
            return None;
        }
        let result = pair.2.clone();
        self.values.push_back(pair);
        Some(result)
    }
    fn put(&mut self, digest: String, samples: Vec<f32>) {
        self.values.retain(|(id, _, _)| id != &digest);
        if !valid_envelope(&samples) {
            return;
        }
        self.values
            .push_back((digest, vault_media::WAVEFORM_VERSION, samples));
        if self.values.len() > MAX_ENTRIES {
            self.values.pop_front();
        }
    }
}

fn valid_envelope(samples: &[f32]) -> bool {
    samples.len() == vault_media::WAVEFORM_BINS && samples.iter().all(|v| (0.0..=1.0).contains(v))
}

impl Backend {
    /// Only use the actual complete cache copy. For a track with different
    /// alternate source contents, fall back unless the source is unambiguous.
    /// A single bounded worker keeps this optional operation out of the
    /// playback, profile transition and command lanes.
    pub async fn cached_waveform(
        &self,
        session_id: Uuid,
        track_id: Uuid,
        cancel: &CancellationToken,
    ) -> Result<Option<Vec<f32>>, ApiError> {
        let (reader, cache, values, worker) = {
            let guard = self.session.lock().await;
            let session = guard
                .as_ref()
                .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
            check_session(session, session_id)?;
            let reader = session
                .service
                .as_ref()
                .map(VaultService::reader)
                .or_else(|| session.reader.clone())
                .ok_or_else(|| ApiError::new(ErrorCode::NoVault))?;
            (
                reader,
                session.cache.clone(),
                session.waveform_cache.clone(),
                self.waveform_worker.clone(),
            )
        };
        if cancel.is_cancelled() {
            return Ok(None);
        }
        let Some(track) = reader.track(track_id).await? else {
            return Ok(None);
        };
        let Some(source) = track.sources.values().next() else {
            return Ok(None);
        };
        // Multi-source tracks can play an alternate copy. Do not claim a
        // waveform for a different recording with the same track metadata.
        if track.sources.len() > 1
            && (source.sha256.is_none()
                || track.sources.values().any(|s| s.sha256 != source.sha256))
        {
            return Ok(None);
        }
        let keys: Vec<_> = track
            .sources
            .values()
            .map(|s| {
                (
                    media_cache_key(track_id, s.source_id),
                    s.sha256.clone(),
                    s.size_bytes,
                )
            })
            .collect();
        let cancel = cancel.clone();
        let result = tokio::task::spawn_blocking(move || {
            for (key, expected, size) in keys {
                if cancel.is_cancelled() {
                    return None;
                }
                let Ok(Some(entry)) = cache.cached_entry(&key) else {
                    continue;
                };
                if entry.size_bytes > vault_media::WAVEFORM_MAX_BYTES
                    || expected
                        .as_ref()
                        .is_some_and(|d| !d.eq_ignore_ascii_case(&entry.sha256))
                    || size.is_some_and(|s| s != entry.size_bytes)
                {
                    continue;
                }
                if let Some(samples) = values.lock().ok()?.get(&entry.sha256) {
                    return Some(samples);
                }
                // If another preview is decoding, return fallback rather than
                // accumulate jobs competing with playback.
                let Ok(_permit) = worker.clone().try_acquire_owned() else {
                    return None;
                };
                let Ok(Some(lease)) = cache.acquire_for_playback(&key) else {
                    continue;
                };
                if lease.entry.sha256 != entry.sha256 || cancel.is_cancelled() {
                    continue;
                }
                let samples = vault_media::cached_waveform(&lease, &cancel)?;
                values.lock().ok()?.put(entry.sha256, samples.clone());
                return Some(samples);
            }
            None
        })
        .await
        .map_err(|_| ApiError::new(ErrorCode::Internal))?;
        // Fence a profile switch, media rewrite or deleted track while the
        // detached worker was reading local media.
        let current = self.local_reader(session_id).await?.track(track_id).await?;
        Ok(
            if current.as_ref().map(|t| t.updated_order) == Some(track.updated_order) {
                result
            } else {
                None
            },
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cache_rejects_wrong_digest_version_length_and_non_finite_values() {
        let mut cache = WaveformCache::default();
        let samples = vec![0.25; vault_media::WAVEFORM_BINS];
        cache.put("current".into(), samples.clone());
        assert!(cache.get("other").is_none());
        assert_eq!(cache.get("current"), Some(samples.clone()));
        cache
            .values
            .push_back(("stale".into(), vault_media::WAVEFORM_VERSION - 1, samples));
        assert!(cache.get("stale").is_none());
        cache.put("short".into(), vec![0.2]);
        assert!(cache.get("short").is_none());
        cache.put("invalid".into(), vec![f32::NAN; vault_media::WAVEFORM_BINS]);
        assert!(cache.get("invalid").is_none());
    }
}
