//! Device-local history. It never participates in the shared event protocol.
use crate::*;

#[derive(Debug, Clone, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct ListeningEntry {
    pub track_id: Uuid,
    pub last_playback_id: Uuid,
    pub completed_plays: u64,
    pub last_played_ms: u64,
}
impl Database {
    fn listening_key(&self) -> String {
        format!("listening.v1:{}", self.binding.vault_id)
    }
    pub fn listening_history(&self) -> Result<Vec<ListeningEntry>, DbError> {
        read_history(&self.connection, &self.listening_key())
    }
    /// Records one qualified listening occurrence. The legacy public field
    /// `completed_plays` now includes sufficiently listened partial plays.
    pub fn record_completed_play(
        &mut self,
        track_id: Uuid,
        playback_id: Uuid,
        at_ms: u64,
    ) -> Result<(), DbError> {
        if track_id.is_nil() || playback_id.is_nil() {
            return Err(DbError::Schema);
        }
        let key = self.listening_key();
        let receipt_prefix = format!("listening.receipt.v1:{}:", self.binding.vault_id.simple());
        let receipt = format!("{receipt_prefix}{}", playback_id.simple());
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        // Receipts are separate from the existing bounded history JSON so old
        // readers remain compatible and replaying A after B cannot count A twice.
        // Keep the UUID receipts indefinitely: eviction would allow an old
        // occurrence to inflate counts again. Store only the key, no payload.
        if tx.execute(
            "INSERT INTO local_settings VALUES (?1,'') ON CONFLICT(key) DO NOTHING",
            [receipt],
        )? == 0
        {
            return Ok(());
        }
        let mut entries = read_history(&tx, &key)?;
        if entries.iter().any(|e| e.last_playback_id == playback_id) {
            tx.commit()?;
            return Ok(());
        }
        let mut entry = ListeningEntry {
            track_id,
            last_playback_id: playback_id,
            completed_plays: 1,
            last_played_ms: at_ms,
        };
        if let Some(index) = entries.iter().position(|e| e.track_id == track_id) {
            let previous = entries.remove(index);
            // Retain the legacy last ID when replacing an entry written before
            // receipts existed.
            preserve_receipt(&tx, &receipt_prefix, &previous)?;
            entry.completed_plays = previous.completed_plays.saturating_add(1);
            if previous.last_played_ms > at_ms {
                entry.last_played_ms = previous.last_played_ms;
                entry.last_playback_id = previous.last_playback_id;
            }
        }
        // Legacy history could contain out-of-order timestamps because its
        // writes were spawned independently. Normalize that order as well.
        entries.insert(0, entry);
        entries.sort_by_key(|e| std::cmp::Reverse(e.last_played_ms));
        for entry in entries.iter().skip(1000) {
            preserve_receipt(&tx, &receipt_prefix, entry)?;
        }
        entries.truncate(1000);
        tx.execute("INSERT INTO local_settings VALUES (?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value", params![key, serde_json::to_string(&entries)?])?;
        tx.commit()?;
        Ok(())
    }
}

fn preserve_receipt(
    connection: &Connection,
    prefix: &str,
    entry: &ListeningEntry,
) -> Result<(), DbError> {
    connection.execute(
        "INSERT INTO local_settings VALUES (?1,'') ON CONFLICT(key) DO NOTHING",
        [format!("{prefix}{}", entry.last_playback_id.simple())],
    )?;
    Ok(())
}

fn read_history(connection: &Connection, key: &str) -> Result<Vec<ListeningEntry>, DbError> {
    let raw: Option<String> = connection
        .query_row(
            "SELECT value FROM local_settings WHERE key=?1",
            [key],
            |r| r.get(0),
        )
        .optional()?;
    let Some(raw) = raw else {
        return Ok(Vec::new());
    };
    if raw.len() > 512 * 1024 {
        return Err(DbError::Corrupt);
    }
    let entries: Vec<ListeningEntry> = serde_json::from_str(&raw)?;
    if entries.len() > 1000 {
        return Err(DbError::Corrupt);
    }
    Ok(entries)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn completed_play_is_idempotent_and_survives_reopen() -> Result<(), Box<dyn std::error::Error>>
    {
        let dir = tempfile::tempdir()?;
        let binding = Binding {
            vault_id: Uuid::new_v4(),
            owner_id: UserId::new(42)?,
            chat_id: ChatId::new(-100)?,
        };
        let path = dir.path().join("history.sqlite");
        let track = Uuid::new_v4();
        let playback = Uuid::new_v4();
        let mut db = Database::open(&path, binding)?;
        db.record_completed_play(track, playback, 100)?;
        db.record_completed_play(track, playback, 200)?;
        db.record_completed_play(track, Uuid::new_v4(), 300)?;
        drop(db);
        let mut db = Database::open(path, binding)?;
        db.record_completed_play(track, playback, 400)?;
        let entries = db.listening_history()?;
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].completed_plays, 2);
        assert_eq!(entries[0].last_played_ms, 300);
        Ok(())
    }

    #[test]
    fn legacy_history_and_out_of_order_receipts_remain_compatible()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let binding = Binding {
            vault_id: Uuid::new_v4(),
            owner_id: UserId::new(42)?,
            chat_id: ChatId::new(-100)?,
        };
        let mut db = Database::open(dir.path().join("history.sqlite"), binding)?;
        let track = Uuid::new_v4();
        let legacy = Uuid::new_v4();
        let latest = Uuid::new_v4();
        let key = db.listening_key();
        db.set_local_setting(&key, &serde_json::json!([{"track_id": track, "last_playback_id": legacy, "completed_plays": 4, "last_played_ms": 100}]).to_string())?;
        db.record_completed_play(track, latest, 300)?;
        db.record_completed_play(track, legacy, 400)?;
        db.record_completed_play(track, Uuid::new_v4(), 200)?;
        let entries = db.listening_history()?;
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].completed_plays, 6);
        assert_eq!(entries[0].last_played_ms, 300);
        assert_eq!(entries[0].last_playback_id, latest);
        Ok(())
    }
}
