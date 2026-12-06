-- Frozen portable events, independent of the authoritative projection.
CREATE TABLE IF NOT EXISTS local_edit_intents (
    sequence INTEGER PRIMARY KEY AUTOINCREMENT,
    vault_id TEXT NOT NULL,
    op_id TEXT NOT NULL,
    entity_kind TEXT NOT NULL CHECK(entity_kind IN ('track','playlist')),
    entity_id TEXT NOT NULL,
    UNIQUE(vault_id,op_id),
    FOREIGN KEY(vault_id,op_id) REFERENCES inflight_commands(vault_id,op_id)
);
CREATE INDEX IF NOT EXISTS local_edit_intents_key
    ON local_edit_intents(vault_id,entity_kind,entity_id,sequence);
CREATE VIEW IF NOT EXISTS pending_edit_intents AS
    SELECT i.* FROM local_edit_intents i
    JOIN inflight_commands c USING(vault_id,op_id)
    WHERE c.status IN ('CREATED','SENDING','SERVER_ACK','RECONCILING','UNKNOWN_ON_TIMEOUT');
