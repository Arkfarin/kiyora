//! Profile-local, user-authored lyrics, independent of Telegram projection and
//! disposable provider caches. The file is stored under the profile lease.
use rusqlite::{Connection, OpenFlags, OptionalExtension, TransactionBehavior, params};
use std::{fs, path::Path, time::Duration};
use uuid::Uuid;

use crate::DbError;

const MAX_TEXT_BYTES: usize = 128 * 1024;
const MAX_METADATA_BYTES: usize = 2048;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UserLyrics {
    pub track_id: Uuid,
    pub format: String,
    pub text: String,
    pub source: String,
    pub fetched_at_ms: i64,
    pub offset_ms: i32,
    pub source_url: Option<String>,
    pub attribution: Option<String>,
    pub license: Option<String>,
}

impl UserLyrics {
    pub fn validate(&self) -> Result<(), DbError> {
        if self.track_id.is_nil()
            || !matches!(self.format.as_str(), "plain" | "lrc")
            || self.text.len() > MAX_TEXT_BYTES
            || self.source.len() > MAX_METADATA_BYTES
            || !(-15_000..=15_000).contains(&self.offset_ms)
            || self
                .source_url
                .as_ref()
                .is_some_and(|s| s.len() > MAX_METADATA_BYTES)
            || self
                .attribution
                .as_ref()
                .is_some_and(|s| s.len() > MAX_METADATA_BYTES)
            || self
                .license
                .as_ref()
                .is_some_and(|s| s.len() > MAX_METADATA_BYTES)
        {
            return Err(DbError::InvalidUserLyrics);
        }
        Ok(())
    }
}

/// Not the vault projection database: this SQLite file exists for a profile
/// even before a Telegram vault is attached, and is never rebuilt by sync.
pub struct UserLyricsStore {
    connection: Connection,
}

impl UserLyricsStore {
    pub fn open(path: impl AsRef<Path>) -> Result<Self, DbError> {
        let path = path.as_ref();
        // The caller provides a path within the current ProfileLease.
        // A symlink at the leaf must never redirect our writes elsewhere.
        match fs::symlink_metadata(path) {
            Ok(metadata) if !metadata.file_type().is_file() => {
                return Err(DbError::InvalidUserLyrics);
            }
            Ok(_) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => return Err(DbError::InvalidUserLyrics),
        }
        let connection = Connection::open_with_flags(
            path,
            OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_CREATE,
        )?;
        connection.busy_timeout(Duration::from_secs(5))?;
        connection.execute_batch(
            "PRAGMA synchronous=FULL;
             PRAGMA journal_mode=DELETE;
             CREATE TABLE IF NOT EXISTS user_lyrics (
                 track_id TEXT PRIMARY KEY NOT NULL,
                 format TEXT NOT NULL CHECK(format IN ('plain','lrc')),
                 text TEXT NOT NULL,
                 source TEXT NOT NULL,
                 fetched_at_ms INTEGER NOT NULL,
                 offset_ms INTEGER NOT NULL CHECK(offset_ms BETWEEN -15000 AND 15000),
                 source_url TEXT,
                 attribution TEXT,
                 license TEXT,
                 deleted INTEGER NOT NULL DEFAULT 0 CHECK(deleted IN (0,1))
             );",
        )?;
        Ok(Self { connection })
    }

    pub fn read(&self, track_id: Uuid) -> Result<Option<UserLyrics>, DbError> {
        if track_id.is_nil() {
            return Err(DbError::InvalidUserLyrics);
        }
        let value = self
            .connection
            .query_row(
                "SELECT format,text,source,fetched_at_ms,offset_ms,source_url,attribution,license
                   FROM user_lyrics WHERE track_id=?1 AND deleted=0",
                [track_id.to_string()],
                |r| {
                    Ok(UserLyrics {
                        track_id,
                        format: r.get(0)?,
                        text: r.get(1)?,
                        source: r.get(2)?,
                        fetched_at_ms: r.get(3)?,
                        offset_ms: r.get(4)?,
                        source_url: r.get(5)?,
                        attribution: r.get(6)?,
                        license: r.get(7)?,
                    })
                },
            )
            .optional()?;
        if let Some(value) = &value {
            value.validate()?;
        }
        Ok(value)
    }

    pub fn put(&mut self, lyrics: &UserLyrics) -> Result<(), DbError> {
        lyrics.validate()?;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        insert(&tx, lyrics, false)?;
        tx.commit()?;
        Ok(())
    }

    /// Replay after interrupted JSON migration must never overwrite a newer
    /// in-app edit. All entries commit together, or none are visible.
    pub fn import_legacy(&mut self, entries: &[UserLyrics]) -> Result<(), DbError> {
        for value in entries {
            value.validate()?;
        }
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        for lyrics in entries {
            insert(&tx, lyrics, true)?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn remove(&mut self, track_id: Uuid) -> Result<(), DbError> {
        if track_id.is_nil() {
            return Err(DbError::InvalidUserLyrics);
        }
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        // Keep a compact tombstone so an interrupted JSON migration cannot
        // re-import an explicitly restored/deleted manual text on next start.
        // Clear the old text and provenance immediately on explicit removal.
        tx.execute(
            "INSERT INTO user_lyrics
             (track_id,format,text,source,fetched_at_ms,offset_ms,deleted)
             VALUES (?1,'plain','','',0,0,1)
             ON CONFLICT(track_id) DO UPDATE SET
               format='plain',text='',source='',fetched_at_ms=0,
               offset_ms=0,source_url=NULL,attribution=NULL,license=NULL,deleted=1",
            [track_id.to_string()],
        )?;
        tx.commit()?;
        Ok(())
    }
}

fn insert(
    tx: &rusqlite::Transaction<'_>,
    lyrics: &UserLyrics,
    ignore: bool,
) -> Result<(), DbError> {
    let insert = if ignore {
        "INSERT OR IGNORE INTO user_lyrics
         (track_id,format,text,source,fetched_at_ms,offset_ms,source_url,attribution,license)
         VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9)"
    } else {
        "INSERT INTO user_lyrics
         (track_id,format,text,source,fetched_at_ms,offset_ms,source_url,attribution,license)
         VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9)
         ON CONFLICT(track_id) DO UPDATE SET
           format=excluded.format,text=excluded.text,source=excluded.source,
           fetched_at_ms=excluded.fetched_at_ms,offset_ms=excluded.offset_ms,
           source_url=excluded.source_url,attribution=excluded.attribution,
           license=excluded.license,deleted=0"
    };
    tx.execute(
        insert,
        params![
            lyrics.track_id.to_string(),
            lyrics.format,
            lyrics.text,
            lyrics.source,
            lyrics.fetched_at_ms,
            lyrics.offset_ms,
            lyrics.source_url,
            lyrics.attribution,
            lyrics.license
        ],
    )?;
    Ok(())
}
