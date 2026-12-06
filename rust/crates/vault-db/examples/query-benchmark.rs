//! Synthetic, disposable 1k/10k/100k library benchmark.
//! cargo run --release -p vault-db --example query-benchmark -- 1000 10000 100000
//! Prints timings in microseconds for cold/warm SQL pages and text search.
//! Never opens any application profile or Telegram storage.

use rusqlite::{Connection, params};
use std::{collections::BTreeMap, error::Error, time::Instant};
use uuid::Uuid;
use vault_db::{Binding, Database, TrackSort};
use vault_domain::{
    ChatId, MessageId, Metadata, Playlist, PlaylistEntry, Source, State, Track, UserId,
};

/// Reproduces the shipped v1 playlist page algorithm for an algorithmic A/B
/// comparison on the same disposable snapshot. This isn't a measurement of a
/// separate historical app binary.
fn legacy_page(
    connection: &Connection,
    binding: Binding,
    playlist: Uuid,
    offset: usize,
    limit: usize,
) -> Result<(), Box<dyn Error>> {
    let tx = connection.unchecked_transaction()?;
    let mut state = State::new(binding.vault_id);
    let vault = binding.vault_id.to_string();
    let id = playlist.to_string();
    let mut stmt =
        tx.prepare("SELECT json FROM playlist_entries WHERE vault_id=?1 AND playlist_id=?2")?;
    for row in stmt.query_map(params![vault, id], |r| r.get::<_, String>(0))? {
        let entry: PlaylistEntry = serde_json::from_str(&row?)?;
        state.entries.insert(entry.entry_id, entry);
    }
    drop(stmt);
    let ordered = state.playlist_order(playlist)?;
    for entry_id in ordered.iter().skip(offset).take(limit) {
        let track_id = state.entries.get(entry_id).ok_or("missing entry")?.track_id;
        let raw: String = tx.query_row(
            "SELECT json FROM tracks WHERE vault_id=?1 AND track_id=?2",
            params![vault, track_id.to_string()],
            |r| r.get(0),
        )?;
        let _: Track = serde_json::from_str(&raw)?;
    }
    tx.commit()?;
    Ok(())
}

fn percentile(sorted: &[u128], percentage: usize) -> u128 {
    sorted[((sorted.len() * percentage).div_ceil(100) - 1).min(sorted.len() - 1)]
}

fn sample(
    mut job: impl FnMut() -> Result<(), Box<dyn Error>>,
) -> Result<[u128; 4], Box<dyn Error>> {
    let mut times = Vec::with_capacity(51);
    for _ in 0..51 {
        let started = Instant::now();
        job()?;
        times.push(started.elapsed().as_micros());
    }
    times.sort_unstable();
    Ok([
        percentile(&times, 50),
        percentile(&times, 95),
        percentile(&times, 99),
        *times.last().unwrap_or(&0),
    ])
}

