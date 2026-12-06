#![allow(clippy::unwrap_used)]
use uuid::Uuid;
use vault_db::{Binding, Database, TrackSort};
use vault_domain::*;
use vault_protocol::Record;

#[test]
fn upgrade_from_v1_rebuilds_order_and_keeps_duplicate_entries() {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("vault.sqlite");
    let binding = Binding {
        vault_id: Uuid::new_v4(),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    };
    let playlist = Uuid::new_v4();
    let track = Uuid::new_v4();
    let a = Uuid::new_v4();
    let b = Uuid::new_v4();
    let mut database = Database::open(&path, binding).unwrap();
    for (index, (entity_id, action)) in [
        (
            track,
            Action::TrackRegister {
                metadata: Metadata {
                    title: "Тест".into(),
                    performer: "Singer".into(),
                    ..Default::default()
                },
                source: Source {
                    source_id: Uuid::new_v4(),
                    chat_id: binding.chat_id,
                    message_id: MessageId::new(1).unwrap(),
                    sha256: None,
                    size_bytes: None,
                },
            },
        ),
        (
            playlist,
            Action::PlaylistCreate {
                title: "Saved".into(),
            },
        ),
        (
            playlist,
            Action::PlaylistTrackAdd {
                track_id: track,
                entry_id: a,
                after_entry_id: None,
            },
        ),
        (
            playlist,
            Action::PlaylistTrackAdd {
                track_id: track,
                entry_id: b,
                after_entry_id: Some(a),
            },
        ),
    ]
    .into_iter()
    .enumerate()
    {
        database
            .apply_record(
                MessageId::new(index as i64 + 10).unwrap(),
                &Record::Event(Box::new(Event {
                    vault_id: binding.vault_id,
                    op_id: Uuid::new_v4(),
                    device_id: "device".into(),
                    base_generation: 0,
                    entity_id,
                    action,
                })),
            )
            .unwrap();
    }
    let expected = database.playlist_detail(playlist, 0, 10).unwrap().unwrap();
    drop(database);

    // This is the shipped v1 storage with its original rows intact.
    let connection = rusqlite::Connection::open(&path).unwrap();
    connection
        .execute_batch(
            "DROP VIEW effective_favorites;
             DROP VIEW latest_favorite_intents;
             DROP VIEW pending_favorite_intents;
             DROP TABLE local_favorite_intents;
             DROP TRIGGER track_grams_insert;
             DROP TRIGGER track_grams_update;
             DROP TRIGGER track_grams_delete;
             DROP TRIGGER playlist_grams_insert;
             DROP TRIGGER playlist_grams_update;
             DROP TRIGGER playlist_grams_delete;
             DROP TABLE track_grams;
             DROP TABLE playlist_grams;
             DROP TABLE track_gram_keys;
             DROP TABLE playlist_gram_keys;
             DROP TABLE playlist_positions;
             DROP TABLE playlist_position_ready;
             PRAGMA user_version=1;",
        )
        .unwrap();
    drop(connection);
    let upgraded = Database::open(&path, binding).unwrap();
    upgraded.validate().unwrap();
    let actual = upgraded.playlist_detail(playlist, 0, 10).unwrap().unwrap();
    assert_eq!(
        actual
            .items
            .iter()
            .map(|v| v.entry.entry_id)
            .collect::<Vec<_>>(),
        expected
            .items
            .iter()
            .map(|v| v.entry.entry_id)
            .collect::<Vec<_>>()
    );
    assert_eq!(
        upgraded.playlist_track_ids(playlist).unwrap().unwrap(),
        [track, track]
    );
    assert_eq!(actual.items[1].position, 1);
    assert_eq!(actual.items[1].next_entry_id, None);
    let readonly = Database::open_reader(&path, binding).unwrap();
    assert_eq!(readonly.cursor().unwrap(), 13);
    assert_eq!(readonly.snapshot_with_cursor().unwrap().1, 13);
    drop(readonly);
    drop(upgraded);

    // Simulate a power loss after migrating the schema but before committing
    // the materialized order. The next open must recover even at version 2.
    let connection = rusqlite::Connection::open(&path).unwrap();
    connection
        .execute("DELETE FROM playlist_positions", [])
        .unwrap();
    connection
        .execute("DELETE FROM playlist_position_ready", [])
        .unwrap();
    drop(connection);
    assert!(Database::open_reader(&path, binding).is_err());
    let recovered = Database::open(&path, binding).unwrap();
    assert_eq!(
        recovered.playlist_track_ids(playlist).unwrap().unwrap(),
        [track, track]
    );
    recovered.validate().unwrap();
}

