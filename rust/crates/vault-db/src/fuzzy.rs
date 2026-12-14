use crate::{Database, DbError};
use nucleo_matcher::{
    Config, Matcher, Utf32Str,
    pattern::{AtomKind, CaseMatching, Normalization, Pattern},
};
use rusqlite::{Connection, params};
use std::{
    cmp::Reverse,
    collections::BTreeSet,
    fmt::Write,
    sync::atomic::{AtomicBool, Ordering},
};
use uuid::Uuid;

// Independent of library size. The FTS postings select the candidates;
// only these bounded rows are decoded and passed to the matcher.
const CANDIDATES_PER_PASS: u32 = 256;
const MAX_FIELD_LENGTH: u32 = 512;
const MAX_VARIANTS: usize = 3;

fn gram_token(chars: &[char]) -> String {
    let mut token = String::from("g");
    for c in chars {
        // Fixed-width Unicode scalar encoding prevents token collisions and
        // makes punctuation/whitespace safe for the FTS query language.
        let _ = write!(token, "{:06x}", u32::from(*c));
    }
    token
}

pub(crate) fn register_search_functions(connection: &Connection) -> rusqlite::Result<()> {
    connection.create_scalar_function(
        "KIYORA_SHORT_GRAMS",
        3,
        rusqlite::functions::FunctionFlags::SQLITE_UTF8
            | rusqlite::functions::FunctionFlags::SQLITE_DETERMINISTIC,
        |ctx| {
            let mut grams = BTreeSet::new();
            for index in 0..3 {
                let field: String = ctx.get(index)?;
                let folded = field.to_lowercase().chars().collect::<Vec<_>>();
                for size in 1..=2 {
                    grams.extend(folded.windows(size).map(gram_token));
                }
            }
            Ok(grams.into_iter().collect::<Vec<_>>().join(" "))
        },
    )
}

/// Short terms are exact substrings in any individual field, including
/// punctuation. For a mixed query the trigram index is more selective.
pub(crate) fn short_query(query: &str) -> Option<String> {
    let tokens = query
        .split_whitespace()
        .map(|word| word.to_lowercase().chars().collect::<Vec<_>>())
        .map(|chars| {
            if chars.len() <= 2 {
                gram_token(&chars)
            } else {
                // Unicode lowercasing can expand a short user term.
                chars
                    .windows(2)
                    .map(gram_token)
                    .collect::<Vec<_>>()
                    .join(" AND ")
            }
        })
        .collect::<Vec<_>>();
    (!tokens.is_empty()).then(|| tokens.join(" AND "))
}

fn plain_fuzzy_query(query: &str) -> bool {
    let length = query.chars().filter(|c| c.is_alphanumeric()).count();
    (4..=64).contains(&length)
        && query
            .chars()
            .all(|c| c.is_alphanumeric() || c.is_whitespace())
        && query
            .split_whitespace()
            .all(|token| token.chars().count() >= 2)
}

pub(crate) fn fuzzy_query_eligible(query: &str) -> bool {
    plain_fuzzy_query(query)
        || (query.chars().any(|c| c.is_ascii_alphabetic())
            && query.chars().all(|c| {
                c.is_ascii_alphabetic()
                    || c.is_ascii_digit()
                    || c.is_whitespace()
                    || "[];',.".contains(c)
            })
            && keyboard_variant(query).is_some_and(|variant| plain_fuzzy_query(&variant)))
}

fn keyboard_variant(query: &str) -> Option<String> {
    const EN: &str = "qwertyuiop[]asdfghjkl;'zxcvbnm,.";
    const RU: &str = "йцукенгшщзхъфывапролджэячсмитьбю";
    let (from, to) = if query.chars().any(|c| c.is_ascii_alphabetic()) {
        (EN, RU)
    } else {
        (RU, EN)
    };
    let mut changed = false;
    let mapped = query
        .to_lowercase()
        .chars()
        .map(|c| {
            if let Some(index) = from.chars().position(|x| x == c) {
                changed = true;
                to.chars().nth(index).unwrap_or(c)
            } else {
                c
            }
        })
        .collect::<String>();
    changed.then_some(mapped)
}

