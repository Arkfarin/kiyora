-- Local-only outbox. Never modify the verified favorites projection or receipts.
CREATE TABLE local_favorite_intents (
    sequence INTEGER PRIMARY KEY AUTOINCREMENT,
    vault_id TEXT NOT NULL,
    op_id TEXT NOT NULL,
    set_name TEXT NOT NULL,
    track_id TEXT NOT NULL,
    value INTEGER NOT NULL CHECK(value IN (0,1)),
    UNIQUE(vault_id,op_id),
    FOREIGN KEY(vault_id,op_id) REFERENCES inflight_commands(vault_id,op_id)
);
CREATE INDEX local_favorite_intents_key
    ON local_favorite_intents(vault_id,set_name,track_id,sequence DESC);
CREATE VIEW pending_favorite_intents AS
    SELECT i.* FROM local_favorite_intents i
    JOIN inflight_commands c USING(vault_id,op_id)
    WHERE c.status IN ('CREATED','SENDING','SERVER_ACK','RECONCILING','UNKNOWN_ON_TIMEOUT');
CREATE VIEW latest_favorite_intents AS
    SELECT i.* FROM pending_favorite_intents i
    WHERE NOT EXISTS (
        SELECT 1 FROM pending_favorite_intents n
        WHERE n.vault_id=i.vault_id AND n.set_name=i.set_name
          AND n.track_id=i.track_id AND n.sequence>i.sequence
    );
CREATE VIEW effective_favorites AS
    SELECT f.vault_id,f.set_name,f.track_id FROM favorites f
    WHERE NOT EXISTS (
        SELECT 1 FROM latest_favorite_intents i
        WHERE i.vault_id=f.vault_id AND i.set_name=f.set_name AND i.track_id=f.track_id
    )
    UNION ALL
    SELECT i.vault_id,i.set_name,i.track_id FROM latest_favorite_intents i
    JOIN tracks t USING(vault_id,track_id) WHERE i.value=1;
