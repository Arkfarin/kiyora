#![allow(clippy::unwrap_used)]

use sha2::{Digest, Sha256};
use vault_media::CacheManager;

#[test]
fn restart_keeps_pinned_repair_intent_for_missing_or_corrupt_media() {
    for missing in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("cache");
        let source = dir.path().join("source");
        let bytes = [7u8; 40];
        let sha = hex::encode(Sha256::digest(bytes));
        std::fs::write(&source, bytes).unwrap();
        let cache = CacheManager::open(&root, 40).unwrap();
        let leased = cache.insert("track".into(), &source, &sha, true).unwrap();
        if missing {
            std::fs::remove_file(&leased.path).unwrap();
        } else {
            std::fs::write(&leased.path, [9u8; 40]).unwrap();
        }
        drop(leased);
        drop(cache);

        let reopened = CacheManager::open(&root, 40).unwrap();
        assert!(reopened.acquire_for_playback("track").unwrap().is_none());
        let entries = reopened.entries().unwrap();
        assert_eq!(entries.len(), 1);
        assert!(entries[0].pinned);
        let partial = reopened
            .prepare_partial_download("track", 1, 40, Some(&sha))
            .unwrap();
        std::fs::write(partial.path(), bytes).unwrap();
        let repaired = partial.publish(&sha, false).unwrap();
        assert!(repaired.entry.pinned);
        assert_eq!(std::fs::read(&repaired.path).unwrap(), bytes);
        drop(repaired);
        assert_eq!(reopened.clear_unpinned().unwrap(), 0);
    }
}

#[test]
fn restart_discards_only_unpinned_corrupt_copy() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("cache");
    let source = dir.path().join("source");
    let bytes = [7u8; 40];
    let digest = hex::encode(Sha256::digest(bytes));
    std::fs::write(&source, bytes).unwrap();
    let cache = CacheManager::open(&root, 100).unwrap();
    let leased = cache
        .insert("track".into(), &source, &digest, false)
        .unwrap();
    let obsolete = leased.path.clone();
    std::fs::write(&obsolete, [9u8; 40]).unwrap();
    drop(leased);
    drop(cache);
    let reopened = CacheManager::open(&root, 100).unwrap();
    assert!(reopened.entries().unwrap().is_empty());
    assert!(!obsolete.exists());
}

#[test]
fn repair_refuses_active_lease_before_reserving_network_transfer() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("cache");
    let source = dir.path().join("source");
    let bytes = [3u8; 40];
    std::fs::write(&source, bytes).unwrap();
    let sha = hex::encode(Sha256::digest(bytes));
    let cache = CacheManager::open(&root, 40).unwrap();
    let lease = cache.insert("track".into(), &source, &sha, true).unwrap();
    std::fs::write(&lease.path, [2u8; 40]).unwrap();
    assert!(matches!(
        cache.prepare_partial_download("track", 1, 40, Some(&sha)),
        Err(vault_media::MediaError::CacheBusy)
    ));
    assert!(cache.entries().unwrap()[0].pinned);
    drop(lease);
    assert!(
        cache
            .prepare_partial_download("track", 1, 40, Some(&sha))
            .is_ok()
    );
}

#[test]
fn automatic_repair_preserves_explicit_pin() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("cache");
    let cache = CacheManager::open(&root, 100).unwrap();
    let source = dir.path().join("source");
    let bytes = [7u8; 40];
    let digest = hex::encode(Sha256::digest(bytes));
    std::fs::write(&source, bytes).unwrap();
    let old = cache
        .insert("track".into(), &source, &digest, true)
        .unwrap();
    std::fs::write(&old.path, [9u8; 40]).unwrap();
    drop(old);
    assert!(cache.acquire_for_playback("track").unwrap().is_none());
    let partial = cache
        .prepare_partial_download("track", 1, 40, Some(&digest))
        .unwrap();
    std::fs::write(partial.path(), bytes).unwrap();
    let repaired = partial.publish(&digest, false).unwrap();
    assert!(repaired.entry.pinned);
    assert_eq!(std::fs::read(&repaired.path).unwrap(), bytes);
    drop(repaired);
    assert_eq!(cache.clear_unpinned().unwrap(), 0);
    drop(cache);
    assert!(
        CacheManager::open(&root, 100)
            .unwrap()
            .acquire("track")
            .unwrap()
            .unwrap()
            .entry
            .pinned
    );
}

#[test]
fn failed_existing_file_pin_publication_rolls_back_index() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("cache");
    let cache = CacheManager::open(&root, 100).unwrap();
    let source = dir.path().join("source");
    let bytes = [7u8; 40];
    let digest = hex::encode(Sha256::digest(bytes));
    std::fs::write(&source, bytes).unwrap();
    drop(
        cache
            .insert("track".into(), &source, &digest, false)
            .unwrap(),
    );
    let before = cache.entries().unwrap();
    std::fs::rename(root.join("index.json"), root.join("saved-index.json")).unwrap();
    std::fs::create_dir(root.join("index.json")).unwrap();
    assert!(
        cache
            .insert("track".into(), &source, &digest, true)
            .is_err()
    );
    assert_eq!(cache.entries().unwrap(), before);
    std::fs::remove_dir(root.join("index.json")).unwrap();
    std::fs::rename(root.join("saved-index.json"), root.join("index.json")).unwrap();
    assert_eq!(cache.clear_unpinned().unwrap(), 40);
}
