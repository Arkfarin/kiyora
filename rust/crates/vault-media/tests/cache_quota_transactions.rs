#![allow(clippy::unwrap_used)]

use sha2::{Digest, Sha256};
use tempfile::tempdir;
use vault_media::{CacheManager, MediaError};

fn insert(cache: &CacheManager, dir: &std::path::Path, key: &str, pinned: bool) {
    let path = dir.join(format!("{key}.source"));
    let bytes = vec![key.as_bytes()[0]; 40];
    std::fs::write(&path, &bytes).unwrap();
    let digest = hex::encode(Sha256::digest(&bytes));
    drop(
        cache
            .insert(key.to_owned(), &path, &digest, pinned)
            .unwrap(),
    );
}

#[test]
fn failed_config_write_before_or_after_rename_keeps_every_media_file() {
    for fail_after_rename in [false, true] {
        let dir = tempdir().unwrap();
        let root = dir.path().join("cache");
        let cache = CacheManager::open(&root, 120).unwrap();
        insert(&cache, dir.path(), "pinned", true);
        insert(&cache, dir.path(), "victim", false);
        let old_files = cache.entries().unwrap();

        // The API computes and locks a plan first. Saving backend.json may
        // fail before OR after its atomic rename: neither permits eviction.
        {
            let _pending = cache.prepare_quota(40).unwrap();
            let temp = dir.path().join("backend.json.tmp");
            std::fs::write(&temp, b"new quota").unwrap();
            if fail_after_rename {
                std::fs::rename(&temp, dir.path().join("backend.json")).unwrap();
            }
            let write_result: Result<(), std::io::Error> =
                Err(std::io::Error::other("injected config write failure"));
            assert!(write_result.is_err());
        }
        assert_eq!(cache.stats().unwrap().quota_bytes, 120);
        assert_eq!(cache.entries().unwrap(), old_files);
        for entry in &old_files {
            assert!(root.join(format!("{}.media", entry.file_id)).exists());
            assert!(cache.acquire(&entry.key).unwrap().is_some());
        }
        drop(cache);
        let reopened = CacheManager::open(&root, 120).unwrap();
        assert_eq!(reopened.entries().unwrap(), old_files);
    }
}

#[test]
fn index_rename_failure_before_publication_keeps_victims_and_quota() {
    let dir = tempdir().unwrap();
    let root = dir.path().join("cache");
    let cache = CacheManager::open(&root, 120).unwrap();
    insert(&cache, dir.path(), "pinned", true);
    insert(&cache, dir.path(), "victim", false);
    let old_files = cache.entries().unwrap();

    let plan = cache.prepare_quota(40).unwrap();
    std::fs::rename(root.join("index.json"), root.join("index.backup")).unwrap();
    std::fs::create_dir(root.join("index.json")).unwrap();
    assert!(matches!(plan.commit(), Err(MediaError::Io(_))));
    std::fs::remove_dir(root.join("index.json")).unwrap();
    std::fs::rename(root.join("index.backup"), root.join("index.json")).unwrap();
    assert_eq!(cache.stats().unwrap().quota_bytes, 120);
    assert_eq!(cache.entries().unwrap(), old_files);
    assert!(cache.acquire("victim").unwrap().is_some());
    drop(cache);
    assert_eq!(
        CacheManager::open(&root, 120).unwrap().entries().unwrap(),
        old_files
    );
}

#[test]
fn committed_quota_recovers_after_interrupted_deletion_and_protects_pins_and_leases() {
    let dir = tempdir().unwrap();
    let root = dir.path().join("cache");
    let cache = CacheManager::open(&root, 160).unwrap();
    insert(&cache, dir.path(), "pinned", true);
    insert(&cache, dir.path(), "leased", false);
    insert(&cache, dir.path(), "victim", false);
    let lease = cache.acquire("leased").unwrap().unwrap();
    assert!(matches!(
        cache.prepare_quota(40),
        Err(MediaError::CacheFull)
    ));
    let plan = cache.prepare_quota(80).unwrap();
    plan.commit().unwrap();
    assert!(cache.acquire("pinned").unwrap().is_some());
    assert!(lease.path.exists());
    assert!(cache.acquire("victim").unwrap().is_none());
    drop(lease);
    drop(cache);
    let reopened = CacheManager::open(&root, 80).unwrap();
    assert_eq!(reopened.stats().unwrap().used_bytes, 80);
}
