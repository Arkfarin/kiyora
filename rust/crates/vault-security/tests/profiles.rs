#![allow(clippy::unwrap_used)]
use std::{cell::RefCell, collections::BTreeMap};
use vault_domain::UserId;
use vault_security::*;
use zeroize::Zeroizing;

#[derive(Default)]
struct TestSecrets(RefCell<BTreeMap<String, Vec<u8>>>);
impl SecretStore for TestSecrets {
    fn get(&self, key: &str) -> Result<Option<Zeroizing<Vec<u8>>>, SecurityError> {
        Ok(self.0.borrow().get(key).cloned().map(Zeroizing::new))
    }
    fn set(&self, key: &str, value: &[u8]) -> Result<(), SecurityError> {
        self.0.borrow_mut().insert(key.into(), value.into());
        Ok(())
    }
    fn delete(&self, key: &str) -> Result<(), SecurityError> {
        self.0.borrow_mut().remove(key);
        Ok(())
    }
}
#[test]
fn profile_lock_owner_and_secret_isolation_survive_reopen() {
    let dir = tempfile::tempdir().unwrap();
    let store = ProfileStore::at(dir.path()).unwrap();
    let a = store.create("A".into()).unwrap();
    let b = store.create("B".into()).unwrap();
    assert_eq!(store.active_profile().unwrap(), None);
    store.set_active_profile(a.profile_id).unwrap();
    assert_eq!(store.active_profile().unwrap(), Some(a.profile_id));
    let mut first = store.acquire(a.profile_id).unwrap();
    assert!(matches!(
        store.acquire(a.profile_id),
        Err(SecurityError::ProfileBusy)
    ));
    first.bind_owner(UserId::new(10).unwrap()).unwrap();
    assert!(matches!(
        first.bind_owner(UserId::new(11).unwrap()),
        Err(SecurityError::AccountMismatch)
    ));
    let secrets = TestSecrets::default();
    let key = first.database_key(&secrets).unwrap();
    assert_eq!(*key, *first.database_key(&secrets).unwrap());
    let second = store.acquire(b.profile_id).unwrap();
    assert_ne!(*key, *second.database_key(&secrets).unwrap());
    assert_ne!(first.database_path(), second.database_path());
    drop(first);
    let first = store.acquire(a.profile_id).unwrap();
    assert_eq!(first.profile().owner_id, Some(UserId::new(10).unwrap()));
    assert_eq!(store.list().unwrap().len(), 2);
    std::fs::write(first.tdlib_path().join("db.sqlite"), b"encrypted").unwrap();
    assert!(matches!(
        first.database_key(&TestSecrets::default()),
        Err(SecurityError::MissingKey)
    ));
}

#[cfg(unix)]
#[test]
fn symlink_profile_and_lock_are_rejected() {
    let dir = tempfile::tempdir().unwrap();
    let store = ProfileStore::at(dir.path()).unwrap();
    let p = store.create("A".into()).unwrap();
    let profile_dir = dir.path().join("profiles").join(p.profile_id.to_string());
    std::os::unix::fs::symlink(
        dir.path().join("unrelated"),
        profile_dir.join("profile.lock"),
    )
    .unwrap();
    assert!(store.acquire(p.profile_id).is_err());
}

#[test]
fn rename_delete_preserve_other_profile_and_secrets() {
    let dir = tempfile::tempdir().unwrap();
    let store = ProfileStore::at(dir.path()).unwrap();
    let a = store.create("A".into()).unwrap();
    let b = store.create("B".into()).unwrap();
    let secrets = TestSecrets::default();
    store.set_active_profile(a.profile_id).unwrap();
    let mut lease = store.acquire(a.profile_id).unwrap();
    lease.bind_owner(UserId::new(10).unwrap()).unwrap();
    lease.database_key(&secrets).unwrap();
    secrets
        .set(&format!("{}:api-hash", a.profile_id), &[1; 32])
        .unwrap();
    let renamed = lease.rename("Renamed".into()).unwrap();
    assert_eq!(renamed.owner_id, Some(UserId::new(10).unwrap()));
    assert_eq!(renamed.profile_id, a.profile_id);
    assert!(lease.rename(" ".into()).is_err());
    assert!(matches!(
        store.delete(a.profile_id, &secrets),
        Err(SecurityError::ProfileBusy)
    ));
    drop(lease);
    let other = store.acquire(b.profile_id).unwrap();
    other.database_key(&secrets).unwrap();
    store.delete(a.profile_id, &secrets).unwrap();
    assert_eq!(store.active_profile().unwrap(), None);
    assert_eq!(store.list().unwrap(), vec![b.clone()]);
    assert!(
        secrets
            .get(&format!("{}:tdlib-key", a.profile_id))
            .unwrap()
            .is_none()
    );
    assert!(
        secrets
            .get(&format!("{}:api-hash", a.profile_id))
            .unwrap()
            .is_none()
    );
    assert!(
        secrets
            .get(&format!("{}:tdlib-key", b.profile_id))
            .unwrap()
            .is_some()
    );
}
#[test]
fn interrupted_deletion_retries_secret_cleanup() {
    let dir = tempfile::tempdir().unwrap();
    let store = ProfileStore::at(dir.path()).unwrap();
    let a = store.create("A".into()).unwrap();
    let secrets = TestSecrets::default();
    let lease = store.acquire(a.profile_id).unwrap();
    lease.database_key(&secrets).unwrap();
    let path = lease.directory().to_owned();
    drop(lease);
    let tombstone = path.with_file_name(format!("deleted-{}", a.profile_id));
    std::fs::rename(path, &tombstone).unwrap();
    assert!(store.list().unwrap().is_empty());
    store.resume_deletions(&secrets).unwrap();
    store.resume_deletions(&secrets).unwrap();
    assert!(!tombstone.exists());
    assert!(
        secrets
            .get(&format!("{}:tdlib-key", a.profile_id))
            .unwrap()
            .is_none()
    );
}

#[test]
fn tombstone_cannot_remove_credentials_of_live_profile() {
    let dir = tempfile::tempdir().unwrap();
    let store = ProfileStore::at(dir.path()).unwrap();
    let p = store.create("Live".into()).unwrap();
    let secrets = TestSecrets::default();
    let lease = store.acquire(p.profile_id).unwrap();
    lease.database_key(&secrets).unwrap();
    let marker = lease
        .directory()
        .with_file_name(format!("deleted-{}", p.profile_id));
    std::fs::create_dir(&marker).unwrap();
    assert!(store.resume_deletions(&secrets).is_err());
    assert!(store.delete(p.profile_id, &secrets).is_err());
    assert!(
        secrets
            .get(&format!("{}:tdlib-key", p.profile_id))
            .unwrap()
            .is_some()
    );
    assert_eq!(store.list().unwrap(), vec![p]);
}
