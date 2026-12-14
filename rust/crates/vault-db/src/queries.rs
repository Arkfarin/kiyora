use crate::{Database, DbError};
use rusqlite::{OptionalExtension, params, params_from_iter, types::Value};
use serde::{Deserialize, Serialize};
use uuid::Uuid;
use vault_domain::{Playlist, PlaylistEntry, SharedSettings, Track};

#[derive(Debug, Clone, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct PlaylistItem {
    pub entry: PlaylistEntry,
    pub track: Track,
    /// Position in the complete playlist, including when results are filtered.
    #[serde(default)]
    pub position: u32,
    #[serde(default)]
    pub move_up_after: Option<Uuid>,
    #[serde(default)]
    pub next_entry_id: Option<Uuid>,
}
#[derive(Debug, Clone, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct PlaylistDetail {
    pub playlist: Playlist,
    pub total: u64,
    pub offset: u32,
    pub items: Vec<PlaylistItem>,
}
#[derive(Debug, Clone, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct TrackPage {
    pub total: u64,
    pub offset: u32,
    pub tracks: Vec<Track>,
}
#[derive(Debug, Clone, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct AlbumSummary {
    pub title: String,
    pub artist: String,
    pub track_count: u64,
}
#[derive(Debug, Clone, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct ArtistSummary {
    pub name: String,
    pub track_count: u64,
}

// CROSS JOIN fixes the FTS candidate lookup as the outer loop, so the
// planner cannot scan the track sort index and probe FTS for every row.
fn indexed_track_source(
    query: Option<&str>,
    parameter: usize,
) -> (&'static str, Option<String>, String) {
    if let Some(query) = query {
        if let Some(indexed) = crate::indexed_substring_query(query) {
            return (
                "track_grams g CROSS JOIN tracks t ON g.vault_id=t.vault_id AND g.track_id=t.track_id",
                Some(indexed),
                format!("AND track_grams MATCH ?{parameter}"),
            );
        }
        if let Some(indexed) = crate::fuzzy::short_query(query) {
            return (
                "track_short_fts g CROSS JOIN tracks t ON g.vault_id=t.vault_id AND g.track_id=t.track_id",
                Some(indexed),
                format!("AND track_short_fts MATCH ?{parameter}"),
            );
        }
    }
    ("tracks t", None, format!("AND ?{parameter} IS NULL"))
}

impl Database {
    /// Full, stable playback context without decoding 100,000 Track JSON
    /// records. The extra row lets the queue reject an unsupported oversized
    /// context explicitly instead of silently truncating it.
    pub fn filtered_library_ids(
        &self,
        query: Option<&str>,
        cached_keys: Option<&[String]>,
        sort: crate::TrackSort,
    ) -> Result<Vec<Uuid>, DbError> {
        self.filtered_library_ids_cancellable(
            query,
            cached_keys,
            sort,
            &std::sync::atomic::AtomicBool::new(false),
        )
    }

    /// A cooperative cancellation token for callers holding a reader lease.
    /// Pair with search_interrupt_handle() for cancellation during SQLite work.
    pub fn filtered_library_ids_cancellable(
        &self,
        query: Option<&str>,
        cached_keys: Option<&[String]>,
        sort: crate::TrackSort,
        cancelled: &std::sync::atomic::AtomicBool,
    ) -> Result<Vec<Uuid>, DbError> {
        crate::fuzzy::check_cancelled(cancelled)?;
        let query = query.map(str::trim).filter(|q| !q.is_empty());
        let ids = self.exact_library_rows(query, cached_keys, sort, 0, 100001, false, cancelled)?;
        if ids.is_empty()
            && matches!(sort, crate::TrackSort::Existing)
            && let Some(query) = query
        {
            return self.fuzzy_library_ids_cancellable(query, cached_keys, cancelled);
        }
        ids.into_iter()
            .map(|id| Uuid::parse_str(&id).map_err(|_| DbError::Corrupt))
            .collect()
    }

