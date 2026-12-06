use super::*;

/// A portable receipt can resolve a local intent only if the exact frozen
/// event matches. A collision is an integrity error, not an acknowledgement.
pub(crate) fn check_local_favorite_receipt(
    tx: &rusqlite::Transaction<'_>,
    vault: Uuid,
    op: Uuid,
    digest: &str,
) -> Result<(), DbError> {
    let intent: Option<String> = tx.query_row(
        "SELECT c.intent FROM local_favorite_intents i JOIN inflight_commands c USING(vault_id,op_id)
         WHERE i.vault_id=?1 AND i.op_id=?2",
        params![vault.to_string(), op.to_string()], |r| r.get(0),
    ).optional()?;
    if let Some(intent) = intent {
        let Record::Event(event) = vault_protocol::decode(intent.as_bytes())? else {
            return Err(DbError::Corrupt);
        };
        if vault_domain::event_digest(&event)? != digest {
            return Err(DbError::CommandCollision);
        }
    }
    Ok(())
}

impl Database {
    /// Atomically freeze the exact wire event and record its local overlay.
    /// A local intent never creates a server message ID or reducer receipt.
    pub fn enqueue_favorite(
        &mut self,
        op_id: Uuid,
        track_id: Uuid,
        action: Action,
        device_id: String,
    ) -> Result<Command, DbError> {
        let Action::FavoriteSet { set_name, value } = &action else {
            return Err(DbError::Schema);
        };
        if op_id.is_nil()
            || track_id.is_nil()
            || set_name.trim().is_empty()
            || set_name.len() > 128
            || set_name.contains('\0')
            || device_id.trim().is_empty()
            || device_id.len() > 128
            || device_id.contains('\0')
        {
            return Err(DbError::Schema);
        }
        if let Some(existing) = self.command(op_id)? {
            if existing.intent.entity_id != track_id || existing.intent.action != action {
                return Err(DbError::CommandCollision);
            }
            return Ok(existing);
        }
        // A lost/pruned local command must be recovered from its verified
        // receipt, not silently recreated with a different generation.
        if self.has_applied_operation(op_id)? {
            return Err(DbError::CommandCollision);
        }
        let vault = self.binding.vault_id;
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let exists: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM tracks WHERE vault_id=?1 AND track_id=?2)",
            params![vault.to_string(), track_id.to_string()],
            |r| r.get(0),
        )?;
        if !exists {
            return Err(DbError::Schema);
        }
        let generation: i64 = tx.query_row(
            "SELECT generation FROM vaults WHERE vault_id=?1",
            [vault.to_string()],
            |r| r.get(0),
        )?;
        let event = Event {
            vault_id: vault,
            op_id,
            device_id,
            base_generation: u64::try_from(generation).map_err(|_| DbError::Corrupt)?,
            entity_id: track_id,
            action: action.clone(),
        };
        let intent = String::from_utf8(vault_protocol::encode(&Record::Event(Box::new(
            event.clone(),
        )))?)
        .map_err(|_| DbError::Schema)?;
        tx.execute("INSERT INTO inflight_commands(vault_id,op_id,intent,status) VALUES (?1,?2,?3,'CREATED')",
            params![vault.to_string(),op_id.to_string(),intent])?;
        tx.execute("INSERT INTO local_favorite_intents(vault_id,op_id,set_name,track_id,value) VALUES (?1,?2,?3,?4,?5)",
            params![vault.to_string(),op_id.to_string(),set_name,track_id.to_string(),value])?;
        tx.commit()?;
        Ok(Command {
            intent: event,
            status: CommandStatus::Created,
            server_message_id: None,
            outcome: None,
        })
    }

    /// FIFO replay for each favorite key. Uncertain earlier sends block only
    /// later changes to the same key; unrelated tracks can still synchronize.
    pub fn next_local_favorite(&self) -> Result<Option<Command>, DbError> {
        let id: Option<String> = self
            .connection
            .query_row(
                "SELECT i.op_id FROM pending_favorite_intents i
             JOIN inflight_commands c USING(vault_id,op_id)
             WHERE i.vault_id=?1 AND c.status='CREATED'
             AND NOT EXISTS (SELECT 1 FROM pending_favorite_intents p
                WHERE p.vault_id=i.vault_id AND p.set_name=i.set_name
                AND p.track_id=i.track_id AND p.sequence<i.sequence)
             ORDER BY i.sequence LIMIT 1",
                [self.binding.vault_id.to_string()],
                |r| r.get(0),
            )
            .optional()?;
        id.map(|id| {
            self.command(Uuid::parse_str(&id).map_err(|_| DbError::Corrupt)?)
                .and_then(|c| c.ok_or(DbError::Corrupt))
        })
        .transpose()
    }
}
