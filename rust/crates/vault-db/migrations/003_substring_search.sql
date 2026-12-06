-- Trigram candidates for substring searches. Keep the original unicode61
-- indexes for existing profiles; this index is additive and rebuilt from the
-- authoritative tables in the same migration transaction.
CREATE VIRTUAL TABLE track_grams USING fts5(
    vault_id UNINDEXED, track_id UNINDEXED, title, performer, album,
    tokenize='trigram'
);
CREATE VIRTUAL TABLE playlist_grams USING fts5(
    vault_id UNINDEXED, playlist_id UNINDEXED, title,
    tokenize='trigram'
);
-- Durable surrogate IDs allow fast FTS rowid deletion even after VACUUM.
-- FTS UNINDEXED vault_id/track_id cannot efficiently locate a row on UPDATE.
CREATE TABLE track_gram_keys (
    gram_id INTEGER PRIMARY KEY,
    vault_id TEXT NOT NULL, track_id TEXT NOT NULL,
    UNIQUE(vault_id,track_id)
);
CREATE TABLE playlist_gram_keys (
    gram_id INTEGER PRIMARY KEY,
    vault_id TEXT NOT NULL, playlist_id TEXT NOT NULL,
    UNIQUE(vault_id,playlist_id)
);
INSERT INTO track_gram_keys(vault_id,track_id)
    SELECT vault_id,track_id FROM tracks ORDER BY vault_id,track_id;
INSERT INTO playlist_gram_keys(vault_id,playlist_id)
    SELECT vault_id,playlist_id FROM playlists ORDER BY vault_id,playlist_id;
INSERT INTO track_grams(rowid,vault_id,track_id,title,performer,album)
    SELECT k.gram_id,t.vault_id,t.track_id,KIYORA_FOLD(t.title),
           KIYORA_FOLD(t.performer),KIYORA_FOLD(t.album)
    FROM tracks t JOIN track_gram_keys k USING(vault_id,track_id);
INSERT INTO playlist_grams(rowid,vault_id,playlist_id,title)
    SELECT k.gram_id,p.vault_id,p.playlist_id,KIYORA_FOLD(p.title)
    FROM playlists p JOIN playlist_gram_keys k USING(vault_id,playlist_id);
CREATE TRIGGER track_grams_insert AFTER INSERT ON tracks BEGIN
    INSERT INTO track_gram_keys(vault_id,track_id) VALUES(new.vault_id,new.track_id);
    INSERT INTO track_grams(rowid,vault_id,track_id,title,performer,album)
        SELECT gram_id,new.vault_id,new.track_id,KIYORA_FOLD(new.title),
               KIYORA_FOLD(new.performer),KIYORA_FOLD(new.album)
        FROM track_gram_keys
        WHERE vault_id=new.vault_id AND track_id=new.track_id;
END;
CREATE TRIGGER track_grams_update AFTER UPDATE ON tracks BEGIN
    DELETE FROM track_grams WHERE rowid=(
        SELECT gram_id FROM track_gram_keys
        WHERE vault_id=old.vault_id AND track_id=old.track_id
    );
    INSERT INTO track_grams(rowid,vault_id,track_id,title,performer,album)
        SELECT gram_id,new.vault_id,new.track_id,KIYORA_FOLD(new.title),
               KIYORA_FOLD(new.performer),KIYORA_FOLD(new.album)
        FROM track_gram_keys
        WHERE vault_id=new.vault_id AND track_id=new.track_id;
END;
CREATE TRIGGER track_grams_delete AFTER DELETE ON tracks BEGIN
    DELETE FROM track_grams WHERE rowid=(
        SELECT gram_id FROM track_gram_keys
        WHERE vault_id=old.vault_id AND track_id=old.track_id
    );
    DELETE FROM track_gram_keys WHERE vault_id=old.vault_id AND track_id=old.track_id;
END;
CREATE TRIGGER playlist_grams_insert AFTER INSERT ON playlists BEGIN
    INSERT INTO playlist_gram_keys(vault_id,playlist_id)
        VALUES(new.vault_id,new.playlist_id);
    INSERT INTO playlist_grams(rowid,vault_id,playlist_id,title)
        SELECT gram_id,new.vault_id,new.playlist_id,KIYORA_FOLD(new.title)
        FROM playlist_gram_keys
        WHERE vault_id=new.vault_id AND playlist_id=new.playlist_id;
END;
CREATE TRIGGER playlist_grams_update AFTER UPDATE ON playlists BEGIN
    DELETE FROM playlist_grams WHERE rowid=(
        SELECT gram_id FROM playlist_gram_keys
        WHERE vault_id=old.vault_id AND playlist_id=old.playlist_id
    );
    INSERT INTO playlist_grams(rowid,vault_id,playlist_id,title)
        SELECT gram_id,new.vault_id,new.playlist_id,KIYORA_FOLD(new.title)
        FROM playlist_gram_keys
        WHERE vault_id=new.vault_id AND playlist_id=new.playlist_id;
END;
CREATE TRIGGER playlist_grams_delete AFTER DELETE ON playlists BEGIN
    DELETE FROM playlist_grams WHERE rowid=(
        SELECT gram_id FROM playlist_gram_keys
        WHERE vault_id=old.vault_id AND playlist_id=old.playlist_id
    );
    DELETE FROM playlist_gram_keys
        WHERE vault_id=old.vault_id AND playlist_id=old.playlist_id;
END;
