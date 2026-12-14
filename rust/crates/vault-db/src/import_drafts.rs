//! Recovery of local import intents. One SQLite file per local profile,
//! additionally bound to one immutable vault ID. Nothing here is synced to
//! Telegram or derived from the disposable projection database.
use base64::{Engine as _, engine::general_purpose::STANDARD};
use rusqlite::{
    Connection, OpenFlags, OptionalExtension, Transaction, TransactionBehavior, params,
};
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};
use std::{collections::BTreeSet, fs, path::Path, time::Duration};
use uuid::Uuid;

use crate::DbError;

const SCHEMA_VERSION: u32 = 1;
const MAX_BATCH: usize = 2_000;
const MAX_JSON_BYTES: usize = 1024 * 1024;
const MAX_COVER_BYTES: usize = 12 * 1024 * 1024;
const MAX_ROW_BYTES: usize = MAX_JSON_BYTES + 2 * (MAX_COVER_BYTES * 4 / 3 + 8);

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ImportDraftRow {
    pub draft_id: Uuid,
    pub json: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ImportDraftCover {
    pub digest: String,
    pub bytes: Vec<u8>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ImportDraftStats {
    pub draft_count: u64,
    pub artwork_count: u64,
    pub artwork_bytes: u64,
}

/// Profile root is selected by Backend::import_drafts_io's session lease,
/// then the vault binding is checked before any SQLite write.
pub struct ImportDraftDb {
    connection: Connection,
    vault_id: Uuid,
}

impl ImportDraftDb {
    pub fn open(path: impl AsRef<Path>, vault_id: Uuid) -> Result<Self, DbError> {
        if vault_id.is_nil() {
            return Err(DbError::Binding);
        }
        let path = path.as_ref();
        match fs::symlink_metadata(path) {
            Ok(meta) if !meta.file_type().is_file() => return Err(DbError::Binding),
            Ok(_) => {}
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => return Err(DbError::Binding),
        }
        let connection = Connection::open_with_flags(
            path,
            OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_CREATE,
        )?;
        connection.busy_timeout(Duration::from_secs(5))?;
        connection.execute_batch(
            "PRAGMA foreign_keys=ON;
             PRAGMA synchronous=FULL;
             PRAGMA journal_mode=DELETE;",
        )?;
        let version: u32 = connection.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        if version > SCHEMA_VERSION {
            return Err(DbError::Schema);
        }
        if version == 0 {
            // All table creation and schema versioning commit together.
            connection.execute_batch(
                "BEGIN IMMEDIATE;
                 CREATE TABLE vault_binding(
                    vault_id TEXT PRIMARY KEY NOT NULL
                 );
                 CREATE TABLE covers(
                    digest TEXT PRIMARY KEY NOT NULL,
                    bytes BLOB NOT NULL
                 );
                 CREATE TABLE drafts(
                    draft_id TEXT NOT NULL,
                    vault_id TEXT NOT NULL REFERENCES vault_binding(vault_id),
                    payload_json TEXT NOT NULL,
                    editor_cover TEXT REFERENCES covers(digest),
                    request_cover TEXT REFERENCES covers(digest),
                    PRIMARY KEY(vault_id,draft_id)
                 );
                 CREATE INDEX draft_vault_index ON drafts(vault_id,draft_id);
                 CREATE INDEX draft_editor_cover_index ON drafts(editor_cover);
                 CREATE INDEX draft_request_cover_index ON drafts(request_cover);
                 CREATE TABLE deleted_drafts(
                    draft_id TEXT NOT NULL,
                    vault_id TEXT NOT NULL REFERENCES vault_binding(vault_id),
                    PRIMARY KEY(vault_id,draft_id)
                 );
                 PRAGMA user_version=1;
                 COMMIT;",
            )?;
        }
        connection.execute(
            "INSERT OR IGNORE INTO vault_binding(vault_id) VALUES (?1)",
            [vault_id.to_string()],
        )?;
        Ok(Self {
            connection,
            vault_id,
        })
    }

    pub fn list(&self) -> Result<Vec<ImportDraftRow>, DbError> {
        self.list_inner(true)
    }

    /// Return SHA256 references instead of repeatedly returning 8 MiB covers
    /// embedded in each JSON record across the FFI boundary.
    pub fn list_refs(&self) -> Result<Vec<ImportDraftRow>, DbError> {
        self.list_inner(false)
    }

    fn list_inner(&self, inline_covers: bool) -> Result<Vec<ImportDraftRow>, DbError> {
        let mut statement = self.connection.prepare(
            "SELECT draft_id,payload_json,editor_cover,request_cover
             FROM drafts WHERE vault_id=?1 ORDER BY rowid",
        )?;
        let iter = statement.query_map([self.vault_id.to_string()], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, Option<String>>(2)?,
                row.get::<_, Option<String>>(3)?,
            ))
        })?;
        let mut result = Vec::new();
        for row in iter {
            let (id, text, editor, request_digest) = row?;
            let mut payload: Value = serde_json::from_str(&text)?;
            let object = payload.as_object_mut().ok_or(DbError::Schema)?;
            if inline_covers {
                add_cover(&self.connection, object, "artwork", editor.as_deref())?;
            } else {
                add_cover_reference(object, editor.as_deref());
            }
            if let Some(request) = object.get_mut("request").and_then(Value::as_object_mut) {
                if inline_covers {
                    add_cover(
                        &self.connection,
                        request,
                        "artwork",
                        request_digest.as_deref(),
                    )?;
                } else {
                    add_cover_reference(request, request_digest.as_deref());
                }
            }
            result.push(ImportDraftRow {
                draft_id: Uuid::parse_str(&id).map_err(|_| DbError::Schema)?,
                json: serde_json::to_string(&payload)?,
            });
        }
        Ok(result)
    }

    /// Fetch a bounded set of unique covers for this Vault only. Digests are
    /// obtained from list_refs, and a shared image is sent across FRB once.
    pub fn covers(&self, digests: &[String]) -> Result<Vec<ImportDraftCover>, DbError> {
        if digests.len() > 32 {
            return Err(DbError::Schema);
        }
        let mut result = Vec::new();
        let mut total = 0usize;
        let mut seen = BTreeSet::new();
        for digest in digests {
            if !valid_digest(digest) || !seen.insert(digest) {
                return Err(DbError::Schema);
            }
            let bytes: Option<Vec<u8>> = self
                .connection
                .query_row(
                    "SELECT bytes FROM covers WHERE digest=?1
                     AND EXISTS(SELECT 1 FROM drafts WHERE vault_id=?2
                        AND (editor_cover=?1 OR request_cover=?1))",
                    params![digest, self.vault_id.to_string()],
                    |r| r.get(0),
                )
                .optional()?;
            let bytes = bytes.ok_or(DbError::Binding)?;
            total += bytes.len();
            if total > 32 * 1024 * 1024 {
                return Err(DbError::Schema);
            }
            if hex::encode(Sha256::digest(&bytes)) != *digest {
                return Err(DbError::Corrupt);
            }
            result.push(ImportDraftCover {
                digest: digest.clone(),
                bytes,
            });
        }
        Ok(result)
    }

    pub fn stats(&self) -> Result<ImportDraftStats, DbError> {
        let draft_count: i64 = self.connection.query_row(
            "SELECT COUNT(*) FROM drafts WHERE vault_id=?1",
            [self.vault_id.to_string()],
            |r| r.get(0),
        )?;
        let (artwork_count, artwork_bytes): (i64, i64) = self.connection.query_row(
            "SELECT COUNT(*),COALESCE(SUM(LENGTH(c.bytes)),0) FROM covers c
             WHERE EXISTS(
                SELECT 1 FROM drafts d WHERE d.vault_id=?1
                  AND (d.editor_cover=c.digest OR d.request_cover=c.digest)
             )",
            [self.vault_id.to_string()],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?;
        Ok(ImportDraftStats {
            draft_count: draft_count as u64,
            artwork_count: artwork_count as u64,
            artwork_bytes: artwork_bytes as u64,
        })
    }

    /// Applies only changed rows, plus removals. A failure rolls back *all*
    /// edits and blob inserts, including frozen requests, before dispatch.
    pub fn apply(&mut self, upserts: &[ImportDraftRow], deletes: &[Uuid]) -> Result<(), DbError> {
        self.batch(upserts, deletes, &[], false)
    }

    /// Native FRB data uses digest references and a single BLOB per content
    /// hash, even if all changed drafts display the same selected artwork.
    pub fn apply_with_covers(
        &mut self,
        upserts: &[ImportDraftRow],
        deletes: &[Uuid],
        covers: &[ImportDraftCover],
    ) -> Result<(), DbError> {
        self.batch(upserts, deletes, covers, false)
    }

    /// One-shot JSON import, safe to repeat after an interrupted cleanup.
    /// Both stored edits and explicit deletion tombstones win over stale JSON.
    pub fn migrate_legacy(&mut self, rows: &[ImportDraftRow]) -> Result<(), DbError> {
        self.batch(rows, &[], &[], true)
    }

    fn batch(
        &mut self,
        rows: &[ImportDraftRow],
        deletes: &[Uuid],
        covers: &[ImportDraftCover],
        migrating: bool,
    ) -> Result<(), DbError> {
        if rows.len() > MAX_BATCH || deletes.len() > MAX_BATCH || covers.len() > MAX_BATCH {
            return Err(DbError::Schema);
        }
        // Prevalidate all IDs and JSON before opening the write transaction.
        let prepared = rows
            .iter()
            .map(prepare_row)
            .collect::<Result<Vec<_>, _>>()?;
        for cover in covers {
            if !valid_digest(&cover.digest)
                || cover.bytes.len() > MAX_COVER_BYTES
                || hex::encode(Sha256::digest(&cover.bytes)) != cover.digest
            {
                return Err(DbError::Schema);
            }
        }
        if deletes.iter().any(Uuid::is_nil) {
            return Err(DbError::Schema);
        }
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let vault = self.vault_id.to_string();
        let mut gc_candidates = BTreeSet::new();
        for cover in covers {
            tx.execute(
                "INSERT OR IGNORE INTO covers(digest,bytes) VALUES(?1,?2)",
                params![cover.digest, cover.bytes],
            )?;
        }
        for id in deletes {
            gather_old_covers(&tx, *id, &vault, &mut gc_candidates)?;
            tx.execute(
                "DELETE FROM drafts WHERE vault_id=?1 AND draft_id=?2",
                params![vault, id.to_string()],
            )?;
            // A replaying legacy JSON must not resurrect a discarded draft.
            tx.execute(
                "INSERT OR IGNORE INTO deleted_drafts(draft_id,vault_id) VALUES (?1,?2)",
                params![id.to_string(), vault],
            )?;
        }
        for row in prepared {
            if migrating {
                let blocked: bool = tx.query_row(
                    "SELECT EXISTS(SELECT 1 FROM deleted_drafts WHERE draft_id=?1 AND vault_id=?2)",
                    params![row.id.to_string(), vault],
                    |r| r.get(0),
                )?;
                if blocked {
                    continue;
                }
                let exists: bool = tx.query_row(
                    "SELECT EXISTS(SELECT 1 FROM drafts WHERE draft_id=?1 AND vault_id=?2)",
                    params![row.id.to_string(), vault],
                    |r| r.get(0),
                )?;
                if exists {
                    continue;
                }
            }
            gather_old_covers(&tx, row.id, &vault, &mut gc_candidates)?;
            let editor = store_cover(&tx, row.editor_cover)?;
            let request = store_cover(&tx, row.request_cover)?;
            tx.execute(
                "INSERT INTO drafts(draft_id,vault_id,payload_json,editor_cover,request_cover)
                 VALUES (?1,?2,?3,?4,?5)
                 ON CONFLICT(vault_id,draft_id) DO UPDATE SET
                   payload_json=excluded.payload_json,
                   editor_cover=excluded.editor_cover,
                   request_cover=excluded.request_cover",
                params![row.id.to_string(), vault, row.json, editor, request],
            )?;
            tx.execute(
                "DELETE FROM deleted_drafts WHERE draft_id=?1 AND vault_id=?2",
                params![row.id.to_string(), vault],
            )?;
        }
        // GC only overwritten/deleted references. The two covering indexes
        // make one edit O(log n), rather than rescanning all 1,000 drafts.
        for digest in gc_candidates {
            tx.execute(
                "DELETE FROM covers WHERE digest=?1
                 AND NOT EXISTS(SELECT 1 FROM drafts WHERE editor_cover=?1)
                 AND NOT EXISTS(SELECT 1 FROM drafts WHERE request_cover=?1)",
                [digest],
            )?;
        }
        tx.commit()?;
        Ok(())
    }
}

