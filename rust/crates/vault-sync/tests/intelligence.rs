#![allow(clippy::unwrap_used)]
use uuid::Uuid;
use vault_db::{Binding, Database};
use vault_domain::{Action, ChatId, Event, MessageId, Metadata, Source, UserId};
use vault_protocol::{Record, VaultInit};
use vault_sync::{ProjectionReader, SmartRules, WrappedPeriod};

const DAY: u64 = 86_400_000;
fn binding() -> Binding {
    Binding {
        vault_id: Uuid::new_v4(),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    }
}
#[allow(clippy::too_many_arguments)]
fn register(
    db: &mut Database,
    b: Binding,
    id: Uuid,
    source_id: Uuid,
    order: i64,
    title: &str,
    genre: &str,
    artist: &str,
    duration: u64,
) {
    db.apply_record(
        MessageId::new(order).unwrap(),
        &Record::Event(Box::new(Event {
            vault_id: b.vault_id,
            op_id: Uuid::new_v4(),
            device_id: "test".into(),
            base_generation: 0,
            entity_id: id,
            action: Action::TrackRegister {
                metadata: Metadata {
                    title: title.into(),
                    genre: genre.into(),
                    performer: artist.into(),
                    album: format!("{artist} Album"),
                    duration_ms: duration,
                    ..Default::default()
                },
                source: Source {
                    source_id,
                    chat_id: b.chat_id,
                    message_id: MessageId::new(order - 1).unwrap(),
                    sha256: None,
                    size_bytes: None,
                },
            },
        })),
    )
    .unwrap();
}
fn initialize(db: &mut Database, b: Binding) {
    db.apply_record(
        MessageId::new(1).unwrap(),
        &Record::Init(VaultInit {
            vault_id: b.vault_id,
            owner_telegram_user_id: b.owner_id,
            created_by: "test".into(),
            created_at_utc: "2026-12-07T00:00:00Z".into(),
        }),
    )
    .unwrap();
}
#[tokio::test]
async fn smart_rules_and_pagination_use_real_tracks_and_cache_sources() {
    let b = binding();
    let mut db = Database::memory(b).unwrap();
    initialize(&mut db, b);
    let a = Uuid::from_u128(1);
    let c = Uuid::from_u128(2);
    let source = Uuid::new_v4();
    register(&mut db, b, a, source, 10, "One", "Rock", "Artist", 120_000);
    register(
        &mut db,
        b,
        c,
        Uuid::new_v4(),
        20,
        "Two",
        "Jazz",
        "Other",
        180_000,
    );
    db.apply_record(
        MessageId::new(30).unwrap(),
        &Record::Event(Box::new(Event {
            vault_id: b.vault_id,
            op_id: Uuid::new_v4(),
            device_id: "test".into(),
            base_generation: 0,
            entity_id: a,
            action: Action::FavoriteSet {
                set_name: "Liked".into(),
                value: true,
            },
        })),
    )
    .unwrap();
    let reader = ProjectionReader::new(db);
    reader
        .record_completed_play(a, Uuid::new_v4(), 100)
        .await
        .unwrap();
    let rules = SmartRules {
        genre: Some("rock".into()),
        artist: Some("ARTIST".into()),
        min_duration_ms: Some(100_000),
        max_duration_ms: Some(150_000),
        min_plays: Some(1),
        last_listened_since_ms: Some(100),
        favorite_set: Some("Liked".into()),
        offline_only: true,
    };
    let page = reader
        .smart_playlist(rules.clone(), Some(vec![format!("{a}:{source}")]), 0, 1)
        .await
        .unwrap();
    assert_eq!(
        page.tracks.iter().map(|t| t.track_id).collect::<Vec<_>>(),
        vec![a]
    );
    assert!(page.play_history_bounded);
    assert!(
        reader
            .smart_playlist(
                rules.clone(),
                Some(vec![format!("{a}:{}", Uuid::new_v4())]),
                0,
                1
            )
            .await
            .unwrap()
            .tracks
            .is_empty()
    );
    assert!(reader.smart_playlist(rules, None, 0, 1).await.is_err());
    let page = reader
        .smart_playlist(
            SmartRules {
                genre: Some("Jazz".into()),
                ..Default::default()
            },
            None,
            0,
            1,
        )
        .await
        .unwrap();
    assert!(page.tracks.is_empty());
    assert_eq!(page.next_offset, Some(1));
    let page = reader
        .smart_playlist(
            SmartRules {
                genre: Some("Jazz".into()),
                ..Default::default()
            },
            None,
            1,
            1,
        )
        .await
        .unwrap();
    assert_eq!(page.tracks[0].track_id, c);
}
#[tokio::test]
async fn wrapped_counts_real_occurrences_by_period_and_survives_restart() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("db.sqlite");
    let b = binding();
    let mut db = Database::open(&path, b).unwrap();
    initialize(&mut db, b);
    let a = Uuid::from_u128(1);
    let c = Uuid::from_u128(2);
    register(
        &mut db,
        b,
        a,
        Uuid::new_v4(),
        10,
        "One",
        "Rock",
        "Artist",
        120_000,
    );
    register(
        &mut db,
        b,
        c,
        Uuid::new_v4(),
        20,
        "Two",
        "Jazz",
        "Other",
        180_000,
    );
    let now = 500 * DAY;
    let legacy = Uuid::new_v4();
    db.record_completed_play(a, legacy, now).unwrap();
    let reader = ProjectionReader::new(db);
    reader.record_completed_play(a, legacy, now).await.unwrap();
    let same = Uuid::new_v4();
    reader
        .record_completed_play(a, same, now - 7 * DAY)
        .await
        .unwrap();
    reader.record_completed_play(a, same, now).await.unwrap();
    reader
        .record_completed_play(c, Uuid::new_v4(), now - 10 * DAY)
        .await
        .unwrap();
    reader
        .record_completed_play(a, Uuid::new_v4(), now - 50 * DAY)
        .await
        .unwrap();
    reader
        .record_completed_play(c, Uuid::new_v4(), now - 400 * DAY)
        .await
        .unwrap();
    reader
        .record_completed_play(a, Uuid::new_v4(), now + DAY)
        .await
        .unwrap();
    drop(reader);
    let reader = ProjectionReader::new(Database::open(&path, b).unwrap());
    reader.record_completed_play(a, same, now).await.unwrap();
    for (period, count) in [
        (WrappedPeriod::Week, 1),
        (WrappedPeriod::Month, 2),
        (WrappedPeriod::Year, 3),
        (WrappedPeriod::AllTime, 4),
    ] {
        let wrapped = reader.wrapped(period, now, 10).await.unwrap();
        assert_eq!(wrapped.total_plays, count);
        assert_eq!(wrapped.earliest_recorded_ms, Some(now - 400 * DAY));
        assert_eq!(
            wrapped.top_tracks.iter().map(|t| t.plays).sum::<u64>(),
            count
        );
    }
    let wrapped = reader.wrapped(WrappedPeriod::Year, now, 10).await.unwrap();
    assert_eq!(wrapped.top_tracks[0].track_id, a);
    assert_eq!(wrapped.top_artists[0].name, "Artist");
    assert_eq!(wrapped.top_albums[0].name, "Artist — Artist Album");
    assert_eq!(wrapped.top_genres[0].name, "Rock");
    assert_eq!(wrapped.activity_by_day.len(), 3);
    assert_eq!(wrapped.activity_by_day[0].day_start_ms, now - 50 * DAY);
    assert_eq!(wrapped.activity_by_day[2].day_start_ms, now - 7 * DAY);
    assert!(!wrapped.day_activity_truncated);
    assert!(reader.record_completed_play(c, same, now).await.is_err());
}

#[tokio::test]
async fn all_time_daily_activity_is_bounded_and_discloses_truncation() {
    let b = binding();
    let mut db = Database::memory(b).unwrap();
    initialize(&mut db, b);
    let track = Uuid::new_v4();
    register(
        &mut db,
        b,
        track,
        Uuid::new_v4(),
        10,
        "One",
        "Rock",
        "Artist",
        120_000,
    );
    let reader = ProjectionReader::new(db);
    let now = 500 * DAY;
    for day in 0..370 {
        reader
            .record_completed_play(track, Uuid::new_v4(), now - day * DAY)
            .await
            .unwrap();
    }
    let stats = reader
        .wrapped(WrappedPeriod::AllTime, now, 10)
        .await
        .unwrap();
    assert_eq!(stats.total_plays, 370);
    assert_eq!(stats.top_albums[0].plays, 370);
    assert!(stats.day_activity_truncated);
    assert_eq!(stats.activity_by_day.len(), 366);
    assert_eq!(stats.activity_by_day[0].day_start_ms, now - 365 * DAY);
    assert_eq!(stats.activity_by_day[365].day_start_ms, now);
}
