-- A physical, indexed projection of the deterministic playlist reducer order.
-- Entry IDs remain distinct even when multiple entries reference one track.
CREATE TABLE playlist_positions (
    vault_id TEXT NOT NULL,
    playlist_id TEXT NOT NULL,
    position INTEGER NOT NULL CHECK(position >= 0),
    entry_id TEXT NOT NULL,
    track_id TEXT NOT NULL,
    PRIMARY KEY(vault_id, playlist_id, position),
    UNIQUE(vault_id, entry_id),
    FOREIGN KEY(vault_id, entry_id) REFERENCES playlist_entries(vault_id, entry_id)
        ON DELETE CASCADE
);
CREATE INDEX playlist_positions_track
    ON playlist_positions(vault_id, playlist_id, track_id, position);
-- Presence means backfill and the initial index projection committed together.
-- Recover an interrupted v1 upgrade even if user_version is already 2.
CREATE TABLE playlist_position_ready (
    vault_id TEXT PRIMARY KEY REFERENCES vaults(vault_id)
);
PRAGMA user_version=2;
