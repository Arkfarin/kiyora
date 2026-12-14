#![allow(clippy::unwrap_used)]

use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde_json::{Value, json};
use uuid::Uuid;
use vault_db::{
    DbError,
    import_drafts::{ImportDraftCover, ImportDraftDb, ImportDraftRow},
};

fn row(id: Uuid, title: &str, cover: Option<&[u8]>, frozen: bool) -> ImportDraftRow {
    let cover = cover.map(|bytes| STANDARD.encode(bytes));
    ImportDraftRow {
        draft_id: id,
        json: json!({
            "id": id.to_string(),
            "trackId": Uuid::new_v4().to_string(),
            "sourceId": Uuid::new_v4().to_string(),
            "path": "/music/song.flac",
            "filename": "song.flac",
            "fields": {"title": title, "artist": "Artist"},
            "artwork": cover,
            "lyricsText": "[00:01.00]words",
            "allowDuplicate": true,
            "request": if frozen {
                json!({"title": title, "artwork": cover, "lyrics": {"lines": [{"startMs":"1000","endMs":null,"text":"words"}]}, "writeTags":true})
            } else { Value::Null }
        })
        .to_string(),
    }
}

#[test]
fn frozen_request_and_exact_ids_survive_restart_without_duplicate_cover_bytes() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("user-import-drafts.sqlite");
    let vault = Uuid::new_v4();
    let a = Uuid::new_v4();
    let b = Uuid::new_v4();
    let cover = vec![29u8; 32 * 1024];
    let first = row(a, "First", Some(&cover), true);
    let second = row(b, "Second", Some(&cover), true);
    {
        let mut db = ImportDraftDb::open(&db_path, vault).unwrap();
        db.apply(&[first.clone(), second.clone()], &[]).unwrap();
        let stats = db.stats().unwrap();
        assert_eq!(stats.draft_count, 2);
        assert_eq!(stats.artwork_count, 1);
        assert_eq!(stats.artwork_bytes, cover.len() as u64);
    }
    let db = ImportDraftDb::open(&db_path, vault).unwrap();
    let records = db.list().unwrap();
    assert_eq!(records.len(), 2);
    for original in [first, second] {
        let saved = records
            .iter()
            .find(|r| r.draft_id == original.draft_id)
            .unwrap();
        let restored: Value = serde_json::from_str(&saved.json).unwrap();
        let expected: Value = serde_json::from_str(&original.json).unwrap();
        assert_eq!(restored, expected);
    }
}

#[test]
fn changing_one_row_preserves_every_other_row_and_gc_only_orphan_covers() {
    let dir = tempfile::tempdir().unwrap();
    let mut db = ImportDraftDb::open(dir.path().join("drafts.sqlite"), Uuid::new_v4()).unwrap();
    let a = Uuid::new_v4();
    let b = Uuid::new_v4();
    let shared = vec![4u8; 65536];
    let changed = vec![7u8; 65536];
    db.apply(
        &[
            row(a, "Old", Some(&shared), true),
            row(b, "B", Some(&shared), true),
        ],
        &[],
    )
    .unwrap();
    db.apply(&[row(a, "New", Some(&changed), true)], &[])
        .unwrap();
    let after = db.list().unwrap();
    assert_eq!(after.len(), 2);
    assert_eq!(db.stats().unwrap().artwork_count, 2);
    assert_eq!(
        serde_json::from_str::<Value>(&after.iter().find(|r| r.draft_id == b).unwrap().json)
            .unwrap()["fields"]["title"],
        "B"
    );
    db.apply(&[], &[b]).unwrap();
    assert_eq!(db.stats().unwrap().artwork_count, 1);
    db.apply(&[], &[a]).unwrap();
    assert_eq!(db.stats().unwrap().artwork_count, 0);
    assert_eq!(db.stats().unwrap().artwork_bytes, 0);
}

#[test]
fn restore_and_delta_transfer_each_unique_cover_once() {
    use sha2::{Digest, Sha256};

    let dir = tempfile::tempdir().unwrap();
    let mut database =
        ImportDraftDb::open(dir.path().join("drafts.sqlite"), Uuid::new_v4()).unwrap();
    let bytes = vec![0xab; 8 * 1024 * 1024];
    let digest = hex::encode(Sha256::digest(&bytes));
    let ids: Vec<_> = (0..100).map(|_| Uuid::new_v4()).collect();
    let rows: Vec<_> = ids
        .iter()
        .map(|id| ImportDraftRow {
            draft_id: *id,
            json: json!({
                "id": id.to_string(),
                "artwork": null,
                "artworkDigest": digest,
                "request": {"title":"Frozen", "artwork":null,"artworkDigest":digest}
            })
            .to_string(),
        })
        .collect();
    database
        .apply_with_covers(
            &rows,
            &[],
            &[ImportDraftCover {
                digest: digest.clone(),
                bytes: bytes.clone(),
            }],
        )
        .unwrap();
    let light = database.list_refs().unwrap();
    assert_eq!(light.len(), 100);
    assert!(
        light.iter().all(|draft| draft.json.len() < 1024),
        "100 drafts must not each contain 8 MiB of base64"
    );
    let saved: Value = serde_json::from_str(&light[0].json).unwrap();
    assert_eq!(saved["artworkDigest"], digest);
    assert_eq!(saved["request"]["artworkDigest"], digest);
    let covers = database.covers(std::slice::from_ref(&digest)).unwrap();
    assert_eq!(covers.len(), 1);
    assert_eq!(covers[0].bytes, bytes);
    assert_eq!(database.stats().unwrap().artwork_count, 1);
    // Reconstructing every 8 MiB cover would cause 800 MiB of JSON copies;
    // the FRB API deliberately uses list_refs + one digest fetch instead.
}