#[test]
fn sequential_replay_appends_and_nonterminal_insert_keep_exact_reducer_order() {
    let binding = Binding {
        vault_id: Uuid::new_v4(),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    };
    let mut db = Database::memory(binding).unwrap();
    let track = Uuid::new_v4();
    let playlist = Uuid::new_v4();
    let mut message = 10;
    let mut apply = |entity_id: Uuid, action: Action| {
        let current = message;
        message += 1;
        db.apply_record(
            MessageId::new(current).unwrap(),
            &Record::Event(Box::new(Event {
                vault_id: binding.vault_id,
                op_id: Uuid::new_v4(),
                device_id: "device".into(),
                base_generation: 0,
                entity_id,
                action,
            })),
        )
        .unwrap();
    };
    apply(
        track,
        Action::TrackRegister {
            metadata: Metadata {
                title: "One song, many entries".into(),
                ..Default::default()
            },
            source: Source {
                source_id: Uuid::new_v4(),
                chat_id: binding.chat_id,
                message_id: MessageId::new(1).unwrap(),
                sha256: None,
                size_bytes: None,
            },
        },
    );
    apply(
        playlist,
        Action::PlaylistCreate {
            title: "Long".into(),
        },
    );
    let mut tail = None;
    for i in 0..250 {
        let entry_id = Uuid::from_u128(10_000 + i);
        apply(
            playlist,
            Action::PlaylistTrackAdd {
                track_id: track,
                entry_id,
                after_entry_id: tail,
            },
        );
        tail = Some(entry_id);
    }
    // A new root-level sibling is *not* the child of the terminal item; this
    // exercises the fallback rebuild as well as the incremental append path.
    apply(
        playlist,
        Action::PlaylistTrackAdd {
            track_id: track,
            entry_id: Uuid::from_u128(200_000),
            after_entry_id: None,
        },
    );
    let expected = db.state().unwrap().playlist_order(playlist).unwrap();
    let detail = db.playlist_detail(playlist, 0, 500).unwrap().unwrap();
    assert_eq!(detail.total, 251);
    assert_eq!(
        detail
            .items
            .iter()
            .map(|row| row.entry.entry_id)
            .collect::<Vec<_>>(),
        expected
    );
    assert_eq!(
        db.playlist_track_ids(playlist).unwrap().unwrap(),
        vec![track; 251]
    );
}

