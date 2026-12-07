//! Local queries remain usable while the single writer performs network work.
use crate::SyncError;
use std::{
    path::PathBuf,
    sync::{Arc, Mutex},
};
use uuid::Uuid;
use vault_db::{Binding, Command, Database, DbError};
use vault_domain::{Playlist, State, Track};

#[derive(Clone)]
pub struct ProjectionReader {
    pub(crate) db: Arc<Mutex<Database>>,
    pub(crate) binding: Binding,
    pub(crate) readers: Option<Arc<ReadPool>>,
}

/// A bounded number of independent SQLite read connections. The short mutex
/// guards only the idle connection stack; no SQL is run while holding it.
pub(crate) struct ReadPool {
    path: PathBuf,
    binding: Binding,
    idle: Mutex<Vec<Database>>,
    slots: Arc<tokio::sync::Semaphore>,
}

impl ReadPool {
    fn new(path: PathBuf, binding: Binding) -> Self {
        Self {
            path,
            binding,
            idle: Mutex::new(Vec::with_capacity(4)),
            slots: Arc::new(tokio::sync::Semaphore::new(4)),
        }
    }
}
impl ProjectionReader {
    pub async fn filtered_library_ids(
        &self,
        query: Option<String>,
        cached_keys: Option<Vec<String>>,
        sort: vault_db::TrackSort,
    ) -> Result<Vec<Uuid>, SyncError> {
        self.read(move |db| db.filtered_library_ids(query.as_deref(), cached_keys.as_deref(), sort))
            .await
    }

    pub async fn catalog_track_ids(
        &self,
        album: Option<String>,
        artist: String,
    ) -> Result<Vec<Uuid>, SyncError> {
        self.read(move |db| db.catalog_track_ids(album.as_deref(), &artist))
            .await
    }

    pub async fn favorite_track_ids(&self, set_name: String) -> Result<Vec<Uuid>, SyncError> {
        self.read(move |db| db.favorite_track_ids(&set_name)).await
    }

    pub async fn favorite_membership(
        &self,
        set_name: String,
        track_ids: Vec<Uuid>,
    ) -> Result<Vec<bool>, SyncError> {
        self.read(move |db| db.favorite_membership(&set_name, &track_ids))
            .await
    }

    pub async fn tracks_by_ids(
        &self,
        ids: Vec<Uuid>,
    ) -> Result<Vec<Option<vault_domain::Track>>, SyncError> {
        self.read(move |db| db.tracks_by_ids(&ids)).await
    }
    pub async fn track(&self, id: Uuid) -> Result<Option<Track>, SyncError> {
        self.read(move |db| db.track(id)).await
    }

    /// Validate all queue references in one indexed SQLite query without
    /// loading the library projection or allocating a Track per match.
    pub async fn existing_track_ids(
        &self,
        ids: Vec<Uuid>,
    ) -> Result<std::collections::BTreeSet<Uuid>, SyncError> {
        self.read(move |db| db.existing_track_ids(&ids)).await
    }

