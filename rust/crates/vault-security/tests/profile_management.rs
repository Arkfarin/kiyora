#![allow(clippy::unwrap_used)]
use std::{
    cell::{Cell, RefCell},
    collections::BTreeMap,
};
use vault_security::{ProfileStore, SecretStore, SecurityError};
use zeroize::Zeroizing;

#[derive(Default)]
struct Secrets {
    values: RefCell<BTreeMap<String, Vec<u8>>>,
    fail_delete: Cell<bool>,
    deny_key: RefCell<Option<String>>,
}
impl SecretStore for Secrets {
    fn get(&self, key: &str) -> Result<Option<Zeroizing<Vec<u8>>>, SecurityError> {
        Ok(self.values.borrow().get(key).cloned().map(Zeroizing::new))
    }
    fn set(&self, key: &str, value: &[u8]) -> Result<(), SecurityError> {
        self.values.borrow_mut().insert(key.into(), value.to_vec());
        Ok(())
    }
    fn delete(&self, key: &str) -> Result<(), SecurityError> {
        if self.fail_delete.replace(false) || self.deny_key.borrow().as_deref() == Some(key) {
            return Err(SecurityError::SecureStorageUnavailable);
        }
        self.values.borrow_mut().remove(key);
        Ok(())
    }
}

#[test]
fn rename_persists_without_affecting_other_profiles() {
    let root = tempfile::tempdir().unwrap();
    let store = ProfileStore::at(root.path()).unwrap();
    let first = store.create("First".into()).unwrap();
    let second = store.create("Second".into()).unwrap();
    store.set_active_profile(first.profile_id).unwrap();
    let mut lease = store.acquire(second.profile_id).unwrap();
    assert_eq!(lease.rename("  Renamed  ".into()).unwrap().label, "Renamed");
    drop(lease);
    let reopened = ProfileStore::at(root.path()).unwrap();
    let all = reopened.list().unwrap();
    assert_eq!(all.len(), 2);
    assert!(
        all.iter()
            .any(|p| p.profile_id == first.profile_id && p.label == "First")
    );
    assert!(
        all.iter()
            .any(|p| p.profile_id == second.profile_id && p.label == "Renamed")
    );
    assert_eq!(reopened.active_profile().unwrap(), Some(first.profile_id));
    assert!(
        reopened
            .acquire(second.profile_id)
            .unwrap()
            .rename(" ".into())
            .is_err()
    );
}

#[test]
fn deleting_active_profile_removes_only_its_local_files_and_keys() {
    let root = tempfile::tempdir().unwrap();
    let store = ProfileStore::at(root.path()).unwrap();
    let first = store.create("First".into()).unwrap();
    let other = store.create("Other".into()).unwrap();
    store.set_active_profile(first.profile_id).unwrap();
    let secrets = Secrets::default();
    for id in [first.profile_id, other.profile_id] {
        secrets.set(&format!("{id}:tdlib-key"), b"key").unwrap();
        secrets.set(&format!("{id}:api-hash"), b"hash").unwrap();
    }
    let old_file = store
        .acquire(first.profile_id)
        .unwrap()
        .cache_path()
        .join("cached.track");
    std::fs::write(&old_file, b"offline").unwrap();
    let retained_file = store
        .acquire(other.profile_id)
        .unwrap()
        .cache_path()
        .join("cached.track");
    std::fs::write(&retained_file, b"keep").unwrap();
    store.delete(first.profile_id, &secrets).unwrap();
    assert_eq!(store.active_profile().unwrap(), None);
    assert!(
        store
            .list()
            .unwrap()
            .iter()
            .all(|p| p.profile_id != first.profile_id)
    );
    assert!(!old_file.exists());
    assert_eq!(std::fs::read(retained_file).unwrap(), b"keep");
    assert!(
        secrets
            .get(&format!("{}:tdlib-key", first.profile_id))
            .unwrap()
            .is_none()
    );
    assert!(
        secrets
            .get(&format!("{}:api-hash", first.profile_id))
            .unwrap()
            .is_none()
    );
    assert!(
        secrets
            .get(&format!("{}:tdlib-key", other.profile_id))
            .unwrap()
            .is_some()
    );
}

#[test]
fn interrupted_deletion_is_resumable_and_never_restores_a_deleted_profile() {
    let root = tempfile::tempdir().unwrap();
    let store = ProfileStore::at(root.path()).unwrap();
    let target = store.create("Remove".into()).unwrap();
    let secrets = Secrets::default();
    secrets
        .set(&format!("{}:tdlib-key", target.profile_id), b"key")
        .unwrap();
    secrets.fail_delete.set(true);
    assert!(matches!(
        store.delete(target.profile_id, &secrets),
        Err(SecurityError::SecureStorageUnavailable)
    ));
    assert!(store.list().unwrap().is_empty());
    assert!(
        root.path()
            .join("profiles")
            .join(format!("deleted-{}", target.profile_id))
            .exists()
    );
    store.resume_deletions(&secrets).unwrap();
    assert!(
        root.path()
            .join("profiles")
            .read_dir()
            .unwrap()
            .next()
            .is_none()
    );
    assert!(
        secrets
            .get(&format!("{}:tdlib-key", target.profile_id))
            .unwrap()
            .is_none()
    );
}

#[test]
fn a_failed_tombstone_does_not_block_unrelated_cleanup() {
    let root = tempfile::tempdir().unwrap();
    let store = ProfileStore::at(root.path()).unwrap();
    let blocked = store.create("Blocked".into()).unwrap();
    let other = store.create("Other".into()).unwrap();
    let secrets = Secrets::default();
    for id in [blocked.profile_id, other.profile_id] {
        secrets.set(&format!("{id}:tdlib-key"), b"secret").unwrap();
        secrets.fail_delete.set(true);
        assert!(store.delete(id, &secrets).is_err());
    }
    *secrets.deny_key.borrow_mut() = Some(format!("{}:tdlib-key", blocked.profile_id));
    assert!(matches!(
        store.resume_deletions(&secrets),
        Err(SecurityError::SecureStorageUnavailable)
    ));
    assert!(
        root.path()
            .join("profiles")
            .join(format!("deleted-{}", blocked.profile_id))
            .exists()
    );
    assert!(
        !root
            .path()
            .join("profiles")
            .join(format!("deleted-{}", other.profile_id))
            .exists()
    );
    assert!(
        secrets
            .get(&format!("{}:tdlib-key", other.profile_id))
            .unwrap()
            .is_none()
    );
    *secrets.deny_key.borrow_mut() = None;
    store.resume_deletions(&secrets).unwrap();
    assert!(
        root.path()
            .join("profiles")
            .read_dir()
            .unwrap()
            .next()
            .is_none()
    );
}