#[test]
fn downloaded_filter_and_sort_apply_before_pagination() {
    let binding = Binding {
        vault_id: Uuid::new_v4(),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    };
    let mut db = Database::memory(binding).unwrap();
    let ids = (1..=5).map(Uuid::from_u128).collect::<Vec<_>>();
    let sources = (11..=16).map(Uuid::from_u128).collect::<Vec<_>>();
    let mut order = 100;
    for (i, (title, performer, album)) in [
        ("Zulu", "Beta", "First"),
        ("alpha", "Zulu", "Second"),
        ("Alpha", "Alpha", "Third"),
        ("Middle", "Alpha", "First"),
        ("Uncached", "A", "First"),
    ]
    .into_iter()
    .enumerate()
    {
        let mut register = |source_id, alternate| {
            order += 1;
            let source = Source {
                source_id,
                chat_id: binding.chat_id,
                message_id: MessageId::new(order).unwrap(),
                sha256: None,
                size_bytes: None,
            };
            let event = Event {
                vault_id: binding.vault_id,
                op_id: Uuid::new_v4(),
                device_id: "device".into(),
                base_generation: 0,
                entity_id: ids[i],
                action: if alternate {
                    Action::SourceRelink { source }
                } else {
                    Action::TrackRegister {
                        metadata: Metadata {
                            title: title.into(),
                            performer: performer.into(),
                            album: album.into(),
                            ..Default::default()
                        },
                        source,
                    }
                },
            };
            assert_eq!(
                db.apply_record(
                    MessageId::new(order).unwrap(),
                    &Record::Event(Box::new(event))
                )
                .unwrap(),
                Some(Outcome::Applied)
            );
        };
        register(sources[i], false);
        if i == 2 {
            register(sources[5], true);
        }
    }
    let keys = vec![
        format!("{}:{}", ids[1], sources[1]),
        format!("{}:{}", ids[2], sources[2]),
        format!("{}:{}", ids[2], sources[5]), // alternate source, no duplicate
        format!("{}:{}", ids[3], sources[3]),
        format!("{}:{}", ids[0], Uuid::new_v4()), // retired/nonregistered source
        format!("{}:{}", Uuid::new_v4(), sources[0]), // deleted track
        "artwork:other".into(),
    ];
    let list = |query, keys, sort, offset, limit| {
        db.filtered_library(query, keys, sort, offset, limit)
            .unwrap()
            .into_iter()
            .map(|track| track.track_id)
            .collect::<Vec<_>>()
    };
    assert_eq!(list(None, None, TrackSort::Existing, 0, 5), ids);
    assert_eq!(
        list(Some("alp"), Some(&keys), TrackSort::Title, 0, 5),
        [ids[1], ids[2], ids[3]]
    );
    assert_eq!(
        db.library(Some("zu"), 0, 5)
            .unwrap()
            .into_iter()
            .map(|track| track.track_id)
            .collect::<Vec<_>>(),
        [ids[0], ids[1]]
    );
    assert_eq!(list(None, Some(&keys), TrackSort::Existing, 0, 1), [ids[1]]);
    assert_eq!(list(None, Some(&keys), TrackSort::Existing, 1, 1), [ids[2]]);
    assert_eq!(list(None, Some(&keys), TrackSort::Existing, 2, 1), [ids[3]]);
    assert!(list(None, Some(&keys), TrackSort::Existing, 3, 1).is_empty());
    assert!(list(None, Some(&[]), TrackSort::Existing, 0, 5).is_empty());
    assert_eq!(
        list(Some("Alpha"), Some(&keys), TrackSort::Title, 0, 5),
        [ids[1], ids[2], ids[3]]
    );
    assert_eq!(
        list(Some("Alpha"), Some(&keys), TrackSort::Artist, 1, 1),
        [ids[3]]
    );
    assert_eq!(list(None, None, TrackSort::Title, 0, 2), [ids[1], ids[2]]);
    assert_eq!(
        list(None, None, TrackSort::Title, 2, 3),
        [ids[3], ids[4], ids[0]]
    );
    assert_eq!(
        list(None, Some(&keys), TrackSort::Album, 0, 3),
        [ids[3], ids[1], ids[2]]
    );
    assert!(list(Some("\" OR *"), Some(&keys), TrackSort::Album, 0, 5).is_empty());
    let present = db
        .existing_track_ids(&[ids[0], ids[2], ids[2], Uuid::new_v4()])
        .unwrap();
    assert_eq!(
        present.into_iter().collect::<Vec<_>>(),
        vec![ids[0], ids[2]]
    );
    assert!(db.existing_track_ids(&[]).unwrap().is_empty());
    let missing = Uuid::new_v4();
    let batch = db
        .tracks_by_ids(&[ids[2], missing, ids[0], ids[2]])
        .unwrap();
    assert_eq!(batch.len(), 4);
    assert_eq!(batch[0].as_ref().unwrap().track_id, ids[2]);
    assert_eq!(batch[0].as_ref().unwrap().sources.len(), 2);
    assert!(batch[1].is_none());
    assert_eq!(batch[2].as_ref().unwrap().track_id, ids[0]);
    assert_eq!(batch[3].as_ref().unwrap().track_id, ids[2]);
    assert!(db.tracks_by_ids(&[]).unwrap().is_empty());
}

