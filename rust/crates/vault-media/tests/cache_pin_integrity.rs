#![allow(clippy::unwrap_used)]

use sha2::{Digest, Sha256};
use vault_media::CacheManager;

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