    pub async fn listening_history(&self) -> Result<Vec<vault_db::ListeningEntry>, SyncError> {
        crate::intelligence::repair_pending(self).await?;
        self.read(Database::listening_history).await
    }
    /// Persist a qualified listening occurrence under its unique playback ID,
    /// then update the legacy aggregate. No shared library events are mutated.
    pub async fn record_completed_play(
        &self,
        track: Uuid,
        playback: Uuid,
        at_ms: u64,
    ) -> Result<(), SyncError> {
        let db = self.db.clone();
        tokio::task::spawn_blocking(move || {
            let mut db = db.lock().map_err(|_| SyncError::Worker)?;
            crate::intelligence::record(&mut db, track, playback, at_ms)
                .map_err(SyncError::Database)
        })
        .await
        .map_err(|_| SyncError::Worker)?
    }
    pub fn new(database: Database) -> Self {
        let binding = database.binding();
        let readers = database
            .path()
            .map(|path| Arc::new(ReadPool::new(path, binding)));
        Self {
            binding,
            db: Arc::new(Mutex::new(database)),
            readers,
        }
    }
    pub fn binding(&self) -> Binding {
        self.binding
    }
    pub(crate) async fn read<R: Send + 'static>(
        &self,
        f: impl FnOnce(&Database) -> Result<R, DbError> + Send + 'static,
    ) -> Result<R, SyncError> {
        if let Some(pool) = &self.readers {
            let pool = pool.clone();
            let permit = pool
                .slots
                .clone()
                .acquire_owned()
                .await
                .map_err(|_| SyncError::Worker)?;
            return tokio::task::spawn_blocking(move || {
                let connection = pool.idle.lock().map_err(|_| SyncError::Worker)?.pop();
                let connection = match connection {
                    Some(db) => db,
                    None => Database::open_reader(&pool.path, pool.binding)
                        .map_err(SyncError::Database)?,
                };
                let result = f(&connection).map_err(SyncError::Database);
                pool.idle
                    .lock()
                    .map_err(|_| SyncError::Worker)?
                    .push(connection);
                drop(permit);
                result
            })
            .await
            .map_err(|_| SyncError::Worker)?;
        }
        // In-memory SQLite cannot open an independent connection to the same
        // database. Keep the existing serialized semantics for test fixtures.
        let db = self.db.clone();
        tokio::task::spawn_blocking(move || {
            let db = db.lock().map_err(|_| SyncError::Worker)?;
            f(&db).map_err(SyncError::Database)
        })
        .await
        .map_err(|_| SyncError::Worker)?
    }
    pub async fn state(&self) -> Result<State, SyncError> {
        self.read(Database::state).await
    }
    /// State and cursor must come from the same WAL read transaction even if
    /// a remote replay commits while the snapshot is being read.
    pub async fn snapshot(&self) -> Result<(State, String), SyncError> {
        self.read(|db| {
            let (state, cursor) = db.snapshot_with_cursor()?;
            Ok((state, cursor.to_string()))
        })
        .await
    }
    pub async fn diagnostics(&self) -> Result<vault_db::ProjectionDiagnostics, SyncError> {
        self.read(Database::diagnostics).await
    }
    pub async fn has_pending_gc(&self) -> Result<bool, SyncError> {
        self.read(Database::has_pending_gc).await
    }
    pub async fn playlist_revisions(
        &self,
    ) -> Result<std::collections::BTreeMap<Uuid, String>, SyncError> {
        self.read(Database::playlist_revisions).await
    }
    pub async fn command_revisions(&self) -> Result<Vec<Command>, SyncError> {
        self.read(Database::command_revisions).await
    }
    pub async fn cursor(&self) -> Result<i64, SyncError> {
        self.read(Database::cursor).await
    }
    pub async fn command(&self, op: Uuid) -> Result<Option<Command>, SyncError> {
        self.read(move |db| db.command(op)).await
    }
    pub async fn enqueue_favorite(
        &self,
        op_id: Uuid,
        track_id: Uuid,
        action: vault_domain::Action,
        device_id: String,
    ) -> Result<Command, SyncError> {
        let db = self.db.clone();
        tokio::task::spawn_blocking(move || {
            let mut db = db.lock().map_err(|_| SyncError::Worker)?;
            db.enqueue_favorite(op_id, track_id, action, device_id)
                .map_err(SyncError::Database)
        })
        .await
        .map_err(|_| SyncError::Worker)?
    }
    pub async fn enqueue_local_edit(
        &self,
        op_id: Uuid,
        entity_id: Uuid,
        action: vault_domain::Action,
        device_id: String,
    ) -> Result<Command, SyncError> {
        let db = self.db.clone();
        tokio::task::spawn_blocking(move || {
            db.lock()
                .map_err(|_| SyncError::Worker)?
                .enqueue_local_edit(op_id, entity_id, action, device_id)
                .map_err(SyncError::Database)
        })
        .await
        .map_err(|_| SyncError::Worker)?
    }
    pub async fn pending_local_edits(&self) -> Result<Vec<Command>, SyncError> {
        self.read(Database::pending_local_edits).await
    }
    pub async fn has_applied_operation(&self, op: Uuid) -> Result<bool, SyncError> {
        self.read(move |db| db.has_applied_operation(op)).await
    }
    pub async fn local_settings(
        &self,
        prefix: String,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<(String, String)>, SyncError> {
        self.read(move |db| db.local_settings(&prefix, offset, limit))
            .await
    }
    pub async fn playlist_detail(
        &self,
        id: Uuid,
        offset: u32,
        limit: u32,
    ) -> Result<Option<vault_db::PlaylistDetail>, SyncError> {
        self.read(move |db| db.playlist_detail(id, offset, limit))
            .await
    }
    pub async fn playlist_track_ids(&self, id: Uuid) -> Result<Option<Vec<Uuid>>, SyncError> {
        self.read(move |db| db.playlist_track_ids(id)).await
    }
    pub async fn shared_settings(&self) -> Result<vault_domain::SharedSettings, SyncError> {
        self.read(Database::shared_settings).await
    }
    pub async fn playlist_search(
        &self,
        id: Uuid,
        query: String,
        offset: u32,
        limit: u32,
    ) -> Result<Option<vault_db::PlaylistDetail>, SyncError> {
        self.read(move |db| db.playlist_search(id, &query, offset, limit))
            .await
    }
    pub async fn favorite_sets(&self, offset: u32, limit: u32) -> Result<Vec<String>, SyncError> {
        self.read(move |db| db.favorite_sets(offset, limit)).await
    }
    pub async fn favorites(
        &self,
        set_name: String,
        offset: u32,
        limit: u32,
    ) -> Result<vault_db::TrackPage, SyncError> {
        self.read(move |db| db.favorites(&set_name, offset, limit))
            .await
    }
    pub async fn albums(
        &self,
        query: String,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<vault_db::AlbumSummary>, SyncError> {
        self.read(move |db| db.albums(&query, offset, limit)).await
    }
    pub async fn catalog_tracks(
        &self,
        album: Option<String>,
        artist: String,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<Track>, SyncError> {
        self.read(move |db| db.catalog_tracks(album.as_deref(), &artist, offset, limit))
            .await
    }
    pub async fn artists(
        &self,
        query: String,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<vault_db::ArtistSummary>, SyncError> {
        self.read(move |db| db.artists(&query, offset, limit)).await
    }
    pub async fn library(
        &self,
        query: Option<String>,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<Track>, SyncError> {
        self.read(move |db| db.library(query.as_deref(), offset, limit))
            .await
    }
    pub async fn filtered_library(
        &self,
        query: Option<String>,
        cached_keys: Option<Vec<String>>,
        sort: vault_db::TrackSort,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<Track>, SyncError> {
        self.read(move |db| {
            db.filtered_library(
                query.as_deref(),
                cached_keys.as_deref(),
                sort,
                offset,
                limit,
            )
        })
        .await
    }
    pub async fn playlists(
        &self,
        query: Option<String>,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<Playlist>, SyncError> {
        self.read(move |db| db.playlists(query.as_deref(), offset, limit))
            .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use vault_domain::{ChatId, UserId};

    #[tokio::test]
    #[expect(
        clippy::expect_used,
        reason = "fixture and synchronization failures should fail this regression with context"
    )]
    async fn independent_reader_does_not_wait_on_the_writer_mutex() {
        let path = tempfile::tempdir().expect("temporary database directory");
        let binding = Binding {
            vault_id: Uuid::new_v4(),
            chat_id: ChatId::new(-100).expect("valid chat ID"),
            owner_id: UserId::new(42).expect("valid owner ID"),
        };
        let reader = ProjectionReader::new(
            Database::open(path.path().join("vault.sqlite"), binding)
                .expect("open fixture database"),
        );
        let db = reader.db.clone();
        let (locked_tx, locked_rx) = tokio::sync::oneshot::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
        let writer = std::thread::spawn(move || {
            let _guard = db.lock().expect("writer mutex");
            locked_tx.send(()).expect("announce writer lock");
            // Dropping the sender also releases the writer on test failure.
            let _ = release_rx.recv();
        });
        locked_rx.await.expect("writer acquired lock");
        // This would block indefinitely if an interactive read held the same
        // mutex as the network replay writer.
        let result = tokio::time::timeout(std::time::Duration::from_secs(2), reader.cursor()).await;
        drop(release_tx);
        writer.join().expect("writer thread completes");
        let cursor = result
            .expect("independent reader must not wait for writer")
            .expect("read cursor");
        assert_eq!(cursor, 0);
    }
}
