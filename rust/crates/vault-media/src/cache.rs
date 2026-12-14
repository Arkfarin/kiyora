use crate::{MAX_IMPORT_BYTES, MediaError};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    fs::{self, File, OpenOptions},
    io::{Read, Write},
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard, Weak},
};
use uuid::Uuid;

pub(crate) const DOWNLOAD_CHUNK_BYTES: u64 = 1024 * 1024;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct PartialDownload {
    schema: u32,
    key: String,
    remote_file_id: i64,
    size_bytes: u64,
    expected_sha256: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct CacheEntry {
    pub key: String,
    pub file_id: Uuid,
    pub size_bytes: u64,
    pub sha256: String,
    pub pinned: bool,
    pub last_access_unix: u64,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct CacheStats {
    pub entries: usize,
    pub pinned_entries: usize,
    pub partial_entries: usize,
    pub partial_bytes: u64,
    /// Bytes not yet written but reserved by active downloads.
    pub reserved_bytes: u64,
    /// Completed files plus bytes already written by partial downloads.
    pub used_bytes: u64,
    pub quota_bytes: u64,
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Index {
    schema: u32,
    entries: BTreeMap<String, CacheEntry>,
}
struct Inner {
    root: PathBuf,
    quota: u64,
    index: Index,
    quota_recovery_required: bool,
    leases: BTreeMap<Uuid, usize>,
    partial_leases: BTreeMap<String, u64>,
}
const QUOTA_JOURNAL: &str = "quota-undo.v1.json";

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct QuotaUndo {
    schema: u32,
    old_config: Vec<u8>,
    old_index: Index,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum QuotaStage {
    JournalBeforeRename,
    JournalAfterRename,
    ConfigBeforeRename,
    ConfigAfterRename,
    IndexBeforeRename,
    IndexAfterRename,
    BeforeCommit,
    AfterCommitUnlink,
    AfterCommitSync,
    RollbackConfigBeforeRename,
    RollbackConfigAfterRename,
    RollbackIndexBeforeRename,
    RollbackIndexAfterRename,
}
type SharedRangeRegistry = Mutex<BTreeMap<(String, i32, i64), Weak<crate::stream::SharedRanges>>>;
#[derive(Clone)]
pub struct CacheManager(Arc<Mutex<Inner>>, Arc<SharedRangeRegistry>);
/// Holds the cache index lock between quota planning and durable profile config
/// publication. Dropping an uncommitted plan leaves both index and media intact.
pub struct CacheQuotaPlan<'a> {
    state: MutexGuard<'a, Inner>,
    quota: u64,
    index: Index,
    victims: Vec<Uuid>,
}

impl CacheQuotaPlan<'_> {
    /// Compute the response before committing; no fallible filesystem reads
    /// may happen after a successful publication and file deletion.
    pub fn stats(&self) -> Result<CacheStats, MediaError> {
        stats_for(&self.state, &self.index, self.quota)
    }

    /// Publish the new index before removing any media. If index publication
    /// fails before rename, all victims remain indexed and on disk.
    pub fn commit(self) -> Result<(), MediaError> {
        self.commit_with(persist)
    }

    /// Atomically update the profile's quota and cache index using a durable
    /// undo record. The caller holds the exclusive profile lease and the
    /// configuration writer lock; this plan holds the cache mutation lock.
    pub fn commit_profile(self, config_path: &Path, next_config: &[u8]) -> Result<(), MediaError> {
        self.commit_profile_with(config_path, next_config, |_| Ok(()))
    }

    fn commit_profile_with(
        mut self,
        config_path: &Path,
        next_config: &[u8],
        mut hook: impl FnMut(QuotaStage) -> Result<(), MediaError>,
    ) -> Result<(), MediaError> {
        let root = self.state.root.clone();
        let journal = root.join(QUOTA_JOURNAL);
        ensure_no_quota_journal(&root)?;
        // A newly created cache directory must itself survive a crash before
        // it can host the durable undo record for the profile config.
        sync_directory(root.parent().ok_or(MediaError::CacheIndex)?)?;
        let old_config = read_regular(config_path, 16 * 1024)?;
        if next_config.len() > 16 * 1024 {
            return Err(MediaError::CacheIndex);
        }
        let undo = QuotaUndo {
            schema: 1,
            old_config,
            old_index: self.state.index.clone(),
        };
        let undo_bytes = serde_json::to_vec(&undo).map_err(|_| MediaError::CacheIndex)?;
        let next_index = serde_json::to_vec(&self.index).map_err(|_| MediaError::CacheIndex)?;
        if undo_bytes.len() > 5 * 1024 * 1024 || next_index.len() > 4 * 1024 * 1024 {
            return Err(MediaError::CacheIndex);
        }
        // The undo record, two publications and one rollback staging file
        // may temporarily coexist. Require that budget before any rename;
        // do not rely on evicting media to make room for the transaction.
        // Filesystem free space remains inherently advisory under concurrent
        // unrelated writers, so all later failures still follow undo recovery.
        let old_index_bytes =
            serde_json::to_vec(&undo.old_index).map_err(|_| MediaError::CacheIndex)?;
        let transaction_space = (undo_bytes.len() as u64)
            .checked_add(next_config.len() as u64)
            .and_then(|sum| sum.checked_add(next_index.len() as u64))
            .and_then(|sum| {
                sum.checked_add((undo.old_config.len() as u64).max(old_index_bytes.len() as u64))
            })
            .and_then(|sum| sum.checked_add(64 * 1024))
            .ok_or(MediaError::CacheIndex)?;
        if fs2::available_space(&root)? < transaction_space {
            return Err(MediaError::CacheFull);
        }
        // No write to either live file is allowed until the undo record is
        // durable. A failed rollback must prevent later cache operations
        // from invalidating the old index before startup can restore it.
        let result = (|| {
            write_quota_file(
                &journal,
                &undo_bytes,
                QuotaStage::JournalBeforeRename,
                QuotaStage::JournalAfterRename,
                &mut hook,
            )?;
            write_quota_file(
                config_path,
                next_config,
                QuotaStage::ConfigBeforeRename,
                QuotaStage::ConfigAfterRename,
                &mut hook,
            )?;
            write_quota_file(
                &root.join("index.json"),
                &next_index,
                QuotaStage::IndexBeforeRename,
                QuotaStage::IndexAfterRename,
                &mut hook,
            )?;
            hook(QuotaStage::BeforeCommit)?;
            fs::remove_file(&journal)?;
            Ok::<_, MediaError>(())
        })();
        if let Err(error) = result {
            // The journal might not exist if its initial rename failed. In
            // that case neither live file was touched. Otherwise undo both
            // writes before clearing the journal, even after a rename error.
            let recovered = match fs::symlink_metadata(&journal) {
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
                Ok(_) => restore_quota(&root, config_path, &undo, &mut hook),
                Err(e) => Err(e.into()),
            };
            if let Err(rollback) = recovered {
                self.state.quota_recovery_required = true;
                tracing::error!(
                    ?rollback,
                    "quota rollback incomplete; cache requires profile reopen"
                );
            }
            return Err(error);
        }
        // Both new files are already durable. After unlink, an error syncing
        // the journal directory is an ambiguous commit, NOT a failed quota
        // change. Report success but retain every victim and freeze further
        // cache operations until reopen resolves the durable journal state.
        self.state.index = self.index;
        self.state.quota = self.quota;
        if let Err(error) = hook(QuotaStage::AfterCommitUnlink).and_then(|_| sync_directory(&root))
        {
            self.state.quota_recovery_required = true;
            tracing::error!(
                ?error,
                "quota committed but journal unlink durability uncertain; cache requires profile reopen"
            );
            return Ok(());
        }
        if let Err(error) = hook(QuotaStage::AfterCommitSync) {
            tracing::warn!(
                ?error,
                "quota committed; deferring victim cleanup until reopen"
            );
            return Ok(());
        }
        for id in &self.victims {
            let _ = remove_if_regular_or_missing(&cache_path(&root, *id));
        }
        Ok(())
    }

    fn commit_with(
        mut self,
        publish: impl FnOnce(&Inner) -> Result<(), MediaError>,
    ) -> Result<(), MediaError> {
        if !self.victims.is_empty() {
            std::mem::swap(&mut self.state.index, &mut self.index);
            let mut safe_to_delete = true;
            if let Err(error) = publish(&self.state) {
                // persist() can fail on the directory fsync *after* atomic
                // rename. If the old index is still on disk, this is safely
                // reversible. Otherwise, publication may have happened: keep
                // all media bytes so a crash cannot leave missing old entries,
                // even if the directory rename was not yet durable.
                safe_to_delete = false;
                let unchanged = serde_json::to_vec(&self.index)
                    .ok()
                    .and_then(|bytes| {
                        fs::read(self.state.root.join("index.json"))
                            .ok()
                            .map(|disk| disk == bytes)
                    })
                    .unwrap_or(false);
                // An unexpected directory or symlink at the index path
                // proves the atomic regular-file replacement did not land.
                let invalid_destination = fs::symlink_metadata(self.state.root.join("index.json"))
                    .is_ok_and(|metadata| !metadata.is_file() || metadata.file_type().is_symlink());
                if unchanged || invalid_destination {
                    std::mem::swap(&mut self.state.index, &mut self.index);
                    return Err(error);
                }
            }
            if safe_to_delete {
                // Removal after durable publication is best-effort. Orphan
                // media is harmless and reconcile() cleans it up on next open.
                // No failure can be reported after files have been removed.
                for id in &self.victims {
                    let _ = remove_if_regular_or_missing(&cache_path(&self.state.root, *id));
                }
            }
        }
        self.state.quota = self.quota;
        Ok(())
    }
}
pub struct CacheLease {
    pub path: PathBuf,
    pub entry: CacheEntry,
    inner: Weak<Mutex<Inner>>,
}
/// Exclusive writer and quota reservation for a resumable download. Dropping it
/// releases the reservation while retaining completed chunks for a later retry.
pub struct PartialDownloadLease {
    path: PathBuf,
    offset: u64,
    key: String,
    name: String,
    cache: CacheManager,
}
impl PartialDownloadLease {
    pub fn path(&self) -> &Path {
        &self.path
    }
    pub fn offset(&self) -> u64 {
        self.offset
    }
    pub fn publish(self, expected_sha256: &str, pinned: bool) -> Result<CacheLease, MediaError> {
        self.cache
            .insert_inner(self.key.clone(), &self.path, expected_sha256, pinned, true)
    }
    pub fn discard(self) -> Result<(), MediaError> {
        let state = self.cache.lock_ready()?;
        cleanup_partial_files(&state.root, &self.key)
    }
}
impl Drop for PartialDownloadLease {
    fn drop(&mut self) {
        if let Ok(mut state) = self.cache.0.lock() {
            state.partial_leases.remove(&self.name);
        }
    }
}
impl CacheLease {
    /// Keep a verified immutable cache file leased for an independent local reader.
    pub(crate) fn duplicate(&self) -> Option<Self> {
        let inner = self.inner.upgrade()?;
        let mut state = inner.lock().ok()?;
        let count = state.leases.get_mut(&self.entry.file_id)?;
        *count = count.checked_add(1)?;
        Some(Self {
            path: self.path.clone(),
            entry: self.entry.clone(),
            inner: self.inner.clone(),
        })
    }
}

impl Drop for CacheLease {
    fn drop(&mut self) {
        if let Some(inner) = self.inner.upgrade()
            && let Ok(mut state) = inner.lock()
            && let Some(count) = state.leases.get_mut(&self.entry.file_id)
        {
            *count = count.saturating_sub(1);
            if *count == 0 {
                state.leases.remove(&self.entry.file_id);
            }
        }
    }
}

impl CacheManager {
    fn lock_ready(&self) -> Result<MutexGuard<'_, Inner>, MediaError> {
        let state = self.0.lock().map_err(|_| MediaError::CacheIndex)?;
        if state.quota_recovery_required {
            return Err(MediaError::CacheBusy);
        }
        Ok(state)
    }

    /// Refuse config writes while a quota undo record exists. Syncing the
    /// cache directory also resolves a previous ambiguous journal unlink
    /// before unrelated profile configuration is allowed to change.
    pub fn ensure_profile_quota_clean(root: &Path) -> Result<(), MediaError> {
        match fs::symlink_metadata(root) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Ok(meta) if meta.is_dir() && !meta.file_type().is_symlink() => {}
            Ok(_) => return Err(MediaError::CacheIndex),
            Err(e) => return Err(e.into()),
        }
        ensure_no_quota_journal(root)?;
        sync_directory(root)
    }

    /// Run under the exclusive profile lease BEFORE loading configuration or
    /// opening/reconciling the cache. A surviving undo record always wins.
    pub fn recover_profile_quota(root: &Path, config_path: &Path) -> Result<(), MediaError> {
        match fs::symlink_metadata(root) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Ok(meta) if meta.is_dir() && !meta.file_type().is_symlink() => {}
            Ok(_) => return Err(MediaError::CacheIndex),
            Err(e) => return Err(e.into()),
        }
        let path = root.join(QUOTA_JOURNAL);
        match fs::symlink_metadata(&path) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return sync_directory(root),
            Err(e) => return Err(e.into()),
            Ok(_) => {}
        }
        let undo: QuotaUndo = serde_json::from_slice(&read_regular(&path, 5 * 1024 * 1024)?)
            .map_err(|_| MediaError::CacheIndex)?;
        if undo.schema != 1 || undo.old_index.schema != 1 || undo.old_config.len() > 16 * 1024 {
            return Err(MediaError::CacheIndex);
        }
        restore_quota(root, config_path, &undo, &mut |_| Ok(()))
    }
    /// Open one manager per locked profile and share it through `Clone`.
    /// Reconciles local files left by an interrupted publication before use.
    pub fn open(root: impl AsRef<Path>, quota: u64) -> Result<Self, MediaError> {
        if quota == 0 {
            return Err(MediaError::CacheFull);
        }
        fs::create_dir_all(root.as_ref())?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(root.as_ref(), fs::Permissions::from_mode(0o700))?;
        }
        if fs::symlink_metadata(root.as_ref())?
            .file_type()
            .is_symlink()
        {
            return Err(MediaError::CacheIndex);
        }
        let root = root.as_ref().canonicalize()?;
        ensure_no_quota_journal(&root)?;
        sync_directory(&root)?;
        let index_path = root.join("index.json");
        let index = if index_path.exists() {
            if fs::symlink_metadata(&index_path)?.file_type().is_symlink()
                || fs::metadata(&index_path)?.len() > 4 * 1024 * 1024
            {
                return Err(MediaError::CacheIndex);
            }
            let value: Index = serde_json::from_slice(&fs::read(&index_path)?)
                .map_err(|_| MediaError::CacheIndex)?;
            if value.schema != 1 {
                return Err(MediaError::CacheIndex);
            }
            value
        } else {
            Index {
                schema: 1,
                entries: BTreeMap::new(),
            }
        };
        let manager = Self(
            Arc::new(Mutex::new(Inner {
                root,
                quota,
                index,
                quota_recovery_required: false,
                leases: BTreeMap::new(),
                partial_leases: BTreeMap::new(),
            })),
            Arc::new(Mutex::new(BTreeMap::new())),
        );
        manager.reconcile()?;
        Ok(manager)
    }
    pub(crate) fn shared_ranges(
        &self,
        key: &str,
        file: &vault_telegram::RemoteFile,
    ) -> Result<Arc<crate::stream::SharedRanges>, MediaError> {
        let mut state = self.1.lock().map_err(|_| MediaError::CacheIndex)?;
        state.retain(|_, value| value.strong_count() > 0);
        let key = (key.to_owned(), file.file_id, file.size);
        if let Some(ranges) = state.get(&key).and_then(Weak::upgrade) {
            return Ok(ranges);
        }
        let ranges = Arc::new(crate::stream::SharedRanges::new());
        state.insert(key, Arc::downgrade(&ranges));
        Ok(ranges)
    }
    pub fn entries(&self) -> Result<Vec<CacheEntry>, MediaError> {
        let state = self.lock_ready()?;
        Ok(state.index.entries.values().cloned().collect())
    }
    /// Snapshot complete published files without acquiring playback leases or
    /// modifying LRU access timestamps. Integrity is checked on publication,
    /// reconciliation and playback; reject missing/truncated files here too.
    pub fn complete_keys(&self) -> Result<Vec<String>, MediaError> {
        let state = self.lock_ready()?;
        Ok(state
            .index
            .entries
            .values()
            .filter_map(|entry| {
                let metadata = fs::symlink_metadata(cache_path(&state.root, entry.file_id)).ok()?;
                (metadata.is_file() && metadata.len() == entry.size_bytes)
                    .then(|| entry.key.clone())
            })
            .collect())
    }
    pub fn used_bytes(&self) -> Result<u64, MediaError> {
        Ok(self.stats()?.used_bytes)
    }
    /// Plan a quota change without mutating the index or deleting any bytes.
    /// The held lock prevents readers, pins, new leases and downloads from
    /// invalidating the plan while the profile configuration is being saved.
    pub fn prepare_quota(&self, bytes: u64) -> Result<CacheQuotaPlan<'_>, MediaError> {
        if bytes == 0 {
            return Err(MediaError::CacheFull);
        }
        let state = self.lock_ready()?;
        let mut index = state.index.clone();
        let mut used =
            index
                .entries
                .values()
                .try_fold(partial_charge(&state, None)?, |sum, entry| {
                    sum.checked_add(entry.size_bytes)
                        .ok_or(MediaError::CacheIndex)
                })?;
        let mut candidates = index
            .entries
            .values()
            .filter(|entry| !entry.pinned && !state.leases.contains_key(&entry.file_id))
            .map(|entry| (entry.last_access_unix, entry.key.clone()))
            .collect::<Vec<_>>();
        candidates.sort();
        let mut victims = Vec::new();
        for (_, key) in candidates {
            if used <= bytes {
                break;
            }
            if let Some(entry) = index.entries.remove(&key) {
                used = used
                    .checked_sub(entry.size_bytes)
                    .ok_or(MediaError::CacheIndex)?;
                victims.push(entry.file_id);
            }
        }
        if used > bytes {
            return Err(MediaError::CacheFull);
        }
        Ok(CacheQuotaPlan {
            state,
            quota: bytes,
            index,
            victims,
        })
    }
    /// Shrinking evicts only unused, unpinned complete files. For profile
    /// updates use prepare_quota() followed by commit_profile().
    pub fn set_quota(&self, bytes: u64) -> Result<CacheStats, MediaError> {
        let plan = self.prepare_quota(bytes)?;
        let stats = plan.stats()?;
        plan.commit()?;
        Ok(stats)
    }
    pub fn stats(&self) -> Result<CacheStats, MediaError> {
        let state = self.lock_ready()?;
        stats_for(&state, &state.index, state.quota)
    }
}

