use super::*;
use vault_sync::{SmartPage, SmartRules, Wrapped, WrappedPeriod};

const MAX_SCAN_OFFSET: u32 = 100_000;

/// Distinguishes an exhausted catalogue from a scan stopped by the upstream
/// bounded offset. A nonempty page is retained even at the scan limit.
#[derive(Debug, Clone)]
pub struct SmartPlaylistResult {
    pub tracks: Vec<vault_domain::Track>,
    pub next_offset: Option<u32>,
    pub play_history_bounded: bool,
    pub scan_limit_reached: bool,
}

impl From<SmartPage> for SmartPlaylistResult {
    fn from(page: SmartPage) -> Self {
        Self {
            tracks: page.tracks,
            next_offset: page.next_offset.filter(|offset| *offset <= MAX_SCAN_OFFSET),
            play_history_bounded: page.play_history_bounded,
            scan_limit_reached: page
                .next_offset
                .is_some_and(|offset| offset > MAX_SCAN_OFFSET),
        }
    }
}

impl Backend {
    /// A local projection and cache snapshot from one session. No network or
    /// online service is required. Preserve the raw scan cursor on empty pages.
    pub async fn smart_playlist(
        &self,
        session_id: Uuid,
        rules: SmartRules,
        offset: u32,
        limit: u32,
    ) -> Result<SmartPlaylistResult, ApiError> {
        if !(1..=256).contains(&limit)
            || offset > MAX_SCAN_OFFSET
            || [&rules.genre, &rules.artist, &rules.favorite_set]
                .iter()
                .any(|value| {
                    value
                        .as_ref()
                        .is_some_and(|s| s.trim().is_empty() || s.len() > 512)
                })
            || rules
                .min_duration_ms
                .zip(rules.max_duration_ms)
                .is_some_and(|(min, max)| min > max)
        {
            return Err(ApiError::new(ErrorCode::InvalidInput));
        }
        let (context, reader, cache) = self.capture_intelligence(session_id).await?;
        let keys = if rules.offline_only {
            Some(
                tokio::task::spawn_blocking(move || cache.complete_keys())
                    .await
                    .map_err(|_| ApiError::new(ErrorCode::Internal))??,
            )
        } else {
            None
        };
        let result = reader.smart_playlist(rules, keys, offset, limit).await;
        self.check_intelligence(&context, reader.binding()).await?;
        Ok(result?.into())
    }

    /// Device-local qualified listening ledger only. Missing legacy dates or
    /// deleted metadata are not reconstructed from aggregate counters.
    pub async fn wrapped(
        &self,
        session_id: Uuid,
        period: WrappedPeriod,
        now_ms: u64,
        top: u32,
    ) -> Result<Wrapped, ApiError> {
        if !(1..=50).contains(&top) {
            return Err(ApiError::new(ErrorCode::InvalidInput));
        }
        let (context, reader, _) = self.capture_intelligence(session_id).await?;
        let result = reader.wrapped(period, now_ms, top).await;
        self.check_intelligence(&context, reader.binding()).await?;
        Ok(result?)
    }

    async fn capture_intelligence(
        &self,
        session_id: Uuid,
    ) -> Result<(Context, ProjectionReader, vault_media::CacheManager), ApiError> {
        let guard = self.session.lock().await;
        let session = guard
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::NoProfile))?;
        check_session(session, session_id)?;
        let reader = intelligence_reader(session)?;
        Ok((session.context.clone(), reader, session.cache.clone()))
    }

    async fn check_intelligence(
        &self,
        context: &Context,
        binding: Binding,
    ) -> Result<(), ApiError> {
        let guard = self.session.lock().await;
        let session = guard
            .as_ref()
            .ok_or_else(|| ApiError::new(ErrorCode::Conflict))?;
        check_session(session, context.session_id)?;
        if session.context.profile_id != context.profile_id
            || session.context.vault_id != context.vault_id
            || intelligence_reader(session)?.binding() != binding
        {
            return Err(ApiError::new(ErrorCode::Conflict));
        }
        Ok(())
    }
}

fn intelligence_reader(session: &Session) -> Result<ProjectionReader, ApiError> {
    session
        .service
        .as_ref()
        .map(VaultService::reader)
        .or_else(|| session.reader.clone())
        .ok_or_else(|| {
            ApiError::new(if session.repair_required {
                ErrorCode::DatabaseCorrupt
            } else {
                ErrorCode::NoVault
            })
        })
}

#[cfg(test)]
#[allow(
    clippy::unwrap_used,
    reason = "database fixtures and expected successful operations are test assertions"
)]
mod tests {
    use super::*;
    use vault_domain::{Action, ChatId, Event, MessageId, Metadata, Source, UserId};

