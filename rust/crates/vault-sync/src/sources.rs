use crate::{ProjectionReader, SyncEngine, SyncError};
use serde::{Deserialize, Serialize};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;
use vault_domain::{ChatId, MessageId, Source};
use vault_telegram::{RemoteFile, Telegram, TelegramError};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum SourceAvailability {
    Unknown,
    Available,
    Unavailable,
    FailedRetryable,
    FailedPermanent,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct SourceHealth {
    pub track_id: Uuid,
    pub source_id: Uuid,
    #[schemars(with = "String")]
    pub chat_id: ChatId,
    #[schemars(with = "String")]
    pub message_id: MessageId,
    pub availability: SourceAvailability,
}

impl ProjectionReader {
    pub async fn source_health(&self, track_id: Uuid) -> Result<Vec<SourceHealth>, SyncError> {
        // One indexed track read and one DB-worker job, independent of the
        // library's size. Avoid reconstructing all receipts/tracks and starting
        // a blocking task for each source when showing health on mobile.
        let saved = self
            .read(move |db| {
                let Some(track) = db.track(track_id)? else {
                    return Ok(None);
                };
                let mut saved = Vec::with_capacity(track.sources.len());
                for source in track.sources.values() {
                    let key = format!("source.health.v1:{track_id}:{}", source.source_id);
                    saved.push((source.clone(), db.local_setting(&key)?));
                }
                Ok(Some(saved))
            })
            .await?
            .ok_or(SyncError::MediaSourceMissing)?;
        let mut result = Vec::with_capacity(saved.len());
        for (source, raw) in saved {
            let saved = raw
                .map(|raw| serde_json::from_str::<SourceHealth>(&raw))
                .transpose()
                .map_err(|_| SyncError::Integrity)?;
            result.push(
                saved
                    .filter(|saved| {
                        saved.track_id == track_id
                            && saved.source_id == source.source_id
                            && saved.chat_id == source.chat_id
                            && saved.message_id == source.message_id
                    })
                    .unwrap_or(SourceHealth {
                        track_id,
                        source_id: source.source_id,
                        chat_id: source.chat_id,
                        message_id: source.message_id,
                        availability: SourceAvailability::Unknown,
                    }),
            );
        }
        Ok(result)
    }
}

impl<T: Telegram> SyncEngine<T> {
    pub(crate) async fn probe_source(
        &self,
        track_id: Uuid,
        source: &Source,
        cancel: &CancellationToken,
    ) -> Result<RemoteFile, SyncError> {
        let remote = self
            .transport
            .message(source.chat_id, source.message_id, cancel)
            .await;
        let (availability, result) = match remote {
            Ok(Some(message)) => match message.file {
                Some(file)
                    if source
                        .size_bytes
                        .is_none_or(|size| u64::try_from(file.size).ok() == Some(size)) =>
                {
                    (SourceAvailability::Available, Ok(file))
                }
                _ => (
                    SourceAvailability::Unavailable,
                    Err(SyncError::MediaSourceMissing),
                ),
            },
            Ok(None) | Err(TelegramError::Request { code: 404 }) => (
                SourceAvailability::Unavailable,
                Err(SyncError::MediaSourceMissing),
            ),
            Err(TelegramError::Cancelled) => return Err(TelegramError::Cancelled.into()),
            Err(error) => {
                let availability = if matches!(
                    error,
                    TelegramError::Timeout
                        | TelegramError::RateLimited { .. }
                        | TelegramError::Backpressure
                        | TelegramError::UpdatesLost
                        | TelegramError::Request { code: 500..=599 }
                ) {
                    SourceAvailability::FailedRetryable
                } else {
                    SourceAvailability::FailedPermanent
                };
                (availability, Err(SyncError::Telegram(error)))
            }
        };
        let health = SourceHealth {
            track_id,
            source_id: source.source_id,
            chat_id: source.chat_id,
            message_id: source.message_id,
            availability,
        };
        self.set_local_setting(
            format!("source.health.v1:{track_id}:{}", source.source_id),
            serde_json::to_string(&health).map_err(|_| SyncError::Integrity)?,
        )
        .await?;
        result
    }

    pub async fn check_sources(
        &mut self,
        track_id: Option<Uuid>,
        cancel: &CancellationToken,
    ) -> Result<Vec<SourceHealth>, SyncError> {
        self.require_online(cancel).await?;
        let state = self.state().await?;
        if track_id.is_some_and(|id| !state.tracks.contains_key(&id)) {
            return Err(SyncError::MediaSourceMissing);
        }
        let mut result = Vec::new();
        for (id, track) in &state.tracks {
            if track_id.is_some_and(|expected| expected != *id) {
                continue;
            }
            for source in track.sources.values() {
                if source.chat_id != self.binding.chat_id {
                    return Err(SyncError::Integrity);
                }
                match self.probe_source(*id, source, cancel).await {
                    Ok(_) | Err(SyncError::MediaSourceMissing) => {}
                    Err(error) => return Err(error),
                }
            }
            result.extend(self.reader().source_health(*id).await?);
        }
        Ok(result)
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;
    use vault_db::{Binding, Database};
    use vault_domain::{Action, Event, Metadata, Outcome, UserId};
    use vault_protocol::Record;

    #[tokio::test]
    async fn source_health_reads_saved_sources_and_ignores_stale_metadata() {
        let binding = Binding {
            vault_id: Uuid::new_v4(),
            owner_id: UserId::new(42).unwrap(),
            chat_id: ChatId::new(-100).unwrap(),
        };
        let mut db = Database::memory(binding).unwrap();
        let track_id = Uuid::new_v4();
        let sources: Vec<_> = (0..3)
            .map(|i| Source {
                source_id: Uuid::from_u128(100 + i),
                chat_id: binding.chat_id,
                message_id: MessageId::new(100 + i as i64).unwrap(),
                sha256: None,
                size_bytes: None,
            })
            .collect();
        for (i, source) in sources.iter().enumerate() {
            let action = if i == 0 {
                Action::TrackRegister {
                    metadata: Metadata {
                        title: "Test".into(),
                        ..Default::default()
                    },
                    source: source.clone(),
                }
            } else {
                Action::SourceRelink {
                    source: source.clone(),
                }
            };
            let record = Record::Event(Box::new(Event {
                vault_id: binding.vault_id,
                op_id: Uuid::new_v4(),
                device_id: "test".into(),
                base_generation: 0,
                entity_id: track_id,
                action,
            }));
            assert_eq!(
                db.apply_record(MessageId::new(200 + i as i64).unwrap(), &record)
                    .unwrap(),
                Some(Outcome::Applied)
            );
        }

        for (index, availability) in [
            SourceAvailability::Available,
            SourceAvailability::Unavailable,
        ]
        .into_iter()
        .enumerate()
        {
            let source = &sources[index];
            let health = SourceHealth {
                track_id,
                source_id: source.source_id,
                chat_id: binding.chat_id,
                message_id: if index == 0 {
                    source.message_id
                } else {
                    MessageId::new(999).unwrap() // stale source identity
                },
                availability,
            };
            db.set_local_setting(
                &format!("source.health.v1:{track_id}:{}", source.source_id),
                &serde_json::to_string(&health).unwrap(),
            )
            .unwrap();
        }
        let reader = ProjectionReader::new(db);
        let result = reader.source_health(track_id).await.unwrap();
        assert_eq!(result.len(), 3);
        assert_eq!(result[0].availability, SourceAvailability::Available);
        assert_eq!(result[1].availability, SourceAvailability::Unknown);
        assert_eq!(result[2].availability, SourceAvailability::Unknown);
        assert_eq!(
            reader
                .existing_track_ids(vec![track_id, Uuid::new_v4(), track_id])
                .await
                .unwrap(),
            std::collections::BTreeSet::from([track_id])
        );
        assert!(matches!(
            reader.source_health(Uuid::new_v4()).await,
            Err(SyncError::MediaSourceMissing)
        ));
    }
}