struct Prepared {
    id: Uuid,
    json: String,
    editor_cover: Option<CoverInput>,
    request_cover: Option<CoverInput>,
}

enum CoverInput {
    Bytes(Vec<u8>),
    Digest(String),
}

fn prepare_row(row: &ImportDraftRow) -> Result<Prepared, DbError> {
    if row.draft_id.is_nil() || row.json.len() > MAX_ROW_BYTES {
        return Err(DbError::Schema);
    }
    let mut payload: Value = serde_json::from_str(&row.json)?;
    let object = payload.as_object_mut().ok_or(DbError::Schema)?;
    if object.get("id").and_then(Value::as_str) != Some(&row.draft_id.to_string()) {
        return Err(DbError::Schema);
    }
    let editor_cover = take_cover(object)?;
    let request_cover = match object.get_mut("request") {
        Some(Value::Object(request)) => take_cover(request)?,
        Some(Value::Null) | None => None,
        Some(_) => return Err(DbError::Schema),
    };
    let json = serde_json::to_string(&payload)?;
    if json.len() > MAX_JSON_BYTES {
        return Err(DbError::Schema);
    }
    Ok(Prepared {
        id: row.draft_id,
        json,
        editor_cover,
        request_cover,
    })
}

fn gather_old_covers(
    tx: &Transaction<'_>,
    draft_id: Uuid,
    vault: &str,
    out: &mut BTreeSet<String>,
) -> Result<(), DbError> {
    let digests = tx
        .query_row(
            "SELECT editor_cover,request_cover FROM drafts WHERE draft_id=?1 AND vault_id=?2",
            params![draft_id.to_string(), vault],
            |row| {
                Ok((
                    row.get::<_, Option<String>>(0)?,
                    row.get::<_, Option<String>>(1)?,
                ))
            },
        )
        .optional()?;
    if let Some((editor, request)) = digests {
        if let Some(value) = editor {
            out.insert(value);
        }
        if let Some(value) = request {
            out.insert(value);
        }
    }
    Ok(())
}