#[test]
fn local_queries_preserve_forest_order_and_page_catalogues() {
    let binding = Binding {
        vault_id: Uuid::new_v4(),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    };
    let mut db = Database::memory(binding).unwrap();
    let track = Uuid::new_v4();
    let playlist = Uuid::new_v4();
    let a = Uuid::new_v4();
    let b = Uuid::new_v4();
    let c = Uuid::new_v4();
    let actions = [
        (
            track,
            Action::TrackRegister {
                metadata: Metadata {
                    title: "Song".into(),
                    performer: "Singer".into(),
                    album: "Album".into(),
                    album_artist: "Various".into(),
                    ..Default::default()
                },
                source: Source {
                    source_id: Uuid::new_v4(),
                    chat_id: binding.chat_id,
                    message_id: MessageId::new(1).unwrap(),
                    sha256: None,
                    size_bytes: None,
                },
            },
        ),
        (
            playlist,
            Action::PlaylistCreate {
                title: "Playlist".into(),
            },
        ),
        (
            playlist,
            Action::PlaylistTrackAdd {
                track_id: track,
                entry_id: a,
                after_entry_id: None,
            },
        ),
        (
            playlist,
            Action::PlaylistTrackAdd {
                track_id: track,
                entry_id: b,
                after_entry_id: None,
            },
        ),
        (
            playlist,
            Action::PlaylistTrackAdd {
                track_id: track,
                entry_id: c,
                after_entry_id: Some(a),
            },
        ),
        (
            track,
            Action::FavoriteSet {
                set_name: "liked".into(),
                value: true,
            },
        ),
        (
            binding.vault_id,
            Action::VaultSettingsUpdate {
                settings: SharedSettings {
                    gc_device_id: Some("device".into()),
                    display_name: "Vault".into(),
                },
            },
        ),
    ];
    for (i, (entity_id, action)) in actions.into_iter().enumerate() {
        let event = Event {
            vault_id: binding.vault_id,
            op_id: Uuid::new_v4(),
            device_id: "device".into(),
            base_generation: 0,
            entity_id,
            action,
        };
        assert_eq!(
            db.apply_record(
                MessageId::new(i as i64 + 10).unwrap(),
                &Record::Event(Box::new(event))
            )
            .unwrap(),
            Some(Outcome::Applied)
        );
    }
    let detail = db.playlist_detail(playlist, 0, 500).unwrap().unwrap();
    assert_eq!(
        detail
            .items
            .iter()
            .map(|i| i.entry.entry_id)
            .collect::<Vec<_>>(),
        [a, c, b]
    );
    assert_eq!(detail.total, 3);
    assert_eq!(
        db.playlist_track_ids(playlist).unwrap().unwrap(),
        [track, track, track]
    );
    assert_eq!(detail.items[0].track.metadata.title, "Song");
    assert_eq!(detail.items[2].position, 2);
    assert_eq!(detail.items[2].move_up_after, Some(a));
    assert_eq!(detail.items[2].next_entry_id, None);
    assert_eq!(db.playlists(Some("Play"), 0, 5).unwrap().len(), 1);
    let filtered = db.playlist_search(playlist, "Sing", 1, 1).unwrap().unwrap();
    assert_eq!(filtered.total, 3); // Duplicate occurrences are not collapsed.
    assert_eq!(filtered.items[0].entry.entry_id, c);
    assert_eq!(filtered.items[0].position, 1);
    assert_eq!(filtered.items[0].next_entry_id, Some(b));
    assert_eq!(
        db.playlist_search(playlist, "\" OR *", 0, 10)
            .unwrap()
            .unwrap()
            .total,
        0
    );
    assert_eq!(
        db.playlist_detail(playlist, 1, 1).unwrap().unwrap().items[0]
            .entry
            .entry_id,
        c
    );
    assert!(db.playlist_detail(Uuid::new_v4(), 0, 1).unwrap().is_none());
    assert!(db.playlist_track_ids(Uuid::new_v4()).unwrap().is_none());
    assert_eq!(db.favorite_sets(0, 5).unwrap(), ["liked"]);
    assert_eq!(
        db.favorite_membership("liked", &[track, Uuid::new_v4(), track])
            .unwrap(),
        [true, false, true]
    );
    assert!(db.favorite_membership("liked", &[]).unwrap().is_empty());
    assert!(db.favorite_membership("liked", &vec![track; 501]).is_err());
    assert_eq!(
        db.favorites("liked", 0, 5).unwrap().tracks[0].track_id,
        track
    );
    assert_eq!(db.favorites("liked", 1, 5).unwrap().total, 1);
    assert!(db.favorites("liked", 1, 5).unwrap().tracks.is_empty());
    let albums = db.albums("alb", 0, 5).unwrap();
    assert_eq!(albums[0].artist, "Various");
    assert_eq!(albums[0].track_count, 1);
    assert!(db.albums("absent", 0, 5).unwrap().is_empty());
    assert_eq!(db.artists("sing", 0, 5).unwrap()[0].name, "Singer");
    assert_eq!(
        db.shared_settings().unwrap().gc_device_id.as_deref(),
        Some("device")
    );
    // The matching entry is outside the first page. Searching before paging
    // must still find it and retain its position for queue_playlist.
    let other = Uuid::new_v4();
    for (i, entity_id, action) in [
        (
            30,
            other,
            Action::TrackRegister {
                metadata: Metadata {
                    title: "Далёкая композиция".into(),
                    ..Default::default()
                },
                source: Source {
                    source_id: Uuid::new_v4(),
                    chat_id: binding.chat_id,
                    message_id: MessageId::new(29).unwrap(),
                    sha256: None,
                    size_bytes: None,
                },
            },
        ),
        (
            31,
            playlist,
            Action::PlaylistTrackAdd {
                track_id: other,
                entry_id: Uuid::new_v4(),
                after_entry_id: Some(b),
            },
        ),
    ] {
        db.apply_record(
            MessageId::new(i).unwrap(),
            &Record::Event(Box::new(Event {
                vault_id: binding.vault_id,
                op_id: Uuid::new_v4(),
                device_id: "device".into(),
                base_generation: 0,
                entity_id,
                action,
            })),
        )
        .unwrap();
    }
    let searched = db
        .playlist_search(playlist, "Далёкая", 0, 1)
        .unwrap()
        .unwrap();
    assert_eq!(searched.total, 1);
    assert_eq!(searched.items[0].track.track_id, other);
    assert_eq!(searched.items[0].position, 3);
    assert_eq!(
        db.playlist_track_ids(playlist).unwrap().unwrap(),
        [track, track, track, other]
    );
}

