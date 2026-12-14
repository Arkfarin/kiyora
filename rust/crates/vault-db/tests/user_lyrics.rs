#![allow(clippy::unwrap_used)]

use uuid::Uuid;
use vault_db::{DbError, UserLyrics, UserLyricsStore};

fn record(track_id: Uuid, text: &str, offset_ms: i32) -> UserLyrics {
    UserLyrics {
        track_id,
        format: "lrc".into(),
        text: text.into(),
        source: "Ваш текст".into(),
        fetched_at_ms: 1_797_210_000_000,
        offset_ms,
        source_url: None,
        attribution: None,
        license: None,
    }
}

#[test]
fn manual_lyrics_and_offsets_survive_restart_without_a_cache_cap() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("user-lyrics.sqlite");
    let mut db = UserLyricsStore::open(&path).unwrap();
    let ids: Vec<_> = (0..360).map(|_| Uuid::new_v4()).collect();
    for (index, id) in ids.iter().enumerate() {
        let offset = i32::try_from(index).unwrap() - 150;
        db.put(&record(*id, &format!("[00:01.00]Line {index}"), offset))
            .unwrap();
    }
    drop(db);
    let reopened = UserLyricsStore::open(&path).unwrap();
    for (index, id) in ids.iter().enumerate() {
        let restored = reopened.read(*id).unwrap().unwrap();
        assert_eq!(restored.text, format!("[00:01.00]Line {index}"));
        assert_eq!(restored.offset_ms, i32::try_from(index).unwrap() - 150);
    }
}

#[test]
fn invalid_import_rolls_back_all_rows_without_touching_existing_edits() {
    let dir = tempfile::tempdir().unwrap();
    let mut db = UserLyricsStore::open(dir.path().join("lyrics.sqlite")).unwrap();
    let existing = Uuid::new_v4();
    let new = Uuid::new_v4();
    db.put(&record(existing, "newer edit", 900)).unwrap();
    let bad = record(Uuid::nil(), "unsafe", 0);
    assert!(matches!(
        db.import_legacy(&[record(new, "legacy", 10), bad]),
        Err(DbError::InvalidUserLyrics)
    ));
    assert_eq!(db.read(new).unwrap(), None);
    assert_eq!(db.read(existing).unwrap().unwrap().text, "newer edit");

    db.import_legacy(&[
        record(existing, "outdated legacy", 20),
        record(new, "migrated", -100),
    ])
    .unwrap();
    db.import_legacy(&[record(existing, "older retry", 30)])
        .unwrap();
    assert_eq!(db.read(existing).unwrap().unwrap().text, "newer edit");
    assert_eq!(db.read(new).unwrap().unwrap().offset_ms, -100);
}

#[test]
fn profile_local_databases_are_independent_and_remove_is_explicit() {
    let dir = tempfile::tempdir().unwrap();
    let a = dir.path().join("profile-a.sqlite");
    let b = dir.path().join("profile-b.sqlite");
    let track = Uuid::new_v4();
    let mut first = UserLyricsStore::open(&a).unwrap();
    let mut second = UserLyricsStore::open(&b).unwrap();
    first.put(&record(track, "Personal", 123)).unwrap();
    second.put(&record(track, "Work", -400)).unwrap();
    assert_eq!(first.read(track).unwrap().unwrap().text, "Personal");
    assert_eq!(second.read(track).unwrap().unwrap().text, "Work");
    first.remove(track).unwrap();
    assert_eq!(first.read(track).unwrap(), None);
    assert_eq!(second.read(track).unwrap().unwrap().offset_ms, -400);
}

#[test]
fn invalid_values_do_not_modify_a_valid_saved_record() {
    let dir = tempfile::tempdir().unwrap();
    let mut db = UserLyricsStore::open(dir.path().join("lyrics.sqlite")).unwrap();
    let track = Uuid::new_v4();
    db.put(&record(track, "Keep", 0)).unwrap();
    for invalid in [
        record(track, "too large", 15001),
        record(track, &"X".repeat(128 * 1024 + 1), 0),
        UserLyrics {
            format: "unknown".into(),
            ..record(track, "wrong format", 0)
        },
    ] {
        assert!(matches!(db.put(&invalid), Err(DbError::InvalidUserLyrics)));
    }
    assert_eq!(db.read(track).unwrap().unwrap().text, "Keep");
}

#[test]
fn restoring_original_keeps_legacy_migration_from_resurrecting_a_deleted_edit() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("user-lyrics.sqlite");
    let track = Uuid::new_v4();
    let legacy = record(track, "old manual text", 500);
    let mut db = UserLyricsStore::open(&path).unwrap();
    db.import_legacy(std::slice::from_ref(&legacy)).unwrap();
    db.remove(track).unwrap();
    assert_eq!(db.read(track).unwrap(), None);
    drop(db);

    let mut reopened = UserLyricsStore::open(&path).unwrap();
    // The old JSON still exists if the process crashed before cache rewrite.
    reopened.import_legacy(&[legacy]).unwrap();
    assert_eq!(reopened.read(track).unwrap(), None);
    reopened.put(&record(track, "fresh edit", -150)).unwrap();
    assert_eq!(reopened.read(track).unwrap().unwrap().text, "fresh edit");
}

#[cfg(unix)]
#[test]
fn symlink_database_cannot_redirect_lyrics_outside_profile() {
    use std::os::unix::fs::symlink;

    let dir = tempfile::tempdir().unwrap();
    let other = dir.path().join("external.txt");
    std::fs::write(&other, b"do not overwrite").unwrap();
    symlink(&other, dir.path().join("user-lyrics.sqlite")).unwrap();
    assert!(matches!(
        UserLyricsStore::open(dir.path().join("user-lyrics.sqlite")),
        Err(DbError::InvalidUserLyrics)
    ));
    assert_eq!(std::fs::read(&other).unwrap(), b"do not overwrite");
}
