use crate::DbError;
use rusqlite::{Connection, TransactionBehavior};

// Append migrations; never change a released migration or infer the version
// from the presence of individual tables. user_version is the schema version.
const MIGRATIONS: &[&str] = &[
    include_str!("../migrations/001_projection.sql"),
    include_str!("../migrations/002_playlist_positions.sql"),
    include_str!("../migrations/003_substring_search.sql"),
    include_str!("../migrations/004_local_favorite_intents.sql"),
    include_str!("../migrations/005_local_edit_intents.sql"),
    include_str!("../migrations/006_library_order_indexes.sql"),
    SHORT_SEARCH,
];
// A separate durable rowid mapping avoids a scan of the FTS virtual table
// when a track is edited or deleted. Rebuild also supports recovery fixtures
// that rewind the schema version while preserving additive tables.
const SHORT_SEARCH: &str = r"
DROP TRIGGER IF EXISTS track_short_insert;
DROP TRIGGER IF EXISTS track_short_update;
DROP TRIGGER IF EXISTS track_short_delete;
DROP TABLE IF EXISTS track_short_fts;
DROP TABLE IF EXISTS track_short_keys;
CREATE TABLE track_short_keys (
    gram_id INTEGER PRIMARY KEY,
    vault_id TEXT NOT NULL, track_id TEXT NOT NULL,
    UNIQUE(vault_id,track_id)
);
CREATE VIRTUAL TABLE track_short_fts USING fts5(
    vault_id UNINDEXED, track_id UNINDEXED, grams, tokenize='ascii'
);
INSERT INTO track_short_keys(vault_id,track_id)
    SELECT vault_id,track_id FROM tracks ORDER BY vault_id,track_id;
INSERT INTO track_short_fts(rowid,vault_id,track_id,grams)
    SELECT k.gram_id,t.vault_id,t.track_id,KIYORA_SHORT_GRAMS(t.title,t.performer,t.album)
    FROM tracks t JOIN track_short_keys k USING(vault_id,track_id);
CREATE TRIGGER track_short_insert AFTER INSERT ON tracks BEGIN
    INSERT INTO track_short_keys(vault_id,track_id) VALUES(new.vault_id,new.track_id);
    INSERT INTO track_short_fts(rowid,vault_id,track_id,grams)
        SELECT gram_id,new.vault_id,new.track_id,
               KIYORA_SHORT_GRAMS(new.title,new.performer,new.album)
        FROM track_short_keys WHERE vault_id=new.vault_id AND track_id=new.track_id;
END;
CREATE TRIGGER track_short_update AFTER UPDATE OF title,performer,album ON tracks
WHEN old.title<>new.title OR old.performer<>new.performer OR old.album<>new.album BEGIN
    DELETE FROM track_short_fts WHERE rowid=(
        SELECT gram_id FROM track_short_keys WHERE vault_id=old.vault_id AND track_id=old.track_id
    );
    INSERT INTO track_short_fts(rowid,vault_id,track_id,grams)
        SELECT gram_id,new.vault_id,new.track_id,
               KIYORA_SHORT_GRAMS(new.title,new.performer,new.album)
        FROM track_short_keys WHERE vault_id=new.vault_id AND track_id=new.track_id;
END;
CREATE TRIGGER track_short_delete AFTER DELETE ON tracks BEGIN
    DELETE FROM track_short_fts WHERE rowid=(
        SELECT gram_id FROM track_short_keys WHERE vault_id=old.vault_id AND track_id=old.track_id
    );
    DELETE FROM track_short_keys WHERE vault_id=old.vault_id AND track_id=old.track_id;
END;
";

pub const SCHEMA_VERSION: u32 = MIGRATIONS.len() as u32;

pub(crate) fn version(connection: &Connection) -> Result<u32, DbError> {
    let version: i64 = connection.query_row("PRAGMA user_version", [], |row| row.get(0))?;
    let version = u32::try_from(version).map_err(|_| DbError::Schema)?;
    if version > SCHEMA_VERSION {
        return Err(DbError::Schema);
    }
    Ok(version)
}

pub(crate) fn migrate(connection: &mut Connection) -> Result<(), DbError> {
    apply(connection, MIGRATIONS)
}

fn apply(connection: &mut Connection, migrations: &[&str]) -> Result<(), DbError> {
    // Check again while holding the writer lock. The whole upgrade is atomic,
    // including all version increments, if a later migration fails.
    let tx = connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let version: i64 = tx.query_row("PRAGMA user_version", [], |row| row.get(0))?;
    let start = usize::try_from(version).map_err(|_| DbError::Schema)?;
    if start > migrations.len() {
        return Err(DbError::Schema);
    }
    for (index, sql) in migrations.iter().enumerate().skip(start) {
        tx.execute_batch(sql)?;
        let next = i64::try_from(index + 1).map_err(|_| DbError::Schema)?;
        tx.pragma_update(None, "user_version", next)?;
    }
    tx.commit()?;
    Ok(())
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;

    #[test]
    fn sequential_upgrade_preserves_old_data_and_rolls_back_all_steps_on_failure() {
        let mut db = Connection::open_in_memory().unwrap();
        db.execute_batch("CREATE TABLE old_data(value TEXT); INSERT INTO old_data VALUES ('keep'); PRAGMA user_version=1;").unwrap();
        let steps = [
            "CREATE TABLE old_data(value TEXT);",
            "ALTER TABLE old_data ADD COLUMN enabled INTEGER NOT NULL DEFAULT 1;",
            "INSERT INTO missing_table VALUES (1);",
        ];
        assert!(apply(&mut db, &steps).is_err());
        assert_eq!(
            db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            1
        );
        assert!(db.prepare("SELECT enabled FROM old_data").is_err());
        assert_eq!(
            db.query_row("SELECT value FROM old_data", [], |r| r.get::<_, String>(0))
                .unwrap(),
            "keep"
        );
        apply(&mut db, &steps[..2]).unwrap();
        assert_eq!(
            db.query_row("SELECT value,enabled FROM old_data", [], |r| Ok((
                r.get::<_, String>(0)?,
                r.get::<_, i64>(1)?
            )))
            .unwrap(),
            ("keep".into(), 1)
        );
        assert_eq!(
            db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))
                .unwrap(),
            2
        );
        apply(&mut db, &steps[..2]).unwrap();
    }
}
