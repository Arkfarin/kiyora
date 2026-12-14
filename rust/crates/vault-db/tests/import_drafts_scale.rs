#![allow(clippy::unwrap_used)]

use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::time::Instant;
use uuid::Uuid;
use vault_db::import_drafts::{ImportDraftDb, ImportDraftRow};

fn row(id: Uuid, cover: &str, ordinal: usize) -> ImportDraftRow {
    ImportDraftRow {
        draft_id: id,
        json: json!({
            "id": id.to_string(),
            "trackId": Uuid::new_v4().to_string(),
            "sourceId": Uuid::new_v4().to_string(),
            "filename": format!("track-{ordinal}.flac"),
            "path": format!("/fixture/track-{ordinal}.flac"),
            "fields": {"title": format!("Title {ordinal}")},
            "lyricsText": "Sample",
            "artwork": cover,
            "request": {"title": "Immutable", "artwork": cover, "writeTags": true}
        })
        .to_string(),
    }
}

/// A deterministic 10/100/1,000-row synthetic benchmark: the mutation writes
/// one changed row regardless of the number of existing drafts. This prints
/// observable elapsed timings with --nocapture; no real accounts are used.
#[test]
fn bench_batch_and_single_delta_for_10_100_1000_drafts() {
    let image = vec![0x6b; 8192];
    let cover_digest = hex::encode(Sha256::digest(&image));
    let cover = STANDARD.encode(image);
    for size in [10usize, 100, 1000] {
        let root = tempfile::tempdir().unwrap();
        let mut database =
            ImportDraftDb::open(root.path().join("drafts.sqlite"), Uuid::new_v4()).unwrap();
        let ids: Vec<_> = (0..size).map(|_| Uuid::new_v4()).collect();
        let drafts: Vec<_> = ids
            .iter()
            .enumerate()
            .map(|(i, id)| row(*id, &cover, i))
            .collect();
        let started = Instant::now();
        database.apply(&drafts, &[]).unwrap();
        let initial = started.elapsed();
        let started = Instant::now();
        database
            .apply(&[row(ids[size / 2], &cover, size / 2 + 1)], &[])
            .unwrap();
        let delta = started.elapsed();
        let started = Instant::now();
        let restored = database.list_refs().unwrap();
        let read = started.elapsed();
        let started = Instant::now();
        let fetched = database
            .covers(std::slice::from_ref(&cover_digest))
            .unwrap();
        let cover_read = started.elapsed();
        let stats = database.stats().unwrap();
        assert_eq!(stats.draft_count, size as u64);
        assert_eq!(stats.artwork_count, 1);
        assert_eq!(stats.artwork_bytes, 8192);
        assert_eq!(restored.len(), size);
        assert_eq!(fetched.len(), 1);
        assert!(restored.iter().all(|entry| entry.json.len() < 2048));
        eprintln!(
            "import-drafts n={size} batch_ms={:.3} single_delta_ms={:.3} refs_restore_ms={:.3} unique_cover_fetch_ms={:.3} artwork_blobs={}",
            initial.as_secs_f64() * 1000.0,
            delta.as_secs_f64() * 1000.0,
            read.as_secs_f64() * 1000.0,
            cover_read.as_secs_f64() * 1000.0,
            stats.artwork_count
        );
    }
}