#[test]
fn catalog_search_matches_cyrillic_case_independently() {
    let binding = Binding {
        vault_id: Uuid::new_v4(),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    };
    let mut db = Database::memory(binding).unwrap();
    let track_id = Uuid::new_v4();
    let record = Record::Event(Box::new(Event {
        vault_id: binding.vault_id,
        op_id: Uuid::new_v4(),
        device_id: "test".into(),
        base_generation: 0,
        entity_id: track_id,
        action: Action::TrackRegister {
            metadata: Metadata {
                title: "Песня".into(),
                performer: "МУЗЫКАНТ".into(),
                album: "Тихий Город".into(),
                album_artist: "МУЗЫКАНТ".into(),
                ..Default::default()
            },
            source: Source {
                source_id: Uuid::new_v4(),
                chat_id: binding.chat_id,
                message_id: MessageId::new(100).unwrap(),
                sha256: None,
                size_bytes: None,
            },
        },
    }));
    db.apply_record(MessageId::new(101).unwrap(), &record)
        .unwrap();

    assert_eq!(db.albums("тихий", 0, 5).unwrap()[0].title, "Тихий Город");
    assert_eq!(db.artists("музы", 0, 5).unwrap()[0].name, "МУЗЫКАНТ");
    assert_eq!(
        db.catalog_tracks(Some("Тихий Город"), "МУЗЫКАНТ", 0, 5)
            .unwrap()[0]
            .track_id,
        track_id
    );
}

