-- Cover the stable Unicode catalogue order without repeatedly invoking the
-- Rust collation during every full-library sort. Keep the UUID tie-break.
-- KIYORA_TEXT is now part of the on-disk index contract: any future
-- collation/Unicode mapping change requires rebuilding these indexes.
-- IF NOT EXISTS also supports recovery fixtures that rewind user_version.
CREATE INDEX IF NOT EXISTS tracks_order_title
    ON tracks(vault_id, title COLLATE KIYORA_TEXT, track_id);
CREATE INDEX IF NOT EXISTS tracks_order_artist
    ON tracks(vault_id, performer COLLATE KIYORA_TEXT, title COLLATE KIYORA_TEXT, track_id);
CREATE INDEX IF NOT EXISTS tracks_order_album
    ON tracks(vault_id, album COLLATE KIYORA_TEXT, title COLLATE KIYORA_TEXT, track_id);
