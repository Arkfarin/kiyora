#![allow(clippy::unwrap_used)]
use rusqlite::{Connection, params};
use std::{
    collections::BTreeMap,
    sync::atomic::{AtomicBool, Ordering},
    time::Instant,
};
use uuid::Uuid;
use vault_db::{Binding, Database, TrackSort};
use vault_domain::{ChatId, MessageId, Metadata, Source, Track, UserId};

fn binding() -> Binding {
    Binding {
        vault_id: Uuid::new_v4(),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    }
}

fn track(id: u128, title: &str, performer: &str, album: &str) -> Track {
    let source_id = Uuid::from_u128(id + 200_000);
    Track {
        track_id: Uuid::from_u128(id),
        metadata: Metadata {
            title: title.into(),
            performer: performer.into(),
            album: album.into(),
            ..Default::default()
        },
        sources: BTreeMap::from([(
            source_id,
            Source {
                source_id,
                chat_id: ChatId::new(-100).unwrap(),
                message_id: MessageId::new(id as i64).unwrap(),
                sha256: None,
                size_bytes: None,
            },
        )]),
        preferred_source_id: None,
        updated_order: MessageId::new(id as i64).unwrap(),
    }
}

fn insert(tx: &Connection, vault: &str, track: &Track) {
    tx.execute("INSERT INTO tracks(vault_id,track_id,title,performer,album,json) VALUES (?1,?2,?3,?4,?5,?6)",
        params![vault, track.track_id.to_string(), track.metadata.title, track.metadata.performer, track.metadata.album, serde_json::to_string(track).unwrap()]).unwrap();
}

#[test]
fn search_across_old_cutoff_and_100k_with_indexed_short_terms() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("synthetic.sqlite");
    let binding = binding();
    drop(Database::open(&path, binding).unwrap());
    let mut connection = Connection::open(&path).unwrap();
    Database::register_query_functions(&connection).unwrap();
    let vault = binding.vault_id.to_string();
    let wanted = [
        track(900001, "Starboy", "The Weeknd", "Wonders"),
        track(900002, "Психопатия", "Музыкант", "Тихий город"),
        track(900003, "Psychopathic", "Other", "Mix"),
        track(900004, "Ёж", "Жанна", "Лес"),
        track(900005, "Tea & Coffee", "Someone", "Mix"),
    ];
    let tx = connection.transaction().unwrap();
    for t in &wanted {
        insert(&tx, &vault, t);
    }
    tx.commit().unwrap();
    let mut previous = wanted.len();
    for count in [1000, 4999, 5000, 5001, 10000, 100000] {
        let start = Instant::now();
        let tx = connection.transaction().unwrap();
        for i in previous..count {
            // Deterministic synthetic catalog; matching tracks are present
            // throughout each scale, independent of insertion position.
            insert(
                &tx,
                &vault,
                &track(
                    i as u128 + 1,
                    &format!("Collection {i:06}"),
                    "Instrumental ensemble",
                    "Archive",
                ),
            );
        }
        tx.commit().unwrap();
        previous = count;
        let db = Database::open_reader(&path, binding).unwrap();
        let mut times = Vec::new();
        for (query, id) in [
            ("wknd", 900001),
            ("strby", 900001),
            ("star", 900001),
            ("пс", 900002),
            ("хОПаТ", 900002),
            ("музык город", 900002),
            ("gcb[jgfnbz", 900002),
            ("psikhopatiya", 900002),
            ("ЁЖ", 900004),
            ("&", 900005),
        ] {
            let instant = Instant::now();
            let ids = db
                .filtered_library_ids(Some(query), None, TrackSort::Existing)
                .unwrap();
            times.push(instant.elapsed());
            assert_eq!(
                ids.first(),
                Some(&Uuid::from_u128(id)),
                "count={count}, query={query}, ids={ids:?}"
            );
            let page = db.library(Some(query), 0, 2).unwrap();
            assert_eq!(
                page.iter().map(|t| t.track_id).collect::<Vec<_>>(),
                ids.iter().take(2).copied().collect::<Vec<_>>(),
                "count={count}, query={query}"
            );
            assert_eq!(
                db.library(Some(query), ids.len() as u32, 2).unwrap(),
                Vec::<Track>::new()
            );
        }
        times.sort_unstable();
        eprintln!(
            "tracks={count} fixture+checks={:?}, queue search median={:?}, max={:?}",
            start.elapsed(),
            times[times.len() / 2],
            times.last().unwrap()
        );
        let cached = format!(
            "{}:{}",
            wanted[0].track_id,
            wanted[0].sources.keys().next().unwrap()
        );
        assert_eq!(
            db.filtered_library_ids(Some("wknd"), Some(&[cached]), TrackSort::Existing)
                .unwrap(),
            [wanted[0].track_id]
        );
        assert!(
            db.filtered_library_ids(Some("wknd"), Some(&[]), TrackSort::Existing)
                .unwrap()
                .is_empty()
        );
        assert!(
            db.filtered_library_ids(Some("wknd"), None, TrackSort::Title)
                .unwrap()
                .is_empty()
        );
    }
    let plan = connection.prepare("EXPLAIN QUERY PLAN SELECT t.track_id FROM track_short_fts g CROSS JOIN tracks t ON g.vault_id=t.vault_id AND g.track_id=t.track_id WHERE t.vault_id=?1 AND track_short_fts MATCH ?2").unwrap()
        .query_map(params![vault, "g00043f000441"], |r| r.get::<_,String>(3)).unwrap().collect::<Result<Vec<_>,_>>().unwrap();
    assert!(plan[0].contains("VIRTUAL TABLE INDEX"), "{plan:?}");
    assert!(
        plan.iter().any(|p| p.contains("vault_id=? AND track_id=?")),
        "{plan:?}"
    );
}

#[test]
fn cancelled_search_is_an_error_and_connection_remains_usable() {
    let db = Database::memory(binding()).unwrap();
    let cancelled = AtomicBool::new(true);
    assert!(
        db.filtered_library_ids_cancellable(Some("test"), None, TrackSort::Existing, &cancelled)
            .is_err()
    );
    assert!(
        db.filtered_library_cancellable(Some("test"), None, TrackSort::Existing, 0, 50, &cancelled)
            .is_err()
    );
    cancelled.store(false, Ordering::Relaxed);
    assert!(
        db.filtered_library_ids_cancellable(Some("test"), None, TrackSort::Existing, &cancelled)
            .unwrap()
            .is_empty()
    );
}
