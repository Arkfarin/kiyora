#![allow(clippy::unwrap_used)]
use rusqlite::{Connection, params};
use std::time::{Duration, Instant};
use uuid::Uuid;
use vault_db::{Binding, Database, TrackSort};
use vault_domain::{Action, ChatId, Event, MessageId, Metadata, Source, UserId};
use vault_protocol::Record;

fn binding() -> Binding {
    Binding {
        vault_id: Uuid::from_u128(1_000_001),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    }
}
fn record(i: usize, title: &str, artist: &str, album: &str) -> (MessageId, Record) {
    (
        MessageId::new(i as i64 + 1).unwrap(),
        Record::Event(Box::new(Event {
            vault_id: binding().vault_id,
            op_id: Uuid::from_u128(200_000 + i as u128),
            device_id: "perf".into(),
            base_generation: 0,
            entity_id: Uuid::from_u128(i as u128 + 1),
            action: Action::TrackRegister {
                metadata: Metadata {
                    title: title.into(),
                    performer: artist.into(),
                    album: album.into(),
                    duration_ms: 1000,
                    ..Default::default()
                },
                source: Source {
                    source_id: Uuid::from_u128(400_000 + i as u128),
                    chat_id: binding().chat_id,
                    message_id: MessageId::new(1_000_000 + i as i64).unwrap(),
                    sha256: None,
                    size_bytes: None,
                },
            },
        })),
    )
}
const ORDERS: [&str; 4] = [
    "t.track_id",
    "t.title COLLATE KIYORA_TEXT,t.track_id",
    "t.performer COLLATE KIYORA_TEXT,t.title COLLATE KIYORA_TEXT,t.track_id",
    "t.album COLLATE KIYORA_TEXT,t.title COLLATE KIYORA_TEXT,t.track_id",
];
const SORTS: [TrackSort; 4] = [
    TrackSort::Existing,
    TrackSort::Title,
    TrackSort::Artist,
    TrackSort::Album,
];
const DROP: &str = "DROP INDEX tracks_order_title; DROP INDEX tracks_order_artist; DROP INDEX tracks_order_album; PRAGMA user_version=5;";
fn connection(path: &std::path::Path) -> Connection {
    let c = Connection::open(path).unwrap();
    Database::register_query_functions(&c).unwrap();
    c
}
fn plan(c: &Connection, sql: &str) -> Vec<String> {
    c.prepare(&format!("EXPLAIN QUERY PLAN {sql}"))
        .unwrap()
        .query_map([binding().vault_id.to_string()], |r| r.get(3))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap()
}
fn old_ids(
    c: &Connection,
    order: &str,
    query: Option<&str>,
    cached: Option<&[String]>,
) -> Vec<Uuid> {
    // Reproduce the released v5 query, not a synthetic ORDER BY microbenchmark.
    let query = query.map(str::trim).filter(|q| !q.is_empty());
    let indexed = query.and_then(|q| {
        let terms = q
            .split_whitespace()
            .filter(|word| word.chars().count() >= 3)
            .map(|word| format!("\"{}\"", word.to_lowercase().replace('"', "\"\"")))
            .collect::<Vec<_>>();
        (!terms.is_empty()).then(|| terms.join(" AND "))
    });
    let order = if order == ORDERS[0] && query.is_some() {
        "CASE WHEN KIYORA_FOLD(t.title)=KIYORA_FOLD(?2) THEN 0 WHEN instr(KIYORA_FOLD(t.title),KIYORA_FOLD(?2))=1 THEN 1 WHEN KIYORA_FOLD(t.performer)=KIYORA_FOLD(?2) THEN 2 WHEN instr(KIYORA_FOLD(t.performer),KIYORA_FOLD(?2))=1 THEN 3 ELSE 4 END,t.title COLLATE KIYORA_TEXT,t.track_id"
    } else {
        order
    };
    let source = if indexed.is_some() {
        "tracks t JOIN track_grams g ON g.vault_id=t.vault_id AND g.track_id=t.track_id"
    } else {
        "tracks t"
    };
    let grams = if indexed.is_some() {
        "AND track_grams MATCH ?4"
    } else {
        "AND ?4 IS NULL"
    };
    let search = if query.is_some() {
        "AND KIYORA_SEARCH(t.title,t.performer,t.album,?2)=1"
    } else {
        "AND ?2 IS NULL"
    };
    let filter = if cached.is_some() {
        "AND t.track_id IN (SELECT DISTINCT ctrack.track_id FROM json_each(?3) c JOIN tracks ctrack ON ctrack.vault_id=?1 AND ctrack.track_id=substr(c.value,1,36) JOIN json_each(ctrack.json,'$.sources') s ON c.value=ctrack.track_id || ':' || s.key)"
    } else {
        "AND ?3 IS NULL"
    };
    let sql = format!(
        "SELECT t.track_id FROM {source} WHERE t.vault_id=?1 {search} {filter} {grams} ORDER BY {order} LIMIT 100001"
    );
    c.prepare(&sql)
        .unwrap()
        .query_map(
            params![
                binding().vault_id.to_string(),
                query,
                cached.map(|v| serde_json::to_string(v).unwrap()),
                indexed
            ],
            |r| r.get::<_, String>(0),
        )
        .unwrap()
        .map(|v| Uuid::parse_str(&v.unwrap()).unwrap())
        .collect()
}
#[test]
fn v5_upgrade_preserves_unicode_order_search_cache_and_projection() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("vault.sqlite");
    let mut db = Database::open(&path, binding()).unwrap();
    let rows = [
        ("Яблоко", "Бета", "Альбом"),
        ("яблоко", "БЕТА", "альбом"),
        ("Ёж", "Альфа", "Ёж"),
        ("еж", "альфа", "ЕЖ"),
        ("İ", "Straße", "Other"),
        ("i\u{307}", "STRASSE", "other"),
        ("Ангел", "Я", "Mix"),
        ("ангел", "я", "mix"),
        ("\u{10000}", "\u{10000}", "Unicode"),
        ("\u{e000}", "\u{e000}", "Unicode"),
    ];
    db.apply_records(
        &rows
            .iter()
            .enumerate()
            .map(|(i, (t, a, b))| record(i, t, a, b))
            .collect::<Vec<_>>(),
    )
    .unwrap();
    let state = db.state().unwrap();
    let cursor = db.cursor().unwrap();
    drop(db);
    let c = connection(&path);
    c.execute_batch(DROP).unwrap();
    let valid = format!("{}:{}", Uuid::from_u128(1), Uuid::from_u128(400_000));
    let valid2 = format!("{}:{}", Uuid::from_u128(2), Uuid::from_u128(400_001));
    let stale = format!("{}:{}", Uuid::from_u128(3), Uuid::from_u128(999));
    let cache = vec![valid.clone(), valid, valid2, stale, "garbage".into()];
    let mut expected = vec![];
    for (i, order) in ORDERS.iter().enumerate() {
        for q in [
            None,
            Some("яблоко"),
            Some("я"),
            Some("ЯБЛО БЕТ"),
            Some("other"),
            Some("Unicode"),
            Some("альбом"),
            Some("  "),
            Some("\" OR *"),
        ] {
            for keys in [None, Some(cache.as_slice()), Some(&[][..])] {
                expected.push((i, q, keys, old_ids(&c, order, q, keys)));
            }
        }
    }
    let pre = plan(
        &c,
        "SELECT t.track_id FROM tracks t WHERE t.vault_id=?1 ORDER BY t.title COLLATE KIYORA_TEXT,t.track_id LIMIT 100001",
    );
    assert!(pre.iter().any(|s| s.contains("TEMP B-TREE")), "{pre:?}");
    drop(c);
    let db = Database::open(&path, binding()).unwrap();
    db.validate().unwrap();
    assert_eq!(db.state().unwrap(), state);
    assert_eq!(db.cursor().unwrap(), cursor);
    let c = connection(&path);
    assert_eq!(
        c.query_row("PRAGMA user_version", [], |r| r.get::<_, u32>(0))
            .unwrap(),
        vault_db::SCHEMA_VERSION
    );
    for (i, order) in ORDERS.iter().enumerate().skip(1) {
        let post = plan(
            &c,
            &format!(
                "SELECT t.track_id FROM tracks t WHERE t.vault_id=?1 ORDER BY {order} LIMIT 100001"
            ),
        );
        let name = [
            "",
            "tracks_order_title",
            "tracks_order_artist",
            "tracks_order_album",
        ][i];
        eprintln!("{name}: {post:?}");
        assert!(post.iter().any(|s| s.contains(name)), "{post:?}");
        assert!(!post.iter().any(|s| s.contains("TEMP B-TREE")), "{post:?}");
    }
    for (i, q, keys, want) in expected {
        assert_eq!(
            db.filtered_library_ids(q, keys, SORTS[i]).unwrap(),
            want,
            "{i} {q:?} {keys:?}"
        );
    }
    let indexed_plan = c.prepare("EXPLAIN QUERY PLAN SELECT t.track_id FROM track_grams g CROSS JOIN tracks t ON g.vault_id=t.vault_id AND g.track_id=t.track_id WHERE t.vault_id=?1 AND KIYORA_SEARCH(t.title,t.performer,t.album,?2)=1 AND ?3 IS NULL AND track_grams MATCH ?4 ORDER BY t.title COLLATE KIYORA_TEXT,t.track_id LIMIT 100001").unwrap()
        .query_map(params![binding().vault_id.to_string(), "яблоко", None::<String>, "\"яблоко\""], |r| r.get::<_,String>(3)).unwrap().collect::<Result<Vec<_>,_>>().unwrap();
    eprintln!("FTS: {indexed_plan:?}");
    assert!(indexed_plan[0].contains("VIRTUAL TABLE INDEX"));
    assert!(
        indexed_plan
            .iter()
            .any(|s| s.contains("vault_id=? AND track_id=?"))
    );
    drop(db);
    drop(c);
    Database::open_reader(&path, binding())
        .unwrap()
        .validate()
        .unwrap();
}
#[test]
fn failed_v6_upgrade_rolls_back_first_index_and_version() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("vault.sqlite");
    let mut db = Database::open(&path, binding()).unwrap();
    db.apply_records(&[record(0, "Ёж", "Артист", "Альбом")])
        .unwrap();
    let before = db.state().unwrap();
    let cursor = db.cursor().unwrap();
    drop(db);
    let c = connection(&path);
    c.execute_batch(DROP).unwrap();
    // A conflicting table name makes the second CREATE INDEX fail, after the
    // first succeeds within the migration's transaction.
    c.execute_batch("CREATE TABLE tracks_order_artist (placeholder INTEGER)")
        .unwrap();
    drop(c);
    assert!(Database::open(&path, binding()).is_err());
    let c = connection(&path);
    assert_eq!(
        c.query_row("PRAGMA user_version", [], |r| r.get::<_, u32>(0))
            .unwrap(),
        5
    );
    assert_eq!(
        c.query_row(
            "SELECT count(*) FROM sqlite_schema WHERE type='index' AND name LIKE 'tracks_order_%'",
            [],
            |r| r.get::<_, u32>(0)
        )
        .unwrap(),
        0
    );
    c.execute_batch("DROP TABLE tracks_order_artist").unwrap();
    drop(c);
    let db = Database::open(&path, binding()).unwrap();
    assert_eq!(db.state().unwrap(), before);
    assert_eq!(db.cursor().unwrap(), cursor);
    db.validate().unwrap();
}
#[test]
fn utf16_database_keeps_unicode_scalar_order_for_fts_candidates() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("utf16.sqlite");
    let c = Connection::open(&path).unwrap();
    c.execute_batch("PRAGMA encoding='UTF-16le'; CREATE TABLE encoding_marker(dummy INTEGER)")
        .unwrap();
    drop(c);
    let mut db = Database::open(&path, binding()).unwrap();
    db.apply_records(&[
        record(0, "\u{10000}", "A", "Unicode"),
        record(1, "\u{e000}", "A", "Unicode"),
    ])
    .unwrap();
    let c = connection(&path);
    assert_eq!(
        c.query_row("PRAGMA encoding", [], |r| r.get::<_, String>(0))
            .unwrap(),
        "UTF-16le"
    );
    let old = old_ids(&c, ORDERS[1], Some("Unicode"), None);
    assert_eq!(old, vec![Uuid::from_u128(2), Uuid::from_u128(1)]);
    assert_eq!(
        db.filtered_library_ids(Some("Unicode"), None, TrackSort::Title)
            .unwrap(),
        old
    );
}
fn stats(label: &str, mut data: Vec<Duration>) {
    data.sort_unstable();
    let n = data.len();
    println!(
        "{label}: n={n} p50={:.3}ms p95={:.3}ms",
        data[(n * 50).div_ceil(100) - 1].as_secs_f64() * 1000.,
        data[(n * 95).div_ceil(100) - 1].as_secs_f64() * 1000.
    );
}
#[test]
#[ignore = "manual paired 100k real projection benchmark"]
fn paired_100k_ids() {
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path().join("vault.sqlite");
    if let Some(source) = std::env::var_os("KIYORA_BENCH_DB") {
        std::fs::copy(source, &path).unwrap();
    } else {
        let mut db = Database::open(&path, binding()).unwrap();
        let t = Instant::now();
        let records = (0..100_000)
            .map(|i| {
                record(
                    i,
                    &format!("Track {i:06}"),
                    "Artist",
                    if i < 10_000 { "Subset" } else { "Remainder" },
                )
            })
            .collect::<Vec<_>>();
        db.apply_records(&records).unwrap();
        drop(records);
        db.checkpoint().unwrap();
        drop(db);
        println!("seed {:?}", t.elapsed());
        let c = connection(&path);
        c.execute_batch(DROP).unwrap();
        drop(c);
    }
    let c = connection(&path);
    assert_eq!(
        c.query_row("PRAGMA user_version", [], |r| r.get::<_, u32>(0))
            .unwrap(),
        5
    );
    let mut expected = vec![];
    for (n, q) in [(10_000, Some("Subset")), (100_000, None)] {
        let mut times = vec![];
        for i in 0..11 {
            let t = Instant::now();
            let got = old_ids(&c, ORDERS[1], q, None);
            let elapsed = t.elapsed();
            assert_eq!(got.len(), n);
            if i == 0 {
                expected.push(got);
            } else {
                times.push(elapsed);
            }
        }
        stats(&format!("v5 {n}"), times);
    }
    drop(c);
    let t = Instant::now();
    let db = Database::open(&path, binding()).unwrap();
    println!("upgrade {:?}", t.elapsed());
    for ((n, q), want) in [(10_000, Some("Subset")), (100_000, None)]
        .into_iter()
        .zip(expected)
    {
        let mut times = vec![];
        for i in 0..11 {
            let t = Instant::now();
            let got = db.filtered_library_ids(q, None, TrackSort::Title).unwrap();
            let elapsed = t.elapsed();
            assert_eq!(got, want);
            if i > 0 {
                times.push(elapsed);
            }
        }
        stats(&format!("v6 {n}"), times);
    }
    if let Some(path_out) = std::env::var_os("KIYORA_BENCH_UPGRADED_DB") {
        db.checkpoint().unwrap();
        drop(db);
        assert!(!std::path::Path::new(&path_out).exists());
        std::fs::copy(&path, path_out).unwrap();
    }
}

/// Paired search-sort experiment on the exact disposable 100k fixture.
#[test]
#[ignore = "requires KIYORA_BENCH_DB pointing to the disposable 100k fixture"]
fn search_sort_experiment() {
    let path = std::env::var_os("KIYORA_BENCH_DB").unwrap();
    let c = connection(std::path::Path::new(&path));
    assert_eq!(
        c.query_row("PRAGMA encoding", [], |r| r.get::<_, String>(0))
            .unwrap(),
        "UTF-8"
    );
    let expected = old_ids(&c, ORDERS[1], Some("Subset"), None);
    assert_eq!(expected.len(), 10_000);
    let mut old = vec![];
    let mut folded = vec![];
    for i in 0..11 {
        for (order, times) in [
            (ORDERS[1], &mut old),
            (
                "KIYORA_FOLD(t.title) COLLATE BINARY,t.track_id",
                &mut folded,
            ),
        ] {
            let t = Instant::now();
            let actual = old_ids(&c, order, Some("Subset"), None);
            let dt = t.elapsed();
            assert_eq!(actual, expected);
            if i > 0 {
                times.push(dt);
            }
        }
    }
    stats("FTS collated", old);
    stats("FTS folded sort key", folded);
}