fn stats_for(state: &Inner, index: &Index, quota: u64) -> Result<CacheStats, MediaError> {
    let mut stats = CacheStats {
        entries: index.entries.len(),
        pinned_entries: 0,
        partial_entries: 0,
        partial_bytes: 0,
        reserved_bytes: 0,
        used_bytes: 0,
        quota_bytes: quota,
    };
    for entry in index.entries.values() {
        stats.used_bytes = stats
            .used_bytes
            .checked_add(entry.size_bytes)
            .ok_or(MediaError::CacheIndex)?;
        stats.pinned_entries += usize::from(entry.pinned);
    }
    for (name, size) in partial_files(&state.root)? {
        stats.partial_entries += 1;
        stats.partial_bytes = stats
            .partial_bytes
            .checked_add(size)
            .ok_or(MediaError::CacheIndex)?;
        let reserved = state
            .partial_leases
            .get(&name)
            .copied()
            .unwrap_or(0)
            .saturating_sub(size);
        stats.reserved_bytes = stats
            .reserved_bytes
            .checked_add(reserved)
            .ok_or(MediaError::CacheIndex)?;
    }
    stats.used_bytes = stats
        .used_bytes
        .checked_add(stats.partial_bytes)
        .ok_or(MediaError::CacheIndex)?;
    Ok(stats)
}