fn take_cover(map: &mut Map<String, Value>) -> Result<Option<CoverInput>, DbError> {
    let digest = match map.remove("artworkDigest") {
        Some(Value::String(digest)) if valid_digest(&digest) => Some(digest),
        Some(Value::Null) | None => None,
        _ => return Err(DbError::Schema),
    };
    match (map.remove("artwork"), digest) {
        (None | Some(Value::Null), Some(digest)) => Ok(Some(CoverInput::Digest(digest))),
        (None | Some(Value::Null), None) => Ok(None),
        (Some(Value::String(encoded)), None) if encoded.len() <= (MAX_COVER_BYTES * 4 / 3 + 8) => {
            let bytes = STANDARD.decode(encoded).map_err(|_| DbError::Schema)?;
            if bytes.len() > MAX_COVER_BYTES {
                return Err(DbError::Schema);
            }
            Ok(Some(CoverInput::Bytes(bytes)))
        }
        _ => Err(DbError::Schema),
    }
}

fn store_cover(tx: &Transaction<'_>, cover: Option<CoverInput>) -> Result<Option<String>, DbError> {
    let Some(cover) = cover else {
        return Ok(None);
    };
    let digest = match cover {
        CoverInput::Bytes(bytes) => {
            let digest = hex::encode(Sha256::digest(&bytes));
            tx.execute(
                "INSERT OR IGNORE INTO covers(digest,bytes) VALUES (?1,?2)",
                params![digest, bytes],
            )?;
            digest
        }
        CoverInput::Digest(digest) => {
            let exists: bool = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM covers WHERE digest=?1)",
                [digest.as_str()],
                |r| r.get(0),
            )?;
            if !exists {
                return Err(DbError::Schema);
            }
            digest
        }
    };
    Ok(Some(digest))
}

fn valid_digest(digest: &str) -> bool {
    digest.len() == 64
        && digest
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

fn add_cover_reference(map: &mut Map<String, Value>, digest: Option<&str>) {
    map.insert("artwork".to_string(), Value::Null);
    if let Some(digest) = digest {
        map.insert(
            "artworkDigest".to_string(),
            Value::String(digest.to_string()),
        );
    }
}

fn add_cover(
    connection: &Connection,
    map: &mut Map<String, Value>,
    key: &str,
    digest: Option<&str>,
) -> Result<(), DbError> {
    let value = match digest {
        Some(digest) => {
            let bytes: Vec<u8> = connection.query_row(
                "SELECT bytes FROM covers WHERE digest=?1",
                [digest],
                |r| r.get(0),
            )?;
            Value::String(STANDARD.encode(bytes))
        }
        None => Value::Null,
    };
    map.insert(key.to_string(), value);
    Ok(())
}