const TRANSLIT: &[(char, &str)] = &[
    ('а', "a"),
    ('б', "b"),
    ('в', "v"),
    ('г', "g"),
    ('д', "d"),
    ('е', "e"),
    ('ё', "yo"),
    ('ж', "zh"),
    ('з', "z"),
    ('и', "i"),
    ('й', "y"),
    ('к', "k"),
    ('л', "l"),
    ('м', "m"),
    ('н', "n"),
    ('о', "o"),
    ('п', "p"),
    ('р', "r"),
    ('с', "s"),
    ('т', "t"),
    ('у', "u"),
    ('ф', "f"),
    ('х', "kh"),
    ('ц', "ts"),
    ('ч', "ch"),
    ('ш', "sh"),
    ('щ', "shch"),
    ('ъ', ""),
    ('ы', "y"),
    ('ь', ""),
    ('э', "e"),
    ('ю', "yu"),
    ('я', "ya"),
];

fn transliteration(query: &str) -> Option<String> {
    let lower = query.to_lowercase();
    if lower
        .chars()
        .any(|c| TRANSLIT.iter().any(|(ru, _)| *ru == c))
    {
        let mut result = String::new();
        for c in lower.chars() {
            if let Some((_, latin)) = TRANSLIT.iter().find(|(ru, _)| *ru == c) {
                result.push_str(latin);
            } else {
                result.push(c);
            }
        }
        return Some(result);
    }
    if !lower.chars().any(|c| c.is_ascii_alphabetic()) {
        return None;
    }
    let mut rest = lower.as_str();
    let mut result = String::new();
    while !rest.is_empty() {
        if let Some((ru, latin)) = TRANSLIT
            .iter()
            .filter(|(_, latin)| !latin.is_empty() && rest.starts_with(latin))
            .max_by_key(|(_, latin)| latin.len())
        {
            result.push(*ru);
            rest = &rest[latin.len()..];
        } else if let Some(c) = rest.chars().next() {
            result.push(c);
            rest = &rest[c.len_utf8()..];
        }
    }
    Some(result)
}

fn variants(query: &str) -> Vec<String> {
    let mut result = Vec::new();
    if plain_fuzzy_query(query) {
        result.push(query.to_lowercase());
    }
    for variant in [keyboard_variant(query), transliteration(query)]
        .into_iter()
        .flatten()
    {
        if plain_fuzzy_query(&variant) && !result.contains(&variant) {
            result.push(variant);
        }
    }
    result.truncate(MAX_VARIANTS);
    result
}

fn candidate_queries(query: &str) -> (String, String) {
    let mut singles = BTreeSet::new();
    let mut pairs = BTreeSet::new();
    for word in query.split_whitespace() {
        let chars = word.to_lowercase().chars().collect::<Vec<_>>();
        singles.extend(chars.windows(1).map(gram_token));
        pairs.extend(chars.windows(2).map(gram_token));
    }
    let all = singles.into_iter().collect::<Vec<_>>().join(" AND ");
    let adjacent = pairs.into_iter().collect::<Vec<_>>().join(" OR ");
    // Prefer candidates with adjacent characters, but still cover arbitrary
    // subsequences (e.g. strby -> Starboy) in a separate bounded pass.
    (format!("({all}) AND ({adjacent})"), all)
}

pub(crate) fn check_cancelled(cancelled: &AtomicBool) -> Result<(), DbError> {
    if cancelled.load(Ordering::Relaxed) {
        return Err(rusqlite::Error::SqliteFailure(
            rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_INTERRUPT),
            None,
        )
        .into());
    }
    Ok(())
}

impl Database {
    pub(crate) fn fuzzy_library_ids(
        &self,
        query: &str,
        cached_keys: Option<&[String]>,
    ) -> Result<Vec<Uuid>, DbError> {
        self.fuzzy_library_ids_cancellable(query, cached_keys, &AtomicBool::new(false))
    }