impl CacheManager {
    pub fn prepare_partial_download(
        &self,
        key: &str,
        remote_file_id: i64,
        size_bytes: u64,
        expected_sha256: Option<&str>,
    ) -> Result<PartialDownloadLease, MediaError> {
        if key.is_empty()
            || key.len() > 128
            || remote_file_id <= 0
            || size_bytes == 0
            || size_bytes > MAX_IMPORT_BYTES
            || expected_sha256.is_some_and(|value| !valid_digest(value))
        {
            return Err(MediaError::Range);
        }
        let mut state = self.lock_ready()?;
        let name = hex::encode(Sha256::digest(key.as_bytes()));
        if state.partial_leases.contains_key(&name) {
            return Err(MediaError::CacheBusy);
        }
        reserve_capacity(&mut state, size_bytes, &name, key)?;
        let data_path = state.root.join(format!("partial-{name}.data"));
        let metadata_path = state.root.join(format!("partial-{name}.json"));
        let expected = PartialDownload {
            schema: 1,
            key: key.to_owned(),
            remote_file_id,
            size_bytes,
            expected_sha256: expected_sha256.map(str::to_owned),
        };
        let mut reusable = false;
        if metadata_path.exists() {
            let metadata = fs::symlink_metadata(&metadata_path)?;
            if !metadata.file_type().is_symlink() && metadata.is_file() && metadata.len() <= 4096 {
                let existing =
                    serde_json::from_slice::<PartialDownload>(&fs::read(&metadata_path)?).ok();
                reusable = existing.is_some_and(|value| {
                    value.schema == expected.schema
                        && value.key == expected.key
                        && value.remote_file_id == expected.remote_file_id
                        && value.size_bytes == expected.size_bytes
                        && value.expected_sha256 == expected.expected_sha256
                });
            }
        }
        if !reusable {
            remove_if_regular_or_missing(&metadata_path)?;
            remove_if_regular_or_missing(&data_path)?;
            let encoded = serde_json::to_vec(&expected).map_err(|_| MediaError::CacheIndex)?;
            let mut temp = staging_file(&state.root)?;
            temp.write_all(&encoded)?;
            temp.as_file().sync_all()?;
            temp.persist(&metadata_path)
                .map_err(|error| MediaError::Io(error.error))?;
            #[cfg(unix)]
            File::open(&state.root)?.sync_all()?;
        }
        if !data_path.exists() {
            let mut options = OpenOptions::new();
            options.write(true).create_new(true);
            options.open(&data_path)?.sync_all()?;
        }
        let data_metadata = fs::symlink_metadata(&data_path)?;
        if !data_metadata.is_file() || data_metadata.file_type().is_symlink() {
            return Err(MediaError::CacheIndex);
        }
        let available = data_metadata.len().min(size_bytes);
        let offset = if available == size_bytes {
            available
        } else {
            available / DOWNLOAD_CHUNK_BYTES * DOWNLOAD_CHUNK_BYTES
        };
        let file = OpenOptions::new().write(true).open(&data_path)?;
        file.set_len(offset)?;
        file.sync_data()?;
        state.partial_leases.insert(name.clone(), size_bytes);
        Ok(PartialDownloadLease {
            path: data_path,
            offset,
            key: key.to_owned(),
            name,
            cache: self.clone(),
        })
    }
    pub fn partial_download_progress(&self, key: &str) -> Result<Option<(u64, u64)>, MediaError> {
        if key.is_empty() || key.len() > 128 {
            return Err(MediaError::Range);
        }
        let state = self.lock_ready()?;
        let name = hex::encode(Sha256::digest(key.as_bytes()));
        let data_path = state.root.join(format!("partial-{name}.data"));
        let metadata_path = state.root.join(format!("partial-{name}.json"));
        let metadata = match fs::symlink_metadata(&metadata_path) {
            Ok(value) => value,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(MediaError::Io(error)),
        };
        if !metadata.is_file() || metadata.file_type().is_symlink() || metadata.len() > 4096 {
            return Err(MediaError::CacheIndex);
        }
        let partial: PartialDownload = serde_json::from_slice(&fs::read(metadata_path)?)
            .map_err(|_| MediaError::CacheIndex)?;
        if partial.schema != 1
            || partial.key != key
            || partial.remote_file_id <= 0
            || partial.size_bytes == 0
            || partial
                .expected_sha256
                .as_deref()
                .is_some_and(|value| !valid_digest(value))
        {
            return Err(MediaError::CacheIndex);
        }
        let data_metadata = match fs::symlink_metadata(data_path) {
            Ok(value) => value,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(MediaError::Io(error)),
        };
        if !data_metadata.is_file() || data_metadata.file_type().is_symlink() {
            return Err(MediaError::CacheIndex);
        }
        let available = data_metadata.len().min(partial.size_bytes);
        let complete = if available == partial.size_bytes {
            available
        } else {
            available / DOWNLOAD_CHUNK_BYTES * DOWNLOAD_CHUNK_BYTES
        };
        Ok((complete > 0).then_some((complete, partial.size_bytes)))
    }
    pub fn finish_partial_download(&self, key: &str) -> Result<(), MediaError> {
        if key.is_empty() || key.len() > 128 {
            return Err(MediaError::Range);
        }
        let state = self.lock_ready()?;
        let name = hex::encode(Sha256::digest(key.as_bytes()));
        if state.partial_leases.contains_key(&name) {
            return Err(MediaError::CacheBusy);
        }
        for path in [
            state.root.join(format!("partial-{name}.data")),
            state.root.join(format!("partial-{name}.json")),
        ] {
            remove_if_regular_or_missing(&path)?;
        }
        #[cfg(unix)]
        File::open(&state.root)?.sync_all()?;
        Ok(())
    }
    pub fn insert(
        &self,
        key: String,
        source: &Path,
        expected_sha256: &str,
        pinned: bool,
    ) -> Result<CacheLease, MediaError> {
        self.insert_inner(key, source, expected_sha256, pinned, false)
    }
    fn insert_inner(
        &self,
        key: String,
        source: &Path,
        expected_sha256: &str,
        pinned: bool,
        owns_partial: bool,
    ) -> Result<CacheLease, MediaError> {
        if key.is_empty() || key.len() > 128 || !valid_digest(expected_sha256) {
            return Err(MediaError::CacheIndex);
        }
        let source_meta = fs::symlink_metadata(source)?;
        if !source_meta.is_file() || source_meta.file_type().is_symlink() {
            return Err(MediaError::CacheIndex);
        }
        let size = source_meta.len();
        let mut lock = self.lock_ready()?;
        let partial_name = hex::encode(Sha256::digest(key.as_bytes()));
        if lock.partial_leases.contains_key(&partial_name) && !owns_partial {
            return Err(MediaError::CacheBusy);
        }
        if owns_partial && lock.partial_leases.get(&partial_name) != Some(&size) {
            return Err(MediaError::Range);
        }
        // A replacement/repair must not revoke the user's explicit offline
        // pin. Only pin(key, false) or removal may do that.
        let pinned = pinned
            || lock
                .index
                .entries
                .get(&key)
                .is_some_and(|entry| entry.pinned);
        if let Some(old) = lock.index.entries.get(&key).cloned() {
            let old_path = cache_path(&lock.root, old.file_id);
            if old.sha256 == expected_sha256
                && old.size_bytes == size
                && verify_file(&old_path, size, expected_sha256).is_ok()
            {
                let entry = lock
                    .index
                    .entries
                    .get_mut(&key)
                    .ok_or(MediaError::CacheIndex)?;
                entry.last_access_unix = now();
                entry.pinned |= pinned;
                let result = entry.clone();
                if let Err(error) = persist(&lock) {
                    lock.index.entries.insert(key.clone(), old);
                    return Err(error);
                }
                cleanup_partial_files(&lock.root, &result.key)?;
                lock.leases
                    .entry(result.file_id)
                    .and_modify(|n| *n += 1)
                    .or_insert(1);
                return Ok(CacheLease {
                    path: old_path,
                    entry: result,
                    inner: Arc::downgrade(&self.0),
                });
            }
            if lock.leases.get(&old.file_id).copied().unwrap_or(0) > 0 {
                return Err(MediaError::CacheFull);
            }
        }
        let mut candidate = lock.index.clone();
        candidate.entries.remove(&key);
        let needed = size;
        let mut used = candidate
            .entries
            .values()
            .try_fold(0u64, |sum, entry| sum.checked_add(entry.size_bytes))
            .ok_or(MediaError::CacheIndex)?;
        used = used
            .checked_add(partial_charge(&lock, Some(&partial_name))?)
            .ok_or(MediaError::CacheIndex)?;
        let mut evictions = candidate
            .entries
            .values()
            .filter(|e| !e.pinned && lock.leases.get(&e.file_id).copied().unwrap_or(0) == 0)
            .map(|e| (e.last_access_unix, e.key.clone()))
            .collect::<Vec<_>>();
        evictions.sort();
        let mut evicted = Vec::new();
        let mut candidates = evictions.into_iter();
        while used
            .checked_add(needed)
            .is_none_or(|total| total > lock.quota)
        {
            let Some((_, evict_key)) = candidates.next() else {
                return Err(MediaError::CacheFull);
            };
            if let Some(old) = candidate.entries.remove(&evict_key) {
                used = used.saturating_sub(old.size_bytes);
                evicted.push(old.file_id);
            }
        }
        let id = Uuid::new_v4();
        let destination = cache_path(&lock.root, id);
        if owns_partial {
            verify_file(source, size, expected_sha256)?;
            fs::rename(source, &destination)?;
        } else {
            let mut temp = staging_file(&lock.root)?;
            let mut input = File::open(source)?;
            let mut hasher = Sha256::new();
            let mut buffer = vec![0u8; 256 * 1024];
            let mut written = 0u64;
            loop {
                let count = input.read(&mut buffer)?;
                if count == 0 {
                    break;
                }
                written = written
                    .checked_add(count as u64)
                    .ok_or(MediaError::CacheFull)?;
                if written > size {
                    return Err(MediaError::CacheIndex);
                }
                hasher.update(&buffer[..count]);
                temp.write_all(&buffer[..count])?;
            }
            if written != size || hex::encode(hasher.finalize()) != expected_sha256 {
                return Err(MediaError::CacheIndex);
            }
            temp.as_file().sync_all()?;
            temp.persist(&destination)
                .map_err(|e| MediaError::Io(e.error))?;
        }
        let entry = CacheEntry {
            key: key.clone(),
            file_id: id,
            size_bytes: size,
            sha256: expected_sha256.to_owned(),
            pinned,
            last_access_unix: now(),
        };
        candidate.entries.insert(key, entry.clone());
        let previous = std::mem::replace(&mut lock.index, candidate);
        if let Err(error) = persist(&lock) {
            lock.index = previous;
            if owns_partial {
                fs::rename(&destination, source)?;
            } else {
                let _ = fs::remove_file(destination);
            }
            return Err(error);
        }
        for old in evicted {
            let _ = fs::remove_file(cache_path(&lock.root, old));
        }
        if let Some(old) = previous.entries.get(&entry.key) {
            let _ = fs::remove_file(cache_path(&lock.root, old.file_id));
        }
        cleanup_partial_files(&lock.root, &entry.key)?;
        lock.leases.insert(id, 1);
        Ok(CacheLease {
            path: destination,
            entry,
            inner: Arc::downgrade(&self.0),
        })
    }
    /// Cheap index inspection for optional local UI work. This is not an
    /// integrity check or a lease: callers must acquire before opening media.
    pub fn cached_entry(&self, key: &str) -> Result<Option<CacheEntry>, MediaError> {
        Ok(self.lock_ready()?.index.entries.get(key).cloned())
    }
    pub fn acquire(&self, key: &str) -> Result<Option<CacheLease>, MediaError> {
        self.acquire_inner(key, false)
    }
    /// A missing or invalid local file is a cache miss for online playback.
    /// Retain the index and file so an explicit repair can preserve pin state.
    pub fn acquire_for_playback(&self, key: &str) -> Result<Option<CacheLease>, MediaError> {
        self.acquire_inner(key, true)
    }
    fn acquire_inner(
        &self,
        key: &str,
        tolerate_invalid_file: bool,
    ) -> Result<Option<CacheLease>, MediaError> {
        // Reserve a reader lease before hashing, so a long integrity check
        // neither blocks the cache index nor races managed eviction.
        let mut lease = {
            let mut state = self.lock_ready()?;
            let Some(entry) = state.index.entries.get(key).cloned() else {
                return Ok(None);
            };
            let path = cache_path(&state.root, entry.file_id);
            state
                .leases
                .entry(entry.file_id)
                .and_modify(|n| *n += 1)
                .or_insert(1);
            CacheLease {
                path,
                entry,
                inner: Arc::downgrade(&self.0),
            }
        };
        match verify_file(&lease.path, lease.entry.size_bytes, &lease.entry.sha256) {
            Ok(()) => {}
            Err(MediaError::CacheIndex) if tolerate_invalid_file => return Ok(None),
            Err(MediaError::Io(error))
                if tolerate_invalid_file && error.kind() == std::io::ErrorKind::NotFound =>
            {
                return Ok(None);
            }
            Err(error) => return Err(error),
        }
        let mut state = self.lock_ready()?;
        let partial_name = hex::encode(Sha256::digest(key.as_bytes()));
        if !state.partial_leases.contains_key(&partial_name) {
            cleanup_partial_files(&state.root, key)?;
        }
        let entry = state
            .index
            .entries
            .get_mut(key)
            .ok_or(MediaError::CacheIndex)?;
        entry.last_access_unix = now();
        lease.entry = entry.clone();
        persist(&state)?;
        Ok(Some(lease))
    }
    pub fn pin(&self, key: &str, pinned: bool) -> Result<(), MediaError> {
        let mut state = self.lock_ready()?;
        let entry = state
            .index
            .entries
            .get_mut(key)
            .ok_or(MediaError::CacheIndex)?;
        let previous = std::mem::replace(&mut entry.pinned, pinned);
        if let Err(error) = persist(&state) {
            if let Some(entry) = state.index.entries.get_mut(key) {
                entry.pinned = previous;
            }
            return Err(error);
        }
        Ok(())
    }
    /// Explicitly remove one local copy, including a pinned one. A decoder or
    /// downloader lease always wins over the user's cleanup request.
    pub fn remove_local(&self, key: &str) -> Result<u64, MediaError> {
        let mut state = self.lock_ready()?;
        let partial = hex::encode(Sha256::digest(key.as_bytes()));
        if state.partial_leases.contains_key(&partial) {
            return Err(MediaError::CacheBusy);
        }
        let entry = state.index.entries.get(key).cloned();
        if entry
            .as_ref()
            .is_some_and(|e| state.leases.get(&e.file_id).copied().unwrap_or(0) > 0)
        {
            return Err(MediaError::CacheBusy);
        }
        let previous = state.index.clone();
        state.index.entries.remove(key);
        if let Err(error) = persist(&state) {
            state.index = previous;
            return Err(error);
        }
        let mut bytes = 0;
        if let Some(entry) = entry {
            bytes = entry.size_bytes;
            remove_if_regular_or_missing(&cache_path(&state.root, entry.file_id))?;
        }
        let data = state.root.join(format!("partial-{partial}.data"));
        if let Ok(meta) = fs::symlink_metadata(&data) {
            bytes = bytes.saturating_add(meta.len());
        }
        remove_if_regular_or_missing(&data)?;
        remove_if_regular_or_missing(&state.root.join(format!("partial-{partial}.json")))?;
        Ok(bytes)
    }
    pub fn clear_unpinned(&self) -> Result<u64, MediaError> {
        let mut state = self.lock_ready()?;
        let ids = state
            .index
            .entries
            .values()
            .filter(|e| !e.pinned && state.leases.get(&e.file_id).copied().unwrap_or(0) == 0)
            .map(|e| e.file_id)
            .collect::<Vec<_>>();
        let mut removed = 0u64;
        let previous = state.index.clone();
        state.index.entries.retain(|_, e| {
            if ids.contains(&e.file_id) {
                removed = removed.saturating_add(e.size_bytes);
                false
            } else {
                true
            }
        });
        if let Err(error) = persist(&state) {
            state.index = previous;
            return Err(error);
        }
        for id in ids {
            let _ = fs::remove_file(cache_path(&state.root, id));
        }
        for (name, size) in partial_files(&state.root)? {
            if !state.partial_leases.contains_key(&name) {
                remove_if_regular_or_missing(&state.root.join(format!("partial-{name}.data")))?;
                remove_if_regular_or_missing(&state.root.join(format!("partial-{name}.json")))?;
                removed = removed.checked_add(size).ok_or(MediaError::CacheIndex)?;
            }
        }
        Ok(removed)
    }
    fn reconcile(&self) -> Result<(), MediaError> {
        let mut state = self.lock_ready()?;
        let entries = state.index.entries.values().cloned().collect::<Vec<_>>();
        let mut invalid_unpinned = Vec::new();
        for entry in entries {
            if entry.key.is_empty() || entry.file_id.is_nil() || !valid_digest(&entry.sha256) {
                return Err(MediaError::CacheIndex);
            }
            let path = cache_path(&state.root, entry.file_id);
            let invalid = match fs::symlink_metadata(&path) {
                Ok(metadata) if !metadata.is_file() || metadata.file_type().is_symlink() => {
                    // A linked or non-regular cache object is a structural
                    // error; never follow it or treat it as a repairable miss.
                    return Err(MediaError::CacheIndex);
                }
                Ok(_) => match verify_file(&path, entry.size_bytes, &entry.sha256) {
                    Ok(()) => false,
                    Err(MediaError::CacheIndex) => true,
                    Err(MediaError::Io(error)) if error.kind() == std::io::ErrorKind::NotFound => {
                        true
                    }
                    Err(error) => return Err(error),
                },
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => true,
                Err(error) => return Err(error.into()),
            };
            if invalid && !entry.pinned {
                // Unpinned corrupt/missing media is a cache miss. Publish its
                // removal in the index before deleting a possibly corrupt
                // regular file; a failed index write keeps the old bytes.
                state.index.entries.remove(&entry.key);
                invalid_unpinned.push(entry.file_id);
            }
            // Preserve a pinned entry even when its bytes are gone or corrupt.
            // acquire_for_playback() treats it as a miss, and a verified
            // download can replace it while inheriting the user's pin.
        }
        let known: std::collections::BTreeSet<_> = state
            .index
            .entries
            .values()
            .map(|entry| entry.file_id)
            // Corrupt unpinned files are removed only after their index
            // deletion becomes durable. Keep them out of orphan cleanup.
            .chain(invalid_unpinned.iter().copied())
            .collect();
        for entry in fs::read_dir(&state.root)? {
            let entry = entry?;
            let filename = entry.file_name();
            let Some(filename) = filename.to_str() else {
                continue;
            };
            let orphan = filename
                .strip_suffix(".media")
                .and_then(|id| id.parse::<Uuid>().ok())
                .is_some_and(|id| filename == format!("{id}.media") && !known.contains(&id));
            if orphan || filename.starts_with(".kiyora-cache-") {
                remove_if_regular_or_missing(&entry.path())?;
            }
        }
        for name in partial_files(&state.root)?.keys() {
            if !state.root.join(format!("partial-{name}.data")).exists() {
                remove_if_regular_or_missing(&state.root.join(format!("partial-{name}.json")))?;
            }
        }
        persist(&state)?;
        for id in invalid_unpinned {
            remove_if_regular_or_missing(&cache_path(&state.root, id))?;
        }
        Ok(())
    }
}
/// Only filenames owned by the partial-download format participate. Unknown
/// files are never interpreted as download data or removed by cache clearing.
fn partial_files(root: &Path) -> Result<BTreeMap<String, u64>, MediaError> {
    let mut files = BTreeMap::new();
    for entry in fs::read_dir(root)? {
        let entry = entry?;
        let name = entry.file_name();
        let Some(name) = name.to_str().and_then(|name| name.strip_prefix("partial-")) else {
            continue;
        };
        let Some(digest) = name
            .strip_suffix(".data")
            .or_else(|| name.strip_suffix(".json"))
        else {
            continue;
        };
        if !valid_digest(digest) {
            continue;
        }
        let metadata = fs::symlink_metadata(entry.path())?;
        if !metadata.is_file() || metadata.file_type().is_symlink() {
            return Err(MediaError::CacheIndex);
        }
        let size = files.entry(digest.to_owned()).or_insert(0);
        if name.ends_with(".data") {
            *size = metadata.len();
        }
    }
    Ok(files)
}
fn partial_charge(state: &Inner, excluding: Option<&str>) -> Result<u64, MediaError> {
    partial_files(&state.root)?
        .into_iter()
        .filter(|(name, _)| Some(name.as_str()) != excluding)
        .try_fold(0u64, |sum, (name, bytes)| {
            let reserved = state.partial_leases.get(&name).copied().unwrap_or(0);
            sum.checked_add(bytes.max(reserved))
                .ok_or(MediaError::CacheIndex)
        })
}
/// Reserve the full future download size. Only unpinned, unused complete files
/// are LRU eviction candidates; paused partial downloads remain until cleared.
fn reserve_capacity(
    state: &mut Inner,
    needed: u64,
    partial_name: &str,
    replacement_key: &str,
) -> Result<(), MediaError> {
    let mut used = state.index.entries.values().try_fold(
        partial_charge(state, Some(partial_name))?,
        |sum, entry| {
            sum.checked_add(entry.size_bytes)
                .ok_or(MediaError::CacheIndex)
        },
    )?;
    if let Some(old) = state.index.entries.get(replacement_key) {
        let path = cache_path(&state.root, old.file_id);
        let invalid = match fs::symlink_metadata(&path) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => true,
            Err(error) => return Err(error.into()),
            Ok(meta) if !meta.is_file() || meta.file_type().is_symlink() => {
                return Err(MediaError::CacheIndex);
            }
            Ok(_) => match verify_file(&path, old.size_bytes, &old.sha256) {
                Ok(()) => false,
                Err(MediaError::CacheIndex) => true,
                Err(MediaError::Io(error)) if error.kind() == std::io::ErrorKind::NotFound => true,
                Err(error) => return Err(error),
            },
        };
        if invalid {
            if state.leases.get(&old.file_id).copied().unwrap_or(0) > 0 {
                // The active reader still owns this path. Refuse the repair
                // before fetching network bytes that could never be published.
                return Err(MediaError::CacheBusy);
            }
            // The broken copy has no usable bytes to reserve. Keep its
            // persisted entry and pin intent until verified replacement, but
            // charge only the replacement so a full pinned cache can repair.
            used = used
                .checked_sub(old.size_bytes)
                .ok_or(MediaError::CacheIndex)?;
        }
    }
    let mut candidate = state.index.clone();
    let mut evictions = candidate
        .entries
        .values()
        .filter(|entry| !entry.pinned && !state.leases.contains_key(&entry.file_id))
        .map(|entry| (entry.last_access_unix, entry.key.clone()))
        .collect::<Vec<_>>();
    evictions.sort();
    let mut victims = evictions.into_iter();
    let mut removed = Vec::new();
    while used
        .checked_add(needed)
        .is_none_or(|total| total > state.quota)
    {
        let Some((_, key)) = victims.next() else {
            return Err(MediaError::CacheFull);
        };
        if let Some(entry) = candidate.entries.remove(&key) {
            used = used
                .checked_sub(entry.size_bytes)
                .ok_or(MediaError::CacheIndex)?;
            removed.push(entry.file_id);
        }
    }
    if !removed.is_empty() {
        let previous = std::mem::replace(&mut state.index, candidate);
        if let Err(error) = persist(state) {
            state.index = previous;
            return Err(error);
        }
        for id in removed {
            remove_if_regular_or_missing(&cache_path(&state.root, id))?;
        }
    }
    Ok(())
}
fn cache_path(root: &Path, id: Uuid) -> PathBuf {
    root.join(format!("{id}.media"))
}
fn valid_digest(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|b| b.is_ascii_hexdigit())
}
fn remove_if_regular_or_missing(path: &Path) -> Result<(), MediaError> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.is_file() && !metadata.file_type().is_symlink() => {
            fs::remove_file(path)?;
            Ok(())
        }
        Ok(_) => Err(MediaError::CacheIndex),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(MediaError::Io(error)),
    }
}
fn cleanup_partial_files(root: &Path, key: &str) -> Result<(), MediaError> {
    if key.is_empty() || key.len() > 128 {
        return Err(MediaError::Range);
    }
    let name = hex::encode(Sha256::digest(key.as_bytes()));
    remove_if_regular_or_missing(&root.join(format!("partial-{name}.data")))?;
    remove_if_regular_or_missing(&root.join(format!("partial-{name}.json")))?;
    Ok(())
}
fn now() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}
fn verify_file(path: &Path, size: u64, digest: &str) -> Result<(), MediaError> {
    let meta = fs::symlink_metadata(path)?;
    if !meta.is_file() || meta.file_type().is_symlink() || meta.len() != size {
        return Err(MediaError::CacheIndex);
    }
    let mut file = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buffer = vec![0u8; 256 * 1024];
    loop {
        let n = file.read(&mut buffer)?;
        if n == 0 {
            break;
        }
        hasher.update(&buffer[..n]);
    }
    if hex::encode(hasher.finalize()) != digest {
        return Err(MediaError::CacheIndex);
    }
    Ok(())
}
fn persist(state: &Inner) -> Result<(), MediaError> {
    let path = state.root.join("index.json");
    let bytes = serde_json::to_vec(&state.index).map_err(|_| MediaError::CacheIndex)?;
    let mut temp = staging_file(&state.root)?;
    temp.write_all(&bytes)?;
    temp.as_file().sync_all()?;
    temp.persist(path).map_err(|e| MediaError::Io(e.error))?;
    #[cfg(unix)]
    File::open(&state.root)?.sync_all()?;
    Ok(())
}

