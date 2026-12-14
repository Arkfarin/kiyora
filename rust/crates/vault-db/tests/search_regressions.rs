#![allow(clippy::unwrap_used)]

use rusqlite::Connection;
use uuid::Uuid;
use vault_db::{Binding, Database, TrackSort};
use vault_domain::{Action, ChatId, Event, MessageId, Metadata, Source, UserId};
use vault_protocol::Record;

fn binding() -> Binding {
    Binding {
        vault_id: Uuid::new_v4(),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    }
}

#[test]
fn library_pages_and_queue_share_search_order() {
    let binding = binding();
    let mut db = Database::memory(binding).unwrap();
    let rows = [
        ("Angel", "Other", "Mix"),
        ("Angel wings", "Other", "Mix"),
        ("Zebra", "ANGEL", "Night Mode"),
        ("Psychopathic", "ANGELPLAYA", "Night Mode"),
        ("Aardvark", "Other", "Angel"),
        ("A distant angel", "Other", "Mix"),
        ("Психопатия", "МУЗЫКАНТ", "Тихий Город"),
        ("Starboy", "The Weeknd", "Wonders"),
        ("Starlight", "Other", "Mix"),
        ("Tea & \"Coffee\"", "Other", "Mix"),
    ];
    for (i, (title, performer, album)) in rows.into_iter().enumerate() {
        let n = i as u128 + 1;
        db.apply_record(
            MessageId::new(i as i64 + 100).unwrap(),
            &Record::Event(Box::new(Event {
                vault_id: binding.vault_id,
                op_id: Uuid::new_v4(),
                device_id: "search".into(),
                base_generation: 0,
                entity_id: Uuid::from_u128(n),
                action: Action::TrackRegister {
                    metadata: Metadata {
                        title: title.into(),
                        performer: performer.into(),
                        album: album.into(),
                        ..Default::default()
                    },
                    source: Source {
                        source_id: Uuid::from_u128(n + 100),
                        chat_id: binding.chat_id,
                        message_id: MessageId::new(i as i64 + 1).unwrap(),
                        sha256: None,
                        size_bytes: None,
                    },
                },
            })),
        )
        .unwrap();
    }
    for (query, expected) in [
        ("angel", vec![1, 2, 3, 4, 6, 5]),
        ("Psy", vec![4]),
        ("psych", vec![4]),
        ("pathic", vec![4]),
        ("wknd", vec![8]),
        ("strby", vec![8]),
        ("STAR", vec![8, 9]),
        ("ANGEL Night", vec![4, 3]),
        ("хОПаТ", vec![7]),
        ("музык город", vec![7]),
        ("& \"cof", vec![10]),
        ("\" OR *", vec![]),
    ] {
        let expected = expected
            .into_iter()
            .map(Uuid::from_u128)
            .collect::<Vec<_>>();
        let queue = db
            .filtered_library_ids(Some(query), None, TrackSort::Existing)
            .unwrap();
        assert_eq!(queue, expected, "queue {query}");
        for offset in 0..=expected.len() {
            let page = expected
                .iter()
                .skip(offset)
                .take(2)
                .copied()
                .collect::<Vec<_>>();
            let ids = |tracks: Vec<vault_domain::Track>| {
                tracks.into_iter().map(|t| t.track_id).collect::<Vec<_>>()
            };
            assert_eq!(
                ids(db.library(Some(query), offset as u32, 2).unwrap()),
                page,
                "library {query} offset={offset}"
            );
            assert_eq!(
                ids(db
                    .filtered_library(Some(query), None, TrackSort::Existing, offset as u32, 2)
                    .unwrap()),
                page,
                "filtered {query} offset={offset}"
            );
        }
    }

    let cached = |track: u128| {
        format!(
            "{}:{}",
            Uuid::from_u128(track),
            Uuid::from_u128(track + 100)
        )
    };
    let expected = [Uuid::from_u128(8)];
    assert_eq!(
        db.filtered_library_ids(Some("wknd"), Some(&[cached(8)]), TrackSort::Existing)
            .unwrap(),
        expected,
    );
    assert!(
        db.filtered_library_ids(Some("wknd"), Some(&[cached(9)]), TrackSort::Existing)
            .unwrap()
            .is_empty(),
    );
    assert!(
        db.filtered_library_ids(Some("wknd"), None, TrackSort::Title)
            .unwrap()
            .is_empty(),
    );
}

#[test]
fn trigram_plan_uses_candidate_lookup_and_short_terms_scan_vault() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("plan.sqlite");
    let binding = binding();
    drop(Database::open(&path, binding).unwrap());
    let connection = Connection::open(&path).unwrap();
    Database::register_query_functions(&connection).unwrap();
    let vault = binding.vault_id.to_string();
    let plan = |sql: &str, args: &[&str]| {
        connection
            .prepare(&format!("EXPLAIN QUERY PLAN {sql}"))
            .unwrap()
            .query_map(rusqlite::params_from_iter(args.iter()), |row| {
                row.get::<_, String>(3)
            })
            .unwrap()
            .collect::<Result<Vec<_>, _>>()
            .unwrap()
    };
    let indexed = plan(
        "SELECT t.track_id FROM tracks t JOIN track_grams g ON g.vault_id=t.vault_id AND g.track_id=t.track_id WHERE t.vault_id=?1 AND KIYORA_SEARCH(t.title,t.performer,t.album,?2)=1 AND track_grams MATCH ?3 ORDER BY t.title COLLATE KIYORA_TEXT,t.track_id LIMIT 50",
        &[&vault, "pathic", "\"pathic\""],
    );
    let short = plan(
        "SELECT t.track_id FROM tracks t WHERE t.vault_id=?1 AND KIYORA_SEARCH(t.title,t.performer,t.album,?2)=1 ORDER BY t.title COLLATE KIYORA_TEXT,t.track_id LIMIT 50",
        &[&vault, "ps"],
    );
    let playlist = plan(
        "SELECT COUNT(*) FROM playlist_positions ordered WHERE ordered.vault_id=?1 AND ordered.playlist_id=?2 AND ordered.track_id IN (SELECT t.track_id FROM track_grams g JOIN tracks t ON t.vault_id=g.vault_id AND t.track_id=g.track_id WHERE t.vault_id=?1 AND track_grams MATCH ?4 AND KIYORA_SEARCH(t.title,t.performer,t.album,?3)=1)",
        &[&vault, "playlist", "pathic", "\"pathic\""],
    );
    eprintln!("indexed={indexed:?}\nshort={short:?}\nplaylist={playlist:?}");
    for indexed_plan in [&indexed, &playlist] {
        assert!(
            indexed_plan
                .iter()
                .any(|p| p.contains("VIRTUAL TABLE INDEX") && p.contains('M'))
        );
        assert!(
            indexed_plan
                .iter()
                .any(|p| p.contains("vault_id=? AND track_id=?"))
        );
        assert!(
            !indexed_plan
                .iter()
                .any(|p| p.contains("SEARCH tracks") && p.ends_with("(vault_id=?)"))
        );
    }
    assert!(short.iter().any(|p| p.contains("(vault_id=?)")));
    assert!(!short.iter().any(|p| p.contains("VIRTUAL TABLE")));
}
