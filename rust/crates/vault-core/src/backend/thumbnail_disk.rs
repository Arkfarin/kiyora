//! Profile-scoped, bounded on-disk UI cover variants. All functions are
//! synchronous and must be called from a blocking worker, never the UI/audio
//! or Tokio reactor threads.
use super::*;
use std::{
    collections::{BTreeMap, HashMap},
    io::Write,
    path::{Path, PathBuf},
    sync::{Mutex, OnceLock},
};

const MAX_BYTES: u64 = 256 * 1024 * 1024;
const MAX_ENTRIES: usize = 20_000;
const MAX_FILE_BYTES: u64 = 4 * 1024 * 1024;
static INDEX: OnceLock<Mutex<HashMap<PathBuf, DiskIndex>>> = OnceLock::new();

#[derive(Default)]
struct DiskIndex {
    usage: u64,
    sequence: u64,
    files: HashMap<PathBuf, (u64, u64)>,
    order: BTreeMap<u64, PathBuf>,
}

impl DiskIndex {
    fn new(root: &Path) -> Result<Self, ApiError> {
        let mut found = Vec::new();
        for size in [64, 128, 256, 512, 1024] {
            let folder = root.join(size.to_string());
            if !checked_dir(&folder, false)? {
                continue;
            }
            for entry in std::fs::read_dir(folder)? {
                let entry = entry?;
                let metadata = std::fs::symlink_metadata(entry.path())?;
                if !metadata.is_file() || metadata.is_symlink() || metadata.len() > MAX_FILE_BYTES {
                    continue;
                }
                let filename = entry.file_name();
                let name = filename.to_string_lossy();
                if !valid_cache_name(&name) {
                    continue;
                }
                found.push((
                    metadata
                        .modified()
                        .unwrap_or(std::time::SystemTime::UNIX_EPOCH),
                    entry.path(),
                    metadata.len(),
                ));
            }
        }
        found.sort_unstable_by_key(|a| a.0);
        let mut index = Self::default();
        for (_, path, size) in found {
            index.touch(path, size);
        }
        index.prune()?;
        Ok(index)
    }

    fn touch(&mut self, path: PathBuf, size: u64) {
        if let Some((old_size, old_sequence)) = self.files.remove(&path) {
            self.usage = self.usage.saturating_sub(old_size);
            self.order.remove(&old_sequence);
        }
        self.sequence += 1;
        self.usage += size;
        self.files.insert(path.clone(), (size, self.sequence));
        self.order.insert(self.sequence, path);
    }

    fn prune(&mut self) -> Result<(), ApiError> {
        while self.usage > MAX_BYTES || self.files.len() > MAX_ENTRIES {
            let Some((&sequence, path)) = self.order.first_key_value() else {
                break;
            };
            let path = path.clone();
            self.order.remove(&sequence);
            if let Some((bytes, _)) = self.files.remove(&path) {
                self.usage = self.usage.saturating_sub(bytes);
            }
            match std::fs::remove_file(&path) {
                Ok(()) => {}
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                Err(error) => return Err(ApiError::from(error)),
            }
        }
        Ok(())
    }
}

fn index_touch(root: &Path, path: &Path, size: u64) -> Result<(), ApiError> {
    let index = INDEX.get_or_init(|| Mutex::new(HashMap::new()));
    let mut guard = index
        .lock()
        .map_err(|_| ApiError::new(ErrorCode::Internal))?;
    if !guard.contains_key(root) {
        guard.insert(root.to_path_buf(), DiskIndex::new(root)?);
    }
    let state = guard
        .get_mut(root)
        .ok_or_else(|| ApiError::new(ErrorCode::Internal))?;
    state.touch(path.to_path_buf(), size);
    state.prune()
}

fn checked_dir(path: &Path, create: bool) -> Result<bool, ApiError> {
    match std::fs::symlink_metadata(path) {
        Ok(metadata) => {
            if metadata.is_symlink() || !metadata.is_dir() {
                return Err(ApiError::new(ErrorCode::Integrity));
            }
            Ok(true)
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            if !create {
                return Ok(false);
            }
            match std::fs::create_dir(path) {
                Ok(()) => {}
                Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(error) => return Err(ApiError::from(error)),
            }
            checked_dir(path, false)
        }
        Err(error) => Err(ApiError::from(error)),
    }
}