#[test]
fn substring_search_matches_middle_unicode_words_and_playlist_names() {
    let binding = Binding {
        vault_id: Uuid::new_v4(),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    };
    let mut db = Database::memory(binding).unwrap();
    let playlist_id = Uuid::new_v4();
    let titles = [
        ("Psychopathic", "ANGELPLAYA", "Night Mode"),
        ("Психопатия", "МУЗЫКАНТ", "Тихий Город"),
        ("Tea & Coffee", "Other", "Mix"),
    ];
    for (index, (title, performer, album)) in titles.iter().enumerate() {
        let track_id = Uuid::from_u128(index as u128 + 1);
        let record = Record::Event(Box::new(Event {
            vault_id: binding.vault_id,
            op_id: Uuid::new_v4(),
            device_id: "search-test".into(),
            base_generation: 0,
            entity_id: track_id,
            action: Action::TrackRegister {
                metadata: Metadata {
                    title: (*title).into(),
                    performer: (*performer).into(),
                    album: (*album).into(),
                    ..Default::default()
                },
                source: Source {
                    source_id: Uuid::new_v4(),
                    chat_id: binding.chat_id,
                    message_id: MessageId::new(index as i64 + 1).unwrap(),
                    sha256: None,
                    size_bytes: None,
                },
            },
        }));
        db.apply_record(MessageId::new(index as i64 + 10).unwrap(), &record)
            .unwrap();
    }
    db.apply_record(
        MessageId::new(20).unwrap(),
        &Record::Event(Box::new(Event {
            vault_id: binding.vault_id,
            op_id: Uuid::new_v4(),
            device_id: "search-test".into(),
            base_generation: 0,
            entity_id: playlist_id,
            action: Action::PlaylistCreate {
                title: "Подборка & Mix".into(),
            },
        })),
    )
    .unwrap();
    let by_title = |query| {
        db.library(Some(query), 0, 20)
            .unwrap()
            .into_iter()
            .map(|track| track.track_id)
            .collect::<Vec<_>>()
    };
    assert_eq!(by_title("Psy"), [Uuid::from_u128(1)]);
    assert_eq!(by_title("pathic"), [Uuid::from_u128(1)]);
    assert_eq!(by_title("angel"), [Uuid::from_u128(1)]);
    assert_eq!(by_title("ANGEL Night"), [Uuid::from_u128(1)]);
    assert_eq!(by_title("хОПаТ"), [Uuid::from_u128(2)]);
    assert_eq!(by_title("& cof"), [Uuid::from_u128(3)]);
    assert_eq!(by_title("a"), [Uuid::from_u128(1), Uuid::from_u128(3)]);
    assert_eq!(
        db.filtered_library_ids(Some("pathic"), None, TrackSort::Existing)
            .unwrap(),
        [Uuid::from_u128(1)]
    );
    assert_eq!(
        db.filtered_library(Some("pathic"), None, TrackSort::Existing, 0, 5)
            .unwrap()[0]
            .track_id,
        Uuid::from_u128(1)
    );
    assert_eq!(db.albums("горОД", 0, 5).unwrap()[0].title, "Тихий Город");
    assert_eq!(db.artists("ЗЫКА", 0, 5).unwrap()[0].name, "МУЗЫКАНТ");
    assert_eq!(
        db.playlists(Some("борка &"), 0, 5).unwrap()[0].playlist_id,
        playlist_id
    );
}