#[test]
fn rejected_blob_hash_and_cross_vault_cover_reads_leave_db_unchanged() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("drafts.sqlite");
    let vault_a = Uuid::new_v4();
    let vault_b = Uuid::new_v4();
    let id = Uuid::new_v4();
    let mut first = ImportDraftDb::open(&path, vault_a).unwrap();
    let cover = vec![42u8; 100];
    first
        .apply(&[row(id, "A", Some(&cover), false)], &[])
        .unwrap();
    let refs: Value = serde_json::from_str(&first.list_refs().unwrap()[0].json).unwrap();
    let digest = refs["artworkDigest"].as_str().unwrap().to_owned();
    let wrong_hash = "0".repeat(64);
    assert!(matches!(
        first.apply_with_covers(
            &[],
            &[],
            &[ImportDraftCover {
                digest: wrong_hash,
                bytes: cover.clone()
            }]
        ),
        Err(DbError::Schema)
    ));
    assert_eq!(first.stats().unwrap().artwork_count, 1);
    let another = ImportDraftDb::open(&path, vault_b).unwrap();
    assert!(matches!(another.covers(&[digest]), Err(DbError::Binding)));
    assert_eq!(another.stats().unwrap().artwork_count, 0);
    assert_eq!(another.stats().unwrap().artwork_bytes, 0);
}

#[test]
fn invalid_batch_rolls_back_valid_prefix_and_existing_frozen_request() {
    let dir = tempfile::tempdir().unwrap();
    let mut db = ImportDraftDb::open(dir.path().join("drafts.sqlite"), Uuid::new_v4()).unwrap();
    let id = Uuid::new_v4();
    let existing = row(id, "Committed", Some(b"image"), true);
    db.apply(std::slice::from_ref(&existing), &[]).unwrap();
    let new = row(Uuid::new_v4(), "New", Some(b"another image"), true);
    let invalid = ImportDraftRow {
        draft_id: Uuid::new_v4(),
        json: json!({"id":"a mismatching UUID", "artwork": null}).to_string(),
    };
    assert!(matches!(
        db.apply(&[new, invalid], &[id]),
        Err(DbError::Schema)
    ));
    assert_eq!(db.stats().unwrap().draft_count, 1);
    assert_eq!(db.stats().unwrap().artwork_count, 1);
    assert_eq!(
        serde_json::from_str::<Value>(&db.list().unwrap()[0].json).unwrap()["fields"]["title"],
        "Committed"
    );
}

#[test]
fn migration_preserves_newer_edits_and_tombstones_across_crashes() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("drafts.sqlite");
    let vault = Uuid::new_v4();
    let id = Uuid::new_v4();
    let removed = Uuid::new_v4();
    let legacy = vec![
        row(id, "Legacy", None, true),
        row(removed, "Removed", None, true),
    ];
    {
        let mut db = ImportDraftDb::open(&path, vault).unwrap();
        db.migrate_legacy(&legacy).unwrap();
        db.apply(&[row(id, "Newer frozen request", None, true)], &[removed])
            .unwrap();
    }
    let mut db = ImportDraftDb::open(&path, vault).unwrap();
    db.migrate_legacy(&legacy).unwrap(); // Legacy JSON still on disk after crash.
    assert_eq!(db.list().unwrap().len(), 1);
    let restored: Value = serde_json::from_str(&db.list().unwrap()[0].json).unwrap();
    assert_eq!(restored["request"]["title"], "Newer frozen request");
    // Explicit future re-creation with the same ID may still succeed.
    db.apply(&[row(removed, "Explicit new edit", None, false)], &[])
        .unwrap();
    assert_eq!(db.list().unwrap().len(), 2);
}

#[test]
fn vault_rows_are_independent_and_future_version_is_rejected() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("drafts.sqlite");
    let vault = Uuid::new_v4();
    let draft = row(Uuid::new_v4(), "Private", None, false);
    ImportDraftDb::open(&path, vault)
        .unwrap()
        .apply(std::slice::from_ref(&draft), &[])
        .unwrap();
    let other_vault = Uuid::new_v4();
    let other = row(draft.draft_id, "Other vault", None, false);
    let mut different = ImportDraftDb::open(&path, other_vault).unwrap();
    assert!(different.list().unwrap().is_empty());
    different.apply(&[other], &[]).unwrap();
    different.apply(&[], &[draft.draft_id]).unwrap();
    assert_eq!(different.list().unwrap().len(), 0);
    assert_eq!(
        ImportDraftDb::open(&path, vault)
            .unwrap()
            .list()
            .unwrap()
            .len(),
        1
    );
    let connection = rusqlite::Connection::open(&path).unwrap();
    connection.pragma_update(None, "user_version", 99).unwrap();
    assert!(matches!(
        ImportDraftDb::open(&path, vault),
        Err(DbError::Schema)
    ));
    connection.pragma_update(None, "user_version", 1).unwrap();
    assert_eq!(
        ImportDraftDb::open(&path, vault)
            .unwrap()
            .list()
            .unwrap()
            .len(),
        1
    );
}

#[cfg(unix)]
#[test]
fn symlink_database_is_rejected_before_read_or_write() {
    use std::os::unix::fs::symlink;
    let dir = tempfile::tempdir().unwrap();
    let external = dir.path().join("private.txt");
    std::fs::write(&external, b"do not modify").unwrap();
    symlink(&external, dir.path().join("drafts.sqlite")).unwrap();
    assert!(matches!(
        ImportDraftDb::open(dir.path().join("drafts.sqlite"), Uuid::new_v4()),
        Err(DbError::Binding)
    ));
    assert_eq!(std::fs::read(&external).unwrap(), b"do not modify");
}