fn valid_cache_name(name: &str) -> bool {
    let digest = name
        .strip_suffix(".png")
        .or_else(|| name.strip_suffix(".jpg"));
    digest.is_some_and(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()))
}

fn ensure_dirs(root: &Path, side: u32, create: bool) -> Result<bool, ApiError> {
    let parent = root
        .parent()
        .ok_or_else(|| ApiError::new(ErrorCode::Integrity))?;
    if !checked_dir(parent, create)? {
        return Ok(false);
    }
    if !checked_dir(root, create)? {
        return Ok(false);
    }
    checked_dir(&root.join(side.to_string()), create)
}

pub(super) fn cached(
    root: &Path,
    digest: &str,
    side: u32,
) -> Result<Option<(PathBuf, String)>, ApiError> {
    if digest.len() != 64 || !digest.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(ApiError::new(ErrorCode::Integrity));
    }
    if ![64, 128, 256, 512, 1024].contains(&side) {
        return Err(ApiError::new(ErrorCode::InvalidInput));
    }
    if !ensure_dirs(root, side, false)? {
        return Ok(None);
    }
    for (extension, mime) in [("png", "image/png"), ("jpg", "image/jpeg")] {
        let path = root
            .join(side.to_string())
            .join(format!("{digest}.{extension}"));
        match std::fs::symlink_metadata(&path) {
            Ok(metadata) => {
                if !metadata.is_file()
                    || metadata.is_symlink()
                    || metadata.len() == 0
                    || metadata.len() > MAX_FILE_BYTES
                {
                    return Err(ApiError::new(ErrorCode::Integrity));
                }
                index_touch(root, &path, metadata.len())?;
                return Ok(Some((path, mime.to_string())));
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(ApiError::from(error)),
        }
    }
    Ok(None)
}

pub(super) fn store(
    root: &Path,
    digest: &str,
    side: u32,
    bytes: &[u8],
    mime: &str,
) -> Result<PathBuf, ApiError> {
    if !valid_cache_name(&format!("{digest}.png"))
        || ![64, 128, 256, 512, 1024].contains(&side)
        || bytes.is_empty()
        || bytes.len() as u64 > MAX_FILE_BYTES
    {
        return Err(ApiError::new(ErrorCode::InvalidInput));
    }
    let extension = match mime {
        "image/png" => "png",
        "image/jpeg" => "jpg",
        _ => return Err(ApiError::new(ErrorCode::InvalidInput)),
    };
    ensure_dirs(root, side, true)?;
    let directory = root.join(side.to_string());
    let destination = directory.join(format!("{digest}.{extension}"));
    let mut temp = tempfile::NamedTempFile::new_in(&directory)?;
    temp.write_all(bytes)?;
    temp.as_file().sync_all()?;
    temp.persist(&destination)
        .map_err(|e| ApiError::from(e.error))?;
    #[cfg(unix)]
    std::fs::File::open(&directory)?.sync_all()?;
    index_touch(root, &destination, bytes.len() as u64)?;
    Ok(destination)
}

#[cfg(test)]
#[allow(
    clippy::unwrap_used,
    reason = "filesystem fixture and expected-result assertions must fail immediately"
)]
mod tests {
    use super::*;
    #[test]
    fn cache_paths_are_profile_local_and_digest_scoped() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("artwork-thumbnails").join("v1");
        let digest = "a".repeat(64);
        assert!(cached(&root, &digest, 128).unwrap().is_none());
        let path = store(&root, &digest, 128, b"synthetic", "image/png").unwrap();
        assert_eq!(cached(&root, &digest, 128).unwrap().unwrap().0, path);
        assert!(cached(&root, &digest, 256).unwrap().is_none());
        assert!(cached(&root, &"b".repeat(64), 128).unwrap().is_none());
        assert!(cached(&root, "../bad", 128).is_err());
    }
    #[cfg(unix)]
    #[test]
    fn rejects_linked_thumbnail_directories() {
        let temp = tempfile::tempdir().unwrap();
        let link = temp.path().join("artwork-thumbnails");
        std::os::unix::fs::symlink(temp.path(), &link).unwrap();
        let root = link.join("v1");
        assert!(store(&root, &"a".repeat(64), 128, b"synthetic", "image/png").is_err());
    }
}