    /// Same page semantics as filtered_library, with cancellation checks
    /// during row decoding and fuzzy ranking. Interruption is an error.
    pub fn filtered_library_cancellable(
        &self,
        query: Option<&str>,
        cached_keys: Option<&[String]>,
        sort: crate::TrackSort,
        offset: u32,
        limit: u32,
        cancelled: &std::sync::atomic::AtomicBool,
    ) -> Result<Vec<Track>, DbError> {
        let query = query.map(str::trim).filter(|q| !q.is_empty());
        let limit = limit.clamp(1, 500);
        let exact =
            self.exact_library_rows(query, cached_keys, sort, offset, limit, true, cancelled)?;
        if exact.is_empty()
            && matches!(sort, crate::TrackSort::Existing)
            && let Some(query) = query
            && crate::fuzzy::fuzzy_query_eligible(query)
            && (offset == 0
                || self
                    .exact_library_rows(Some(query), cached_keys, sort, 0, 1, false, cancelled)?
                    .is_empty())
        {
            let ids = self
                .fuzzy_library_ids_cancellable(query, cached_keys, cancelled)?
                .into_iter()
                .skip(offset as usize)
                .take(limit as usize)
                .collect::<Vec<_>>();
            crate::fuzzy::check_cancelled(cancelled)?;
            let tracks = self.tracks_by_ids(&ids)?.into_iter().flatten().collect();
            crate::fuzzy::check_cancelled(cancelled)?;
            return Ok(tracks);
        }
        let mut tracks = Vec::with_capacity(exact.len());
        for json in exact {
            crate::fuzzy::check_cancelled(cancelled)?;
            tracks.push(serde_json::from_str(&json)?);
        }
        Ok(tracks)
    }

