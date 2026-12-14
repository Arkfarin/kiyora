use crate::{Database, DbError};
use nucleo_matcher::{
    Config, Matcher, Utf32Str,
    pattern::{AtomKind, CaseMatching, Normalization, Pattern},
};
use rusqlite::params;
use std::cmp::Reverse;
use uuid::Uuid;

// FTS remains the only search for larger libraries or non-default sorts.
// Bound fallback work before decoding text or constructing a matcher.
const MAX_ROWS: u32 = 5_000;
const MAX_FIELD_LENGTH: u32 = 160;

pub(crate) fn fuzzy_query_eligible(query: &str) -> bool {
    let length = query.chars().filter(|c| c.is_alphanumeric()).count();
    (4..=64).contains(&length)
        && query
            .chars()
            .all(|c| c.is_alphanumeric() || c.is_whitespace())
        && query
            .split_whitespace()
            .all(|token| token.chars().count() >= 2)
}

impl Database {
    pub(crate) fn fuzzy_library_ids(
        &self,
        query: &str,
        cached_keys: Option<&[String]>,
    ) -> Result<Vec<Uuid>, DbError> {
        if !fuzzy_query_eligible(query) {
            return Ok(Vec::new());
        }
        let vault = self.binding.vault_id.to_string();
        let capped_count: u32 = self.connection.query_row(
            "SELECT count(*) FROM (SELECT 1 FROM tracks WHERE vault_id=?1 LIMIT ?2)",
            params![&vault, MAX_ROWS + 1],
            |row| row.get(0),
        )?;
        if capped_count > MAX_ROWS {
            return Ok(Vec::new());
        }
        let cached = cached_keys.map(serde_json::to_string).transpose()?;
        let mut statement = self.connection.prepare(
            "SELECT t.track_id, substr(t.title,1,?3), substr(t.performer,1,?3), substr(t.album,1,?3)
             FROM tracks t WHERE t.vault_id=?1
             AND (?2 IS NULL OR t.track_id IN (
               SELECT DISTINCT ctrack.track_id FROM json_each(?2) c
               JOIN tracks ctrack ON ctrack.vault_id=?1 AND ctrack.track_id=substr(c.value,1,36)
               JOIN json_each(ctrack.json,'$.sources') s
                 ON c.value=ctrack.track_id || ':' || s.key
             )) LIMIT ?4",
        )?;
        let mut rows = statement.query(params![&vault, cached, MAX_FIELD_LENGTH, MAX_ROWS])?;
        let pattern = Pattern::new(
            query,
            CaseMatching::Ignore,
            Normalization::Smart,
            AtomKind::Fuzzy,
        );
        let mut matcher = Matcher::new(Config::DEFAULT);
        let mut unicode = Vec::new();
        let mut input = String::new();
        let mut matches = Vec::new();
        while let Some(row) = rows.next()? {
            let (id, title, performer, album): (String, String, String, String) =
                (row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?);
            input.clear();
            // All terms may be split across the title, artist and album,
            // exactly like the indexed query.
            input.push_str(&title);
            input.push(' ');
            input.push_str(&performer);
            input.push(' ');
            input.push_str(&album);
            if let Some(score) = pattern.score(Utf32Str::new(&input, &mut unicode), &mut matcher) {
                matches.push((
                    Reverse(score),
                    title.to_lowercase(),
                    Uuid::parse_str(&id).map_err(|_| DbError::Corrupt)?,
                ));
            }
        }
        matches.sort_unstable();
        Ok(matches.into_iter().map(|(_, _, id)| id).collect())
    }
}