    #[tokio::test]
    async fn local_stats_preserve_empty_pages_qualified_counts_and_profile_fences() {
        let root = tempfile::tempdir().unwrap();
        let backend = Backend::new(ProfileStore::at(root.path()).unwrap(), "missing-tdjson.so");
        let first = backend.create_profile("First".into()).unwrap();
        let second = backend.create_profile("Second".into()).unwrap();
        let context = backend
            .switch_profile(first.profile_id)
            .await
            .unwrap()
            .context;
        let binding = Binding {
            vault_id: Uuid::new_v4(),
            owner_id: UserId::new(42).unwrap(),
            chat_id: ChatId::new(-100).unwrap(),
        };
        let mut db = Database::memory(binding).unwrap();
        db.apply_record(
            MessageId::new(1).unwrap(),
            &Record::Init(VaultInit {
                vault_id: binding.vault_id,
                owner_telegram_user_id: binding.owner_id,
                created_by: "fixture".into(),
                created_at_utc: "2026-12-07T00:00:00Z".into(),
            }),
        )
        .unwrap();
        let track = Uuid::new_v4();
        db.apply_record(
            MessageId::new(10).unwrap(),
            &Record::Event(Box::new(Event {
                vault_id: binding.vault_id,
                op_id: Uuid::new_v4(),
                device_id: "fixture".into(),
                base_generation: 0,
                entity_id: track,
                action: Action::TrackRegister {
                    metadata: Metadata {
                        title: "Song".into(),
                        performer: "Artist".into(),
                        genre: "Rock".into(),
                        duration_ms: 120_000,
                        ..Default::default()
                    },
                    source: Source {
                        source_id: Uuid::new_v4(),
                        chat_id: binding.chat_id,
                        message_id: MessageId::new(9).unwrap(),
                        sha256: None,
                        size_bytes: None,
                    },
                },
            })),
        )
        .unwrap();
        let reader = ProjectionReader::new(db);
        backend.session.lock().await.as_mut().unwrap().reader = Some(reader.clone());
        let empty = backend
            .wrapped(context.session_id, WrappedPeriod::AllTime, 1000, 5)
            .await
            .unwrap();
        assert_eq!(empty.total_plays, 0);
        assert_eq!(empty.earliest_recorded_ms, None);
        let playback = Uuid::new_v4();
        reader
            .record_completed_play(track, playback, 100)
            .await
            .unwrap();
        reader
            .record_completed_play(track, playback, 100)
            .await
            .unwrap();
        let report = backend
            .wrapped(context.session_id, WrappedPeriod::AllTime, 1000, 5)
            .await
            .unwrap();
        assert_eq!(report.total_plays, 1);
        assert_eq!(report.top_tracks[0].track_id, track);
        assert_eq!(report.earliest_recorded_ms, Some(100));
        let page = backend
            .smart_playlist(
                context.session_id,
                SmartRules {
                    genre: Some("Jazz".into()),
                    ..Default::default()
                },
                0,
                1,
            )
            .await
            .unwrap();
        assert!(page.tracks.is_empty());
        assert_eq!(page.next_offset, Some(1));
        let page = backend
            .smart_playlist(
                context.session_id,
                SmartRules {
                    min_plays: Some(1),
                    ..Default::default()
                },
                0,
                1,
            )
            .await
            .unwrap();
        assert_eq!(page.tracks[0].track_id, track);
        assert!(page.play_history_bounded);
        let page = backend
            .smart_playlist(
                context.session_id,
                SmartRules {
                    offline_only: true,
                    ..Default::default()
                },
                0,
                1,
            )
            .await
            .unwrap();
        assert!(page.tracks.is_empty());
        assert!(
            backend
                .smart_playlist(context.session_id, SmartRules::default(), 0, 257)
                .await
                .is_err()
        );
        assert!(
            backend
                .wrapped(context.session_id, WrappedPeriod::AllTime, 1000, 51)
                .await
                .is_err()
        );
        // Verify a captured read is rejected even on a same-session rebind.
        let (captured, _, _) = backend
            .capture_intelligence(context.session_id)
            .await
            .unwrap();
        let other_binding = Binding {
            vault_id: Uuid::new_v4(),
            ..binding
        };
        backend.session.lock().await.as_mut().unwrap().reader = Some(ProjectionReader::new(
            Database::memory(other_binding).unwrap(),
        ));
        assert!(
            backend
                .check_intelligence(&captured, binding)
                .await
                .is_err()
        );
        backend.switch_profile(second.profile_id).await.unwrap();
        assert!(
            backend
                .check_intelligence(&captured, binding)
                .await
                .is_err()
        );
        assert!(
            backend
                .wrapped(context.session_id, WrappedPeriod::AllTime, 1000, 5)
                .await
                .is_err()
        );
        backend.shutdown().await.unwrap();
    }
}