    pub(crate) fn fuzzy_library_ids_cancellable(
        &self,
        query: &str,
        cached_keys: Option<&[String]>,
        cancelled: &AtomicBool,
    ) -> Result<Vec<Uuid>, DbError> {
        check_cancelled(cancelled)?;
        if !fuzzy_query_eligible(query) {
            return Ok(Vec::new());
        }
        let vault = self.binding.vault_id.to_string();
        let cached = cached_keys.map(serde_json::to_string).transpose()?;
        // The filter is applied before LIMIT so an eligible downloaded track
        // cannot disappear behind uncached candidates. Source IDs must be live.
        let mut statement = self.connection.prepare_cached(
            "WITH candidates AS MATERIALIZED (
               SELECT g.vault_id,g.track_id FROM track_short_fts g
               WHERE track_short_fts MATCH ?5 AND g.vault_id=?1
               AND (?2 IS NULL OR g.track_id IN (
                 SELECT DISTINCT ctrack.track_id FROM json_each(?2) c
                 JOIN tracks ctrack ON ctrack.vault_id=?1 AND ctrack.track_id=substr(c.value,1,36)
                 JOIN json_each(ctrack.json,'$.sources') s
                   ON c.value=ctrack.track_id || ':' || s.key
               )) ORDER BY rank,g.rowid LIMIT ?4
             )
             SELECT t.track_id, substr(t.title,1,?3), substr(t.performer,1,?3), substr(t.album,1,?3)
             FROM candidates g CROSS JOIN tracks t
             ON t.vault_id=g.vault_id AND t.track_id=g.track_id",
        )?;
        let mut matcher = Matcher::new(Config::DEFAULT);
        let mut unicode = Vec::new();
        let mut input = String::new();
        let mut matches = std::collections::BTreeMap::new();
        for (variant_index, variant) in variants(query).into_iter().enumerate() {
            let pattern = Pattern::new(
                &variant,
                CaseMatching::Ignore,
                Normalization::Smart,
                AtomKind::Fuzzy,
            );
            let (adjacent, all) = candidate_queries(&variant);
            let mut visited = BTreeSet::new();
            for shortlist in [adjacent, all] {
                check_cancelled(cancelled)?;
                let mut rows = statement.query(params![
                    &vault,
                    cached,
                    MAX_FIELD_LENGTH,
                    CANDIDATES_PER_PASS,
                    shortlist
                ])?;
                while let Some(row) = rows.next()? {
                    check_cancelled(cancelled)?;
                    let (id, title, performer, album): (String, String, String, String) =
                        (row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?);
                    let id = Uuid::parse_str(&id).map_err(|_| DbError::Corrupt)?;
                    if !visited.insert(id) {
                        continue;
                    }
                    input.clear();
                    input.push_str(&title);
                    input.push(' ');
                    input.push_str(&performer);
                    input.push(' ');
                    input.push_str(&album);
                    if let Some(score) =
                        pattern.score(Utf32Str::new(&input, &mut unicode), &mut matcher)
                    {
                        let fields = [&title, &performer, &album].map(|s| s.to_lowercase());
                        let exact = variant
                            .split_whitespace()
                            .all(|term| fields.iter().any(|field| field.contains(term)));
                        let rank = (!exact, variant_index, Reverse(score), fields[0].clone(), id);
                        matches
                            .entry(id)
                            .and_modify(|previous| {
                                if rank < *previous {
                                    *previous = rank.clone();
                                }
                            })
                            .or_insert(rank);
                    }
                }
            }
        }
        let mut matches = matches.into_values().collect::<Vec<_>>();
        matches.sort_unstable();
        check_cancelled(cancelled)?;
        Ok(matches.into_iter().map(|(_, _, _, _, id)| id).collect())
    }

    /// The caller may interrupt active SQLite work on this connection. A
    /// lease must be retained until the query completes to avoid interrupting
    /// a subsequent unrelated operation on a pooled connection.
    pub fn search_interrupt_handle(&self) -> rusqlite::InterruptHandle {
        self.connection.get_interrupt_handle()
    }
}