fn sync_directory(path: &Path) -> Result<(), MediaError> {
    #[cfg(unix)]
    File::open(path)?.sync_all()?;
    #[cfg(not(unix))]
    let _ = path;
    Ok(())
}

fn ensure_no_quota_journal(root: &Path) -> Result<(), MediaError> {
    match fs::symlink_metadata(root.join(QUOTA_JOURNAL)) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e.into()),
        Ok(_) => Err(MediaError::CacheBusy),
    }
}

fn read_regular(path: &Path, max: u64) -> Result<Vec<u8>, MediaError> {
    let metadata = fs::symlink_metadata(path)?;
    if !metadata.is_file() || metadata.file_type().is_symlink() || metadata.len() > max {
        return Err(MediaError::CacheIndex);
    }
    let mut bytes = Vec::new();
    File::open(path)?.take(max + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > max {
        return Err(MediaError::CacheIndex);
    }
    Ok(bytes)
}

fn write_quota_file(
    path: &Path,
    bytes: &[u8],
    before: QuotaStage,
    after: QuotaStage,
    hook: &mut impl FnMut(QuotaStage) -> Result<(), MediaError>,
) -> Result<(), MediaError> {
    let parent = path.parent().ok_or(MediaError::CacheIndex)?;
    let mut temp = staging_file(parent)?;
    temp.write_all(bytes)?;
    temp.as_file().sync_all()?;
    hook(before)?;
    temp.persist(path).map_err(|e| MediaError::Io(e.error))?;
    hook(after)?;
    sync_directory(parent)
}

fn restore_quota(
    root: &Path,
    config_path: &Path,
    undo: &QuotaUndo,
    hook: &mut impl FnMut(QuotaStage) -> Result<(), MediaError>,
) -> Result<(), MediaError> {
    let old_index = serde_json::to_vec(&undo.old_index).map_err(|_| MediaError::CacheIndex)?;
    write_quota_file(
        config_path,
        &undo.old_config,
        QuotaStage::RollbackConfigBeforeRename,
        QuotaStage::RollbackConfigAfterRename,
        hook,
    )?;
    write_quota_file(
        &root.join("index.json"),
        &old_index,
        QuotaStage::RollbackIndexBeforeRename,
        QuotaStage::RollbackIndexAfterRename,
        hook,
    )?;
    fs::remove_file(root.join(QUOTA_JOURNAL))?;
    sync_directory(root)
}

fn staging_file(root: &Path) -> Result<tempfile::NamedTempFile, std::io::Error> {
    tempfile::Builder::new()
        .prefix(".kiyora-cache-")
        .tempfile_in(root)
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod quota_index_fault_tests {
    use super::*;

    fn quota_fixture() -> (
        tempfile::TempDir,
        PathBuf,
        PathBuf,
        CacheManager,
        Vec<CacheEntry>,
    ) {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("cache");
        let config = dir.path().join("backend.json");
        fs::write(&config, b"old-config").unwrap();
        let cache = CacheManager::open(&root, 160).unwrap();
        for (key, pinned) in [("pinned", true), ("leased", false), ("victim", false)] {
            let source = dir.path().join(format!("{key}.source"));
            let bytes = vec![key.as_bytes()[0]; 40];
            fs::write(&source, &bytes).unwrap();
            drop(
                cache
                    .insert(
                        key.to_owned(),
                        &source,
                        &hex::encode(Sha256::digest(&bytes)),
                        pinned,
                    )
                    .unwrap(),
            );
        }
        let entries = cache.entries().unwrap();
        (dir, root, config, cache, entries)
    }

    fn injected() -> MediaError {
        MediaError::Io(std::io::Error::other("injected quota fault"))
    }

    #[test]
    fn profile_quota_faults_roll_back_both_files_before_returning_error() {
        for failure in [
            QuotaStage::JournalBeforeRename,
            QuotaStage::JournalAfterRename,
            QuotaStage::ConfigBeforeRename,
            QuotaStage::ConfigAfterRename,
            QuotaStage::IndexBeforeRename,
            QuotaStage::IndexAfterRename,
            QuotaStage::BeforeCommit,
        ] {
            let (_dir, root, config, cache, entries) = quota_fixture();
            let lease = cache.acquire("leased").unwrap().unwrap();
            let before = cache.entries().unwrap();
            assert!(matches!(
                cache.prepare_quota(40),
                Err(MediaError::CacheFull)
            ));
            let result = cache.prepare_quota(80).unwrap().commit_profile_with(
                &config,
                b"new-config",
                |stage| {
                    if stage == failure {
                        Err(injected())
                    } else {
                        Ok(())
                    }
                },
            );
            assert!(result.is_err(), "{failure:?}");
            assert_eq!(fs::read(&config).unwrap(), b"old-config");
            assert_eq!(cache.entries().unwrap(), before);
            assert_eq!(cache.stats().unwrap().quota_bytes, 160);
            assert!(!root.join(QUOTA_JOURNAL).exists());
            for entry in &entries {
                assert!(cache_path(&root, entry.file_id).exists());
            }
            drop(lease);
            drop(cache);
            CacheManager::recover_profile_quota(&root, &config).unwrap();
            assert_eq!(
                CacheManager::open(&root, 160).unwrap().entries().unwrap(),
                before
            );
        }
    }

    #[test]
    fn failed_rollback_freezes_live_cache_and_recovery_is_retryable() {
        for failure in [
            QuotaStage::RollbackConfigBeforeRename,
            QuotaStage::RollbackConfigAfterRename,
            QuotaStage::RollbackIndexBeforeRename,
            QuotaStage::RollbackIndexAfterRename,
        ] {
            let (_dir, root, config, cache, entries) = quota_fixture();
            let lease = cache.acquire("leased").unwrap().unwrap();
            let before = cache.entries().unwrap();
            let result = cache.prepare_quota(80).unwrap().commit_profile_with(
                &config,
                b"new-config",
                |stage| {
                    if stage == QuotaStage::IndexAfterRename || stage == failure {
                        Err(injected())
                    } else {
                        Ok(())
                    }
                },
            );
            assert!(result.is_err());
            assert!(root.join(QUOTA_JOURNAL).exists());
            assert!(matches!(
                cache.prepare_quota(40),
                Err(MediaError::CacheBusy)
            ));
            assert!(matches!(cache.clear_unpinned(), Err(MediaError::CacheBusy)));
            assert!(matches!(
                cache.pin("victim", true),
                Err(MediaError::CacheBusy)
            ));
            assert!(matches!(
                CacheManager::ensure_profile_quota_clean(&root),
                Err(MediaError::CacheBusy)
            ));
            assert!(matches!(
                CacheManager::open(&root, 80),
                Err(MediaError::CacheBusy)
            ));
            for entry in &entries {
                assert!(cache_path(&root, entry.file_id).exists());
            }
            drop(lease);
            drop(cache);
            // Simulate a second failed recovery, then retry normally.
            let undo: QuotaUndo =
                serde_json::from_slice(&fs::read(root.join(QUOTA_JOURNAL)).unwrap()).unwrap();
            assert!(
                restore_quota(&root, &config, &undo, &mut |stage| if stage == failure {
                    Err(injected())
                } else {
                    Ok(())
                })
                .is_err()
            );
            assert!(root.join(QUOTA_JOURNAL).exists());
            CacheManager::recover_profile_quota(&root, &config).unwrap();
            assert_eq!(fs::read(&config).unwrap(), b"old-config");
            assert_eq!(
                CacheManager::open(&root, 160).unwrap().entries().unwrap(),
                before
            );
        }
    }

    #[test]
    fn profile_quota_interrupted_at_each_stage_recovers_before_reconcile() {
        for interrupted in [
            QuotaStage::JournalBeforeRename,
            QuotaStage::JournalAfterRename,
            QuotaStage::ConfigBeforeRename,
            QuotaStage::ConfigAfterRename,
            QuotaStage::IndexBeforeRename,
            QuotaStage::IndexAfterRename,
            QuotaStage::BeforeCommit,
            QuotaStage::AfterCommitUnlink,
        ] {
            let (_dir, root, config, cache, entries) = quota_fixture();
            let lease = cache.acquire("leased").unwrap().unwrap();
            let before = cache.entries().unwrap();
            let stopped = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                cache
                    .prepare_quota(80)
                    .unwrap()
                    .commit_profile_with(&config, b"new-config", |stage| {
                        assert_ne!(stage, interrupted, "simulated process interruption");
                        Ok(())
                    })
                    .unwrap();
            }));
            assert!(stopped.is_err());
            // A crash after journal unlink but before deletion leaves an
            // orphan; a crash before unlink leaves the undo record instead.
            for entry in &entries {
                assert!(cache_path(&root, entry.file_id).exists());
            }
            drop(lease);
            drop(cache);
            CacheManager::recover_profile_quota(&root, &config).unwrap();
            if interrupted == QuotaStage::AfterCommitUnlink {
                assert_eq!(fs::read(&config).unwrap(), b"new-config");
                let reopened = CacheManager::open(&root, 80).unwrap();
                assert_eq!(reopened.stats().unwrap().used_bytes, 80);
                assert!(reopened.acquire("pinned").unwrap().is_some());
                assert!(reopened.acquire("leased").unwrap().is_some());
                assert!(reopened.acquire("victim").unwrap().is_none());
            } else {
                assert_eq!(fs::read(&config).unwrap(), b"old-config");
                assert_eq!(
                    CacheManager::open(&root, 160).unwrap().entries().unwrap(),
                    before
                );
            }
        }
    }

    #[test]
    fn uncertain_commit_unlink_preserves_media_and_is_not_reported_as_failure() {
        let (_dir, root, config, cache, entries) = quota_fixture();
        let lease = cache.acquire("leased").unwrap().unwrap();
        cache
            .prepare_quota(80)
            .unwrap()
            .commit_profile_with(&config, b"new-config", |stage| {
                if stage == QuotaStage::AfterCommitUnlink {
                    Err(injected())
                } else {
                    Ok(())
                }
            })
            .unwrap();
        assert_eq!(fs::read(&config).unwrap(), b"new-config");
        assert!(matches!(cache.clear_unpinned(), Err(MediaError::CacheBusy)));
        for entry in &entries {
            assert!(cache_path(&root, entry.file_id).exists());
        }
        drop(lease);
        drop(cache);
        CacheManager::recover_profile_quota(&root, &config).unwrap();
        assert_eq!(
            CacheManager::open(&root, 80)
                .unwrap()
                .stats()
                .unwrap()
                .used_bytes,
            80
        );
    }

    #[test]
    fn error_after_index_rename_is_recognized_as_committed() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("cache");
        let cache = CacheManager::open(&root, 100).unwrap();
        for (key, pinned) in [("pinned", true), ("victim", false)] {
            let source = dir.path().join(format!("{key}.source"));
            let bytes = vec![key.as_bytes()[0]; 40];
            fs::write(&source, &bytes).unwrap();
            let hash = hex::encode(Sha256::digest(&bytes));
            drop(
                cache
                    .insert(key.to_owned(), &source, &hash, pinned)
                    .unwrap(),
            );
        }
        cache
            .prepare_quota(40)
            .unwrap()
            .commit_with(|state| {
                persist(state)?; // atomic rename already completed
                Err(MediaError::Io(std::io::Error::other(
                    "injected directory fsync failure after rename",
                )))
            })
            .unwrap();
        assert_eq!(cache.stats().unwrap().quota_bytes, 40);
        assert!(cache.acquire("pinned").unwrap().is_some());
        assert!(cache.acquire("victim").unwrap().is_none());
        drop(cache);
        let reopened = CacheManager::open(&root, 40).unwrap();
        assert_eq!(reopened.stats().unwrap().used_bytes, 40);
    }
}