    pub(crate) fn exact_library_page(
        &self,
        query: Option<&str>,
        cached_keys: Option<&[String]>,
        sort: crate::TrackSort,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<Track>, DbError> {
        self.exact_library_rows(
            query,
            cached_keys,
            sort,
            offset,
            limit.clamp(1, 500),
            true,
            &std::sync::atomic::AtomicBool::new(false),
        )?
        .into_iter()
        .map(|json| serde_json::from_str(&json).map_err(DbError::from))
        .collect()
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "shared page/queue query preserves identical filter and ordering"
    )]
    fn exact_library_rows(
        &self,
        query: Option<&str>,
        cached_keys: Option<&[String]>,
        sort: crate::TrackSort,
        offset: u32,
        limit: u32,
        json: bool,
        cancelled: &std::sync::atomic::AtomicBool,
    ) -> Result<Vec<String>, DbError> {
        crate::fuzzy::check_cancelled(cancelled)?;
        let query = query.map(str::trim).filter(|q| !q.is_empty());
        let (source, indexed, grams) = indexed_track_source(query, 4);
        let cached = cached_keys.map(serde_json::to_string).transpose()?;
        let filter = if cached.is_some() {
            "AND t.track_id IN (
                SELECT DISTINCT ctrack.track_id FROM json_each(?3) c
                JOIN tracks ctrack ON ctrack.vault_id=?1 AND ctrack.track_id=substr(c.value,1,36)
                JOIN json_each(ctrack.json,'$.sources') s
                  ON c.value=ctrack.track_id || ':' || s.key
             )"
        } else {
            "AND ?3 IS NULL"
        };
        let folded_sort = indexed.is_some()
            && self
                .connection
                .query_row("PRAGMA encoding", [], |row| row.get::<_, String>(0))?
                == "UTF-8";
        let (title, performer, album) = if folded_sort {
            (
                "KIYORA_FOLD(t.title) COLLATE BINARY",
                "KIYORA_FOLD(t.performer) COLLATE BINARY",
                "KIYORA_FOLD(t.album) COLLATE BINARY",
            )
        } else {
            (
                "t.title COLLATE KIYORA_TEXT",
                "t.performer COLLATE KIYORA_TEXT",
                "t.album COLLATE KIYORA_TEXT",
            )
        };
        let order = match sort {
            crate::TrackSort::Existing if query.is_some() => format!(
                "CASE WHEN KIYORA_FOLD(t.title)=KIYORA_FOLD(?2) THEN 0 WHEN instr(KIYORA_FOLD(t.title),KIYORA_FOLD(?2))=1 THEN 1 WHEN KIYORA_FOLD(t.performer)=KIYORA_FOLD(?2) THEN 2 WHEN instr(KIYORA_FOLD(t.performer),KIYORA_FOLD(?2))=1 THEN 3 ELSE 4 END,{title},t.track_id"
            ),
            crate::TrackSort::Existing => "t.track_id".to_owned(),
            crate::TrackSort::Title => format!("{title},t.track_id"),
            crate::TrackSort::Artist => format!("{performer},{title},t.track_id"),
            crate::TrackSort::Album => format!("{album},{title},t.track_id"),
        };
        let search = if query.is_some() {
            "AND KIYORA_SEARCH(t.title,t.performer,t.album,?2)=1"
        } else {
            "AND ?2 IS NULL"
        };
        let projection = if json { "t.json" } else { "t.track_id" };
        let sql = format!(
            "SELECT {projection} FROM {source} WHERE t.vault_id=?1 {search} {filter} {grams} ORDER BY {order} LIMIT ?5 OFFSET ?6"
        );
        let mut statement = self.connection.prepare_cached(&sql)?;
        let mut rows = statement.query(params![
            self.binding.vault_id.to_string(),
            query,
            cached,
            indexed,
            limit,
            offset
        ])?;
        let mut results = Vec::new();
        while let Some(row) = rows.next()? {
            crate::fuzzy::check_cancelled(cancelled)?;
            results.push(row.get(0)?);
        }
        crate::fuzzy::check_cancelled(cancelled)?;
        Ok(results)
    }

    pub fn catalog_track_ids(
        &self,
        album: Option<&str>,
        artist: &str,
    ) -> Result<Vec<Uuid>, DbError> {
        let sql = if album.is_some() {
            "SELECT track_id FROM tracks WHERE vault_id=?1 AND album=?2 AND COALESCE(NULLIF(json_extract(json,'$.metadata.album_artist'),''),performer)=?3 ORDER BY CAST(json_extract(json,'$.metadata.disc_number') AS INTEGER),CAST(json_extract(json,'$.metadata.track_number') AS INTEGER),title,track_id LIMIT 100001"
        } else {
            "SELECT track_id FROM tracks WHERE vault_id=?1 AND ?2 IS NULL AND performer=?3 ORDER BY album,CAST(json_extract(json,'$.metadata.disc_number') AS INTEGER),CAST(json_extract(json,'$.metadata.track_number') AS INTEGER),title,track_id LIMIT 100001"
        };
        let mut statement = self.connection.prepare(sql)?;
        statement
            .query_map(
                params![self.binding.vault_id.to_string(), album, artist],
                |row| row.get::<_, String>(0),
            )?
            .map(|row| Uuid::parse_str(&row?).map_err(|_| DbError::Corrupt))
            .collect()
    }

    pub fn favorite_track_ids(&self, set_name: &str) -> Result<Vec<Uuid>, DbError> {
        let mut statement = self.connection.prepare(
            "SELECT t.track_id FROM effective_favorites f JOIN tracks t ON t.vault_id=f.vault_id AND t.track_id=f.track_id WHERE f.vault_id=?1 AND f.set_name=?2 ORDER BY t.title,t.track_id LIMIT 100001",
        )?;
        statement
            .query_map(
                params![self.binding.vault_id.to_string(), set_name],
                |row| row.get::<_, String>(0),
            )?
            .map(|row| Uuid::parse_str(&row?).map_err(|_| DbError::Corrupt))
            .collect()
    }

    /// Check a page of membership with a single indexed SQL statement.
    /// The input order (including duplicate track IDs) is preserved, and no
    /// other favorite rows or Track JSON documents are read.
    pub fn favorite_membership(&self, set_name: &str, ids: &[Uuid]) -> Result<Vec<bool>, DbError> {
        if ids.len() > 500 || set_name.len() > 1024 {
            return Err(DbError::Schema);
        }
        if ids.is_empty() {
            return Ok(Vec::new());
        }
        let serialized =
            serde_json::to_string(&ids.iter().map(ToString::to_string).collect::<Vec<_>>())?;
        let mut statement = self.connection.prepare(
            "SELECT EXISTS(
                SELECT 1 FROM effective_favorites f
                WHERE f.vault_id=?1 AND f.set_name=?2 AND f.track_id=j.value
             ) FROM json_each(?3) j ORDER BY CAST(j.key AS INTEGER)",
        )?;
        statement
            .query_map(
                params![self.binding.vault_id.to_string(), set_name, serialized],
                |row| row.get::<_, bool>(0),
            )?
            .collect::<Result<Vec<_>, _>>()
            .map_err(DbError::from)
    }
    /// One indexed batch for a visible queue page, preserving occurrence order
    /// and missing-track positions. Repeated track IDs are decoded just once.
    pub fn tracks_by_ids(&self, ids: &[Uuid]) -> Result<Vec<Option<Track>>, DbError> {
        if ids.is_empty() {
            return Ok(Vec::new());
        }
        let encoded = serde_json::to_string(ids)?;
        let mut statement = self.connection.prepare(
            "SELECT track_id,json FROM tracks WHERE vault_id=?1 \
             AND track_id IN (SELECT value FROM json_each(?2))",
        )?;
        let mut known = std::collections::BTreeMap::new();
        for row in statement
            .query_map(params![self.binding.vault_id.to_string(), encoded], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
            })?
        {
            let (id, raw) = row?;
            known.insert(
                Uuid::parse_str(&id).map_err(|_| DbError::Corrupt)?,
                serde_json::from_str::<Track>(&raw)?,
            );
        }
        Ok(ids.iter().map(|id| known.get(id).cloned()).collect())
    }
    /// Resolve queue membership with the composite (vault_id, track_id) index.
    /// No tracks or receipts are deserialized, and duplicate IDs are returned once.
    pub fn existing_track_ids(
        &self,
        ids: &[Uuid],
    ) -> Result<std::collections::BTreeSet<Uuid>, DbError> {
        if ids.is_empty() {
            return Ok(std::collections::BTreeSet::new());
        }
        let encoded = serde_json::to_string(ids)?;
        let mut statement = self.connection.prepare(
            "SELECT track_id FROM tracks WHERE vault_id=?1 AND track_id IN (SELECT value FROM json_each(?2))",
        )?;
        let rows = statement
            .query_map(params![self.binding.vault_id.to_string(), encoded], |row| {
                row.get::<_, String>(0)
            })?;
        rows.map(|row| Uuid::parse_str(&row?).map_err(|_| DbError::Corrupt))
            .collect()
    }

    /// Exact catalog membership, distinct from full-text search. Filtering before
    /// pagination keeps albums and artists complete in large libraries.
    pub fn catalog_tracks(
        &self,
        album: Option<&str>,
        artist: &str,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<Track>, DbError> {
        let sql = if album.is_some() {
            "SELECT json FROM tracks WHERE vault_id=?1 AND album=?2 AND COALESCE(NULLIF(json_extract(json,'$.metadata.album_artist'),''),performer)=?3 ORDER BY CAST(json_extract(json,'$.metadata.disc_number') AS INTEGER),CAST(json_extract(json,'$.metadata.track_number') AS INTEGER),title,track_id LIMIT ?4 OFFSET ?5"
        } else {
            "SELECT json FROM tracks WHERE vault_id=?1 AND ?2 IS NULL AND performer=?3 ORDER BY album,CAST(json_extract(json,'$.metadata.disc_number') AS INTEGER),CAST(json_extract(json,'$.metadata.track_number') AS INTEGER),title,track_id LIMIT ?4 OFFSET ?5"
        };
        let mut statement = self.connection.prepare(sql)?;
        let rows = statement.query_map(
            params![
                self.binding.vault_id.to_string(),
                album,
                artist,
                limit.clamp(1, 500),
                offset
            ],
            |row| row.get::<_, String>(0),
        )?;
        rows.map(|row| serde_json::from_str(&row?).map_err(DbError::from))
            .collect()
    }

    /// Indexed lookup for player/editor details; never loads the whole projection.
    pub fn track(&self, id: Uuid) -> Result<Option<Track>, DbError> {
        let raw: Option<String> = self
            .connection
            .query_row(
                "SELECT json FROM tracks WHERE vault_id=?1 AND track_id=?2",
                params![self.binding.vault_id.to_string(), id.to_string()],
                |row| row.get(0),
            )
            .optional()?;
        raw.map(|json| serde_json::from_str(&json).map_err(DbError::from))
            .transpose()
    }

    pub fn has_applied_operation(&self, op: Uuid) -> Result<bool, DbError> {
        Ok(self.connection.query_row(
            "SELECT EXISTS(SELECT 1 FROM applied_events WHERE vault_id=?1 AND op_id=?2)",
            params![self.binding.vault_id.to_string(), op.to_string()],
            |row| row.get(0),
        )?)
    }
    pub fn local_settings(
        &self,
        prefix: &str,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<(String, String)>, DbError> {
        let mut statement = self.connection.prepare("SELECT key,value FROM local_settings WHERE substr(key,1,length(?1))=?1 ORDER BY key LIMIT ?2 OFFSET ?3")?;
        Ok(statement
            .query_map(params![prefix, limit.clamp(1, 500), offset], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })?
            .collect::<Result<_, _>>()?)
    }
    /// Reads one consistent playlist and pages its domain order. Receipts and
    /// unrelated tracks are never loaded for a playlist detail query.
    pub fn playlist_detail(
        &self,
        id: Uuid,
        offset: u32,
        limit: u32,
    ) -> Result<Option<PlaylistDetail>, DbError> {
        self.playlist_search(id, "", offset, limit)
    }
    /// Read one playlist's complete ordered track IDs, including duplicate
    /// occurrences, without materializing every unrelated track or receipt in
    /// the vault. This is the source for Play Playlist queue creation.
    pub fn playlist_track_ids(&self, id: Uuid) -> Result<Option<Vec<Uuid>>, DbError> {
        let tx = self.connection.unchecked_transaction()?;
        let vault = self.binding.vault_id.to_string();
        let raw: Option<String> = tx
            .query_row(
                "SELECT json FROM playlists WHERE vault_id=?1 AND playlist_id=?2",
                params![vault, id.to_string()],
                |row| row.get(0),
            )
            .optional()?;
        let Some(raw) = raw else {
            return Ok(None);
        };
        let playlist: Playlist = serde_json::from_str(&raw)?;
        if playlist.playlist_id != id {
            return Err(DbError::Schema);
        }
        let mut statement = tx.prepare(
            "SELECT track_id FROM playlist_positions WHERE vault_id=?1 AND playlist_id=?2 ORDER BY position",
        )?;
        let tracks = statement
            .query_map(params![vault, id.to_string()], |r| r.get::<_, String>(0))?
            .map(|row| Uuid::parse_str(&row?).map_err(|_| DbError::Corrupt))
            .collect::<Result<Vec<_>, _>>()?;
        drop(statement);
        tx.commit()?;
        Ok(Some(tracks))
    }
    pub fn playlist_search(
        &self,
        id: Uuid,
        query: &str,
        offset: u32,
        limit: u32,
    ) -> Result<Option<PlaylistDetail>, DbError> {
        let tx = self.connection.unchecked_transaction()?;
        let vault = self.binding.vault_id.to_string();
        let raw: Option<String> = tx
            .query_row(
                "SELECT json FROM playlists WHERE vault_id=?1 AND playlist_id=?2",
                params![vault, id.to_string()],
                |r| r.get(0),
            )
            .optional()?;
        let Some(raw) = raw else {
            return Ok(None);
        };
        let playlist = serde_json::from_str(&raw)?;
        let query = query.trim();
        // Always filter BEFORE LIMIT/OFFSET. The position is the index in the
        // complete reducer order, so a searched result keeps stable move IDs.
        // A three-character term selects index candidates. The final
        // Unicode-aware check supports mixed fields and shorter fragments.
        let mut values = vec![Value::Text(vault.clone()), Value::Text(id.to_string())];
        let filter = if query.is_empty() {
            String::new()
        } else {
            values.push(Value::Text(query.to_string()));
            let (source, indexed, grams) = indexed_track_source(Some(query), 4);
            values.push(indexed.map_or(Value::Null, Value::Text));
            format!(
                " AND ordered.track_id IN (SELECT t.track_id FROM {source} WHERE t.vault_id=?1 {grams} AND KIYORA_SEARCH(t.title,t.performer,t.album,?3)=1)"
            )
        };
        let count_sql = format!(
            "SELECT COUNT(*) FROM playlist_positions ordered WHERE ordered.vault_id=?1 AND ordered.playlist_id=?2{filter}"
        );
        let total: i64 = tx.query_row(&count_sql, params_from_iter(values.iter()), |r| r.get(0))?;
        let limit_index = values.len() + 1;
        let offset_index = limit_index + 1;
        let page_sql = format!(
            // Force SQLite to apply the index-backed OFFSET/LIMIT *before*
            // joining and decoding track metadata. Without MATERIALIZED the
            // planner can probe a track row for every skipped playlist entry.
            "WITH page AS MATERIALIZED ( \
               SELECT ordered.vault_id, ordered.playlist_id, ordered.position, ordered.entry_id, ordered.track_id \
               FROM playlist_positions ordered \
               WHERE ordered.vault_id=?1 AND ordered.playlist_id=?2{filter} \
               ORDER BY ordered.position LIMIT ?{limit_index} OFFSET ?{offset_index} \
             ) \
             SELECT page.position, entry.json, track.json, \
                (SELECT prev.entry_id FROM playlist_positions prev \
                    WHERE prev.vault_id=page.vault_id AND prev.playlist_id=page.playlist_id AND prev.position=page.position-2), \
                (SELECT next.entry_id FROM playlist_positions next \
                    WHERE next.vault_id=page.vault_id AND next.playlist_id=page.playlist_id AND next.position=page.position+1) \
            FROM page \
            JOIN playlist_entries entry ON entry.vault_id=page.vault_id AND entry.entry_id=page.entry_id \
            JOIN tracks track ON track.vault_id=page.vault_id AND track.track_id=page.track_id \
            ORDER BY page.position"
        );
        values.push(Value::Integer(i64::from(limit.clamp(1, 500))));
        values.push(Value::Integer(i64::from(offset)));
        let mut statement = tx.prepare(&page_sql)?;
        let rows = statement
            .query_map(params_from_iter(values.iter()), |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, Option<String>>(3)?,
                    r.get::<_, Option<String>>(4)?,
                ))
            })?
            .collect::<Result<Vec<_>, _>>()?;
        drop(statement);
        let mut items = Vec::with_capacity(rows.len());
        for (position, entry, track, previous, next) in rows {
            items.push(PlaylistItem {
                entry: serde_json::from_str(&entry)?,
                track: serde_json::from_str(&track)?,
                position: u32::try_from(position).map_err(|_| DbError::Schema)?,
                move_up_after: previous
                    .map(|id| Uuid::parse_str(&id).map_err(|_| DbError::Corrupt))
                    .transpose()?,
                next_entry_id: next
                    .map(|id| Uuid::parse_str(&id).map_err(|_| DbError::Corrupt))
                    .transpose()?,
            });
        }
        tx.commit()?;
        Ok(Some(PlaylistDetail {
            playlist,
            total: u64::try_from(total).map_err(|_| DbError::Schema)?,
            offset,
            items,
        }))
    }

    pub fn shared_settings(&self) -> Result<SharedSettings, DbError> {
        let raw: String = self.connection.query_row(
            "SELECT settings_json FROM vaults WHERE vault_id=?1",
            [self.binding.vault_id.to_string()],
            |r| r.get(0),
        )?;
        Ok(serde_json::from_str(&raw)?)
    }
    pub fn favorite_sets(&self, offset: u32, limit: u32) -> Result<Vec<String>, DbError> {
        let mut stmt = self.connection.prepare("SELECT DISTINCT set_name FROM effective_favorites WHERE vault_id=?1 ORDER BY set_name LIMIT ?2 OFFSET ?3")?;
        Ok(stmt
            .query_map(
                params![
                    self.binding.vault_id.to_string(),
                    limit.clamp(1, 500),
                    offset
                ],
                |r| r.get(0),
            )?
            .collect::<Result<_, _>>()?)
    }
    pub fn favorites(&self, set_name: &str, offset: u32, limit: u32) -> Result<TrackPage, DbError> {
        let tx = self.connection.unchecked_transaction()?;
        let vault = self.binding.vault_id.to_string();
        let total = tx.query_row(
            "SELECT count(*) FROM effective_favorites WHERE vault_id=?1 AND set_name=?2",
            params![vault, set_name],
            |r| count(r, 0),
        )?;
        let mut stmt = tx.prepare("SELECT t.json FROM effective_favorites f JOIN tracks t ON t.vault_id=f.vault_id AND t.track_id=f.track_id WHERE f.vault_id=?1 AND f.set_name=?2 ORDER BY t.title,t.track_id LIMIT ?3 OFFSET ?4")?;
        let mut tracks = Vec::new();
        for row in stmt.query_map(params![vault, set_name, limit.clamp(1, 500), offset], |r| {
            r.get::<_, String>(0)
        })? {
            tracks.push(serde_json::from_str(&row?)?);
        }
        drop(stmt);
        tx.commit()?;
        Ok(TrackPage {
            total,
            offset,
            tracks,
        })
    }
    pub fn albums(
        &self,
        query: &str,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<AlbumSummary>, DbError> {
        let (source, indexed, grams) = indexed_track_source(Some(query), 5);
        let sql = format!(
            "SELECT t.album, COALESCE(NULLIF(json_extract(t.json,'$.metadata.album_artist'),''),t.performer) AS artist, count(*) FROM {source} WHERE t.vault_id=?1 AND t.album<>'' AND KIYORA_SEARCH(t.album,'','',?2)=1 {grams} GROUP BY t.album,artist ORDER BY CASE WHEN KIYORA_FOLD(t.album)=KIYORA_FOLD(?2) THEN 0 WHEN instr(KIYORA_FOLD(t.album),KIYORA_FOLD(?2))=1 THEN 1 ELSE 2 END,t.album,artist LIMIT ?3 OFFSET ?4"
        );
        let mut stmt = self.connection.prepare(&sql)?;
        Ok(stmt
            .query_map(
                params![
                    self.binding.vault_id.to_string(),
                    query,
                    limit.clamp(1, 500),
                    offset,
                    indexed
                ],
                |r| {
                    Ok(AlbumSummary {
                        title: r.get(0)?,
                        artist: r.get(1)?,
                        track_count: count(r, 2)?,
                    })
                },
            )?
            .collect::<Result<_, _>>()?)
    }
    pub fn artists(
        &self,
        query: &str,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<ArtistSummary>, DbError> {
        let (source, indexed, grams) = indexed_track_source(Some(query), 5);
        let sql = format!(
            "SELECT t.performer,count(*) FROM {source} WHERE t.vault_id=?1 AND t.performer<>'' AND KIYORA_SEARCH(t.performer,'','',?2)=1 {grams} GROUP BY t.performer ORDER BY CASE WHEN KIYORA_FOLD(t.performer)=KIYORA_FOLD(?2) THEN 0 WHEN instr(KIYORA_FOLD(t.performer),KIYORA_FOLD(?2))=1 THEN 1 ELSE 2 END,t.performer LIMIT ?3 OFFSET ?4"
        );
        let mut stmt = self.connection.prepare(&sql)?;
        Ok(stmt
            .query_map(
                params![
                    self.binding.vault_id.to_string(),
                    query,
                    limit.clamp(1, 500),
                    offset,
                    indexed
                ],
                |r| {
                    Ok(ArtistSummary {
                        name: r.get(0)?,
                        track_count: count(r, 1)?,
                    })
                },
            )?
            .collect::<Result<_, _>>()?)
    }
}

fn count(row: &rusqlite::Row<'_>, column: usize) -> rusqlite::Result<u64> {
    let value: i64 = row.get(column)?;
    u64::try_from(value).map_err(|error| {
        rusqlite::Error::FromSqlConversionFailure(
            column,
            rusqlite::types::Type::Integer,
            Box::new(error),
        )
    })
}

/// Local, read-only accounting; no Telegram completeness is inferred from it.
#[derive(Debug, Clone, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct ProjectionDiagnostics {
    pub generation: u64,
    pub cursor: String,
    pub snapshot_barrier: String,
    pub database_bytes: u64,
    pub active_tracks: u64,
    pub active_playlists: u64,
    pub playlist_entries: u64,
    pub uncovered_events: u64,
    pub pending_commands: u64,
    pub gc_plans: Vec<GcPlanSummary>,
}
#[derive(Debug, Clone, Serialize, Deserialize, schemars::JsonSchema)]
pub struct GcPlanSummary {
    pub plan_id: Uuid,
    pub status: String,
}
impl Database {
    pub fn diagnostics(&self) -> Result<ProjectionDiagnostics, DbError> {
        let tx = self.connection.unchecked_transaction()?;
        let vault = self.binding.vault_id.to_string();
        let (generation, cursor, barrier) = tx.query_row(
            "SELECT v.generation,s.cursor,s.barrier_id FROM vaults v JOIN sync_state s USING(vault_id) WHERE vault_id=?1",
            [&vault], |row| Ok((count(row,0)?, row.get::<_,i64>(1)?, row.get::<_,i64>(2)?)))?;
        let counts = |query: &str| tx.query_row(query, [&vault], |row| count(row, 0));
        let active_tracks = counts("SELECT count(*) FROM tracks WHERE vault_id=?1")?;
        let active_playlists = counts("SELECT count(*) FROM playlists WHERE vault_id=?1")?;
        let playlist_entries = counts("SELECT count(*) FROM playlist_entries WHERE vault_id=?1")?;
        let uncovered_events = tx.query_row(
            "SELECT count(*) FROM applied_events WHERE vault_id=?1 AND message_id>?2",
            params![vault, barrier],
            |row| count(row, 0),
        )?;
        let pending_commands = counts(
            "SELECT count(*) FROM inflight_commands WHERE vault_id=?1 AND status NOT IN ('APPLIED','REJECTED_BY_REDUCER','TELEGRAM_ERROR')",
        )?;
        let pages: u64 = tx.query_row("PRAGMA page_count", [], |row| count(row, 0))?;
        let page_size: u64 = tx.query_row("PRAGMA page_size", [], |row| count(row, 0))?;
        let mut statement = tx.prepare(
            "SELECT plan_id,status FROM gc_plans WHERE vault_id=?1 ORDER BY rowid DESC LIMIT 100",
        )?;
        let rows = statement.query_map([vault], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })?;
        let mut gc_plans = Vec::new();
        for row in rows {
            let (id, status) = row?;
            gc_plans.push(GcPlanSummary {
                plan_id: Uuid::parse_str(&id).map_err(|_| DbError::Corrupt)?,
                status: serde_json::from_str(&status)?,
            });
        }
        drop(statement);
        tx.commit()?;
        Ok(ProjectionDiagnostics {
            generation,
            cursor: cursor.to_string(),
            snapshot_barrier: barrier.to_string(),
            database_bytes: pages.checked_mul(page_size).ok_or(DbError::Corrupt)?,
            active_tracks,
            active_playlists,
            playlist_entries,
            uncovered_events,
            pending_commands,
            gc_plans,
        })
    }
    /// One revision per playlist, including its ordered entry content. Deleted
    /// playlists disappear from this map so observers can invalidate them too.
    pub fn playlist_revisions(&self) -> Result<std::collections::BTreeMap<Uuid, String>, DbError> {
        use sha2::Digest;
        let tx = self.connection.unchecked_transaction()?;
        let mut revisions = std::collections::BTreeMap::<Uuid, sha2::Sha256>::new();
        let mut statement = tx.prepare(
            "SELECT playlist_id,json FROM playlists WHERE vault_id=?1 ORDER BY playlist_id",
        )?;
        for row in statement.query_map([self.binding.vault_id.to_string()], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
        })? {
            let (id, json) = row?;
            let mut digest = sha2::Sha256::new();
            digest.update(json.as_bytes());
            revisions.insert(Uuid::parse_str(&id).map_err(|_| DbError::Corrupt)?, digest);
        }
        drop(statement);
        let mut statement = tx.prepare("SELECT playlist_id,json FROM playlist_entries WHERE vault_id=?1 ORDER BY playlist_id,entry_id")?;
        for row in statement.query_map([self.binding.vault_id.to_string()], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
        })? {
            let (id, json) = row?;
            let id = Uuid::parse_str(&id).map_err(|_| DbError::Corrupt)?;
            let digest = revisions.get_mut(&id).ok_or(DbError::Corrupt)?;
            digest.update([0]);
            digest.update(json.as_bytes());
        }
        drop(statement);
        tx.commit()?;
        Ok(revisions
            .into_iter()
            .map(|(id, digest)| (id, hex::encode(digest.finalize())))
            .collect())
    }
    pub fn command_revisions(&self) -> Result<Vec<crate::Command>, DbError> {
        let mut statement = self
            .connection
            .prepare("SELECT op_id FROM inflight_commands WHERE vault_id=?1 ORDER BY op_id")?;
        let mut result = Vec::new();
        for row in statement.query_map([self.binding.vault_id.to_string()], |row| {
            row.get::<_, String>(0)
        })? {
            let id = Uuid::parse_str(&row?).map_err(|_| DbError::Corrupt)?;
            result.push(self.command(id)?.ok_or(DbError::Corrupt)?);
        }
        Ok(result)
    }
    /// Explicit pending intent view. The authoritative track/playlist queries
    /// continue to expose only real server revisions.
    pub fn pending_local_edits(&self) -> Result<Vec<crate::Command>, DbError> {
        let tx = self.connection.unchecked_transaction()?;
        let mut statement = tx.prepare(
            "SELECT op_id FROM pending_edit_intents WHERE vault_id=?1 ORDER BY sequence",
        )?;
        let ids = statement
            .query_map([self.binding.vault_id.to_string()], |r| {
                r.get::<_, String>(0)
            })?
            .collect::<Result<Vec<_>, _>>()?;
        drop(statement);
        let mut commands = Vec::with_capacity(ids.len());
        for id in ids {
            commands.push(
                self.command(Uuid::parse_str(&id).map_err(|_| DbError::Corrupt)?)?
                    .ok_or(DbError::Corrupt)?,
            );
        }
        tx.commit()?;
        Ok(commands)
    }
}