fn run(size: usize) -> Result<(), Box<dyn Error>> {
    let temporary = tempfile::tempdir()?;
    let path = temporary.path().join("synthetic.sqlite");
    let binding = Binding {
        vault_id: Uuid::from_u128(10),
        owner_id: UserId::new(42)?,
        chat_id: ChatId::new(-100)?,
    };
    let playlist_id = Uuid::from_u128(20);
    drop(Database::open(&path, binding)?);
    let mut connection = Connection::open(&path)?;
    Database::register_query_functions(&connection)?;
    connection.execute_batch("PRAGMA foreign_keys=ON; PRAGMA journal_mode=WAL;")?;
    let started = Instant::now();
    let tx = connection.transaction()?;
    let playlist = Playlist {
        artwork: None,
        playlist_id,
        title: "Synthetic playlist".into(),
        created_order: MessageId::new(1)?,
        updated_order: MessageId::new(1)?,
    };
    tx.execute(
        "INSERT INTO playlists(vault_id,playlist_id,title,json) VALUES (?1,?2,?3,?4)",
        params![
            binding.vault_id.to_string(),
            playlist_id.to_string(),
            playlist.title,
            serde_json::to_string(&playlist)?
        ],
    )?;
    let mut tracks = tx.prepare_cached(
        "INSERT INTO tracks(vault_id,track_id,title,performer,album,json) VALUES (?1,?2,?3,?4,?5,?6)",
    )?;
    let mut sources = tx.prepare_cached(
        "INSERT INTO track_sources(vault_id,track_id,source_id,chat_id,message_id,json) VALUES (?1,?2,?3,?4,?5,?6)",
    )?;
    let mut entries = tx.prepare_cached(
        "INSERT INTO playlist_entries(vault_id,entry_id,playlist_id,track_id,after_entry_id,order_key,json) VALUES (?1,?2,?3,?4,?5,?6,?7)",
    )?;
    let mut positions = tx.prepare_cached(
        "INSERT INTO playlist_positions(vault_id,playlist_id,position,entry_id,track_id) VALUES (?1,?2,?3,?4,?5)",
    )?;
    let vault = binding.vault_id.to_string();
    let playlist = playlist_id.to_string();
    let mut previous: Option<Uuid> = None;
    for i in 0..size {
        let id = Uuid::from_u128(100_000 + i as u128);
        let entry_id = Uuid::from_u128(300_000 + i as u128);
        let source_id = Uuid::from_u128(500_000 + i as u128);
        let source = Source {
            source_id,
            chat_id: binding.chat_id,
            message_id: MessageId::new(i as i64 + 2)?,
            sha256: None,
            size_bytes: None,
        };
        let meta = Metadata {
            title: format!("Track {i:06}"),
            performer: format!("Artist {}", i % 100),
            album: format!("Album {}", i % 1000),
            duration_ms: 240_000,
            ..Default::default()
        };
        let track = Track {
            track_id: id,
            metadata: meta.clone(),
            sources: BTreeMap::from([(source_id, source.clone())]),
            preferred_source_id: None,
            updated_order: source.message_id,
        };
        let entry = PlaylistEntry {
            entry_id,
            playlist_id,
            track_id: id,
            after_entry_id: previous,
            order_key: source.message_id,
        };
        tracks.execute(params![
            vault,
            id.to_string(),
            meta.title,
            meta.performer,
            meta.album,
            serde_json::to_string(&track)?
        ])?;
        sources.execute(params![
            vault,
            id.to_string(),
            source_id.to_string(),
            binding.chat_id.get(),
            source.message_id.get(),
            serde_json::to_string(&source)?
        ])?;
        entries.execute(params![
            vault,
            entry_id.to_string(),
            playlist,
            id.to_string(),
            previous.map(|id| id.to_string()),
            source.message_id.get(),
            serde_json::to_string(&entry)?
        ])?;
        positions.execute(params![
            vault,
            playlist,
            i as i64,
            entry_id.to_string(),
            id.to_string()
        ])?;
        previous = Some(entry_id);
    }
    drop((tracks, sources, entries, positions));
    tx.commit()?;
    let seed_ms = started.elapsed().as_millis();
    drop(connection);
    let db = Database::open_reader(&path, binding)?;
    let first = Instant::now();
    let page = db
        .playlist_detail(playlist_id, (size - 50) as u32, 50)?
        .ok_or("missing playlist")?;
    let cold_us = first.elapsed().as_micros();
    assert_eq!(page.items.len(), 50);
    assert_eq!(page.items[0].position, (size - 50) as u32);
    let pages_us = sample(|| {
        let page = db.playlist_detail(playlist_id, (size - 50) as u32, 50)?;
        assert_eq!(page.ok_or("missing playlist")?.items.len(), 50);
        Ok(())
    })?;
    let search_us = sample(|| {
        let rows = db.library(Some("Track 000001"), 0, 50)?;
        assert!(!rows.is_empty());
        Ok(())
    })?;
    let substring_us = sample(|| {
        let rows = db.library(Some("rack 000001"), 0, 50)?;
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].track_id, Uuid::from_u128(100_001));
        Ok(())
    })?;
    let queue_context_us = sample(|| {
        let ids = db.filtered_library_ids(None, None, TrackSort::Existing)?;
        assert_eq!(ids.len(), size);
        Ok(())
    })?;
    let legacy_connection = Connection::open(&path)?;
    let mut legacy = Vec::with_capacity(7);
    for _ in 0..7 {
        let begin = Instant::now();
        legacy_page(&legacy_connection, binding, playlist_id, size - 50, 50)?;
        legacy.push(begin.elapsed().as_micros());
    }
    legacy.sort_unstable();
    println!(
        "{}",
        serde_json::json!({
            "tracks": size,
            "playlist_entries": size,
            "seed_ms": seed_ms,
            "first_tail_page_us": cold_us,
            "tail_page_p50_p95_p99_max_us": pages_us,
            "legacy_reconstruction_p50_p95_p99_max_us": [
                percentile(&legacy, 50), percentile(&legacy, 95),
                percentile(&legacy, 99), *legacy.last().unwrap_or(&0)
            ],
            "fts_search_p50_p95_p99_max_us": search_us,
            "substring_search_p50_p95_p99_max_us": substring_us,
            "full_queue_ids_p50_p95_p99_max_us": queue_context_us,
            "profile": if cfg!(debug_assertions) { "debug" } else { "release" },
        })
    );
    Ok(())
}

fn main() -> Result<(), Box<dyn Error>> {
    let requested = std::env::args()
        .skip(1)
        .map(|n| n.parse::<usize>())
        .collect::<Result<Vec<_>, _>>()?;
    let sizes = if requested.is_empty() {
        vec![1000, 10_000, 100_000]
    } else {
        requested
    };
    for size in sizes {
        if !(50..=100_000).contains(&size) {
            return Err("size must be between 50 and 100000".into());
        }
        run(size)?;
    }
    Ok(())
}
