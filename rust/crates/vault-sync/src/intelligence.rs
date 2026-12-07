//! Device-local smart playlists and listening summaries. No shared mutations.
use crate::{ProjectionReader, SyncError};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use uuid::Uuid;
use vault_db::{Database, DbError};
use vault_domain::Track;

const PAGE: u32 = 256;
const MAX_EVENTS: u32 = 100_000;
const DAY: u64 = 86_400_000;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct SmartRules {
    pub genre: Option<String>,
    pub artist: Option<String>,
    pub min_duration_ms: Option<u64>,
    pub max_duration_ms: Option<u64>,
    pub min_plays: Option<u64>,
    pub last_listened_since_ms: Option<u64>,
    pub favorite_set: Option<String>,
    pub offline_only: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SmartPage {
    pub tracks: Vec<Track>,
    /// Raw library offset, not matched row count. Empty pages can have a continuation.
    pub next_offset: Option<u32>,
    /// Legacy per-track history is bounded to 1000 tracks.
    pub play_history_bounded: bool,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub enum WrappedPeriod {
    Week,
    Month,
    Year,
    AllTime,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WrappedTrack {
    pub track_id: Uuid,
    pub title: Option<String>,
    pub artist: Option<String>,
    pub plays: u64,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WrappedGroup {
    pub name: String,
    pub plays: u64,
}
/// UTC calendar day containing only recorded qualified plays.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WrappedDay {
    pub day_start_ms: u64,
    pub plays: u64,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Wrapped {
    pub from_ms: u64,
    pub through_ms: u64,
    pub total_plays: u64,
    pub unique_tracks: u64,
    pub top_tracks: Vec<WrappedTrack>,
    pub top_artists: Vec<WrappedGroup>,
    pub top_albums: Vec<WrappedGroup>,
    pub top_genres: Vec<WrappedGroup>,
    /// Last 366 UTC activity days with a recorded qualified play. Omitted
    /// zero-listening days are zero, never estimated from missing events.
    pub activity_by_day: Vec<WrappedDay>,
    /// Some older recorded days do not fit the bounded activity response.
    pub day_activity_truncated: bool,
    /// Old receipts lack timestamps; summaries cover only the new occurrence ledger.
    pub earliest_recorded_ms: Option<u64>,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Occurrence {
    track_id: Uuid,
    playback_id: Uuid,
    at_ms: u64,
}
fn prefix(db: &Database) -> String {
    format!("wrapped.v1:{}:", db.binding().vault_id.simple())
}

// All keys are point lookups on local_settings' primary key. The head is the
// only journal: its pending event is durable before any page/receipt mutation.
// Full pages are immutable; readers can snapshot the head and read only the
// committed prefix of the last page without holding the projection writer.
#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Head {
    committed: u64,
    pending: Option<Occurrence>,
}
fn head_key(db: &Database) -> String {
    format!("{}head", prefix(db))
}
fn page_key(db: &Database, index: u64) -> String {
    format!("{}page:{index}", prefix(db))
}
fn receipt_key(db: &Database, id: Uuid) -> String {
    format!("{}receipt:{}", prefix(db), id.simple())
}
fn load_head(db: &Database) -> Result<Head, DbError> {
    let Some(raw) = db.local_setting(&head_key(db))? else {
        return Ok(Head::default());
    };
    if raw.len() > 512 {
        return Err(DbError::Corrupt);
    }
    let head: Head = serde_json::from_str(&raw)?;
    if head.pending.is_some_and(|e| !valid_event(e)) {
        return Err(DbError::Corrupt);
    }
    Ok(head)
}
fn valid_event(event: Occurrence) -> bool {
    !event.track_id.is_nil() && !event.playback_id.is_nil()
}
fn load_page(db: &Database, index: u64) -> Result<Vec<Occurrence>, DbError> {
    let Some(raw) = db.local_setting(&page_key(db, index))? else {
        return Ok(Vec::new());
    };
    if raw.len() > 64 * 1024 {
        return Err(DbError::Corrupt);
    }
    let entries: Vec<Occurrence> = serde_json::from_str(&raw)?;
    if entries.len() > PAGE as usize || entries.iter().any(|e| !valid_event(*e)) {
        return Err(DbError::Corrupt);
    }
    Ok(entries)
}
fn save_head(db: &mut Database, head: &Head) -> Result<(), DbError> {
    db.set_local_setting(&head_key(db), &serde_json::to_string(head)?)
}
fn load_receipt(db: &Database, playback: Uuid) -> Result<Option<u64>, DbError> {
    db.local_setting(&receipt_key(db, playback))?
        .map(|raw| raw.parse::<u64>().map_err(|_| DbError::Corrupt))
        .transpose()
}
fn recover(db: &mut Database, head: &mut Head) -> Result<(), DbError> {
    let Some(event) = head.pending else {
        return Ok(());
    };
    let ordinal = head.committed;
    let next = ordinal.checked_add(1).ok_or(DbError::Schema)?;
    let index = ordinal / u64::from(PAGE);
    let position = (ordinal % u64::from(PAGE)) as usize;
    let mut page = load_page(db, index)?;
    if page.len() == position {
        page.push(event);
        db.set_local_setting(&page_key(db, index), &serde_json::to_string(&page)?)?;
    } else if page.len() != position + 1 || page.get(position) != Some(&event) {
        return Err(DbError::Corrupt);
    }
    match load_receipt(db, event.playback_id)? {
        None => db.set_local_setting(&receipt_key(db, event.playback_id), &ordinal.to_string())?,
        Some(existing) if existing == ordinal => {}
        Some(_) => return Err(DbError::Corrupt),
    }
    // The legacy writer commits its own receipt and aggregate in one SQLite
    // transaction. Replaying after interruption is safe.
    db.record_completed_play(event.track_id, event.playback_id, event.at_ms)?;
    head.committed = next;
    head.pending = None;
    save_head(db, head)
}
pub(crate) async fn repair_pending(reader: &ProjectionReader) -> Result<(), SyncError> {
    if !reader
        .read(|db| Ok(load_head(db)?.pending.is_some()))
        .await?
    {
        return Ok(());
    }
    let db = reader.db.clone();
    tokio::task::spawn_blocking(move || {
        let mut db = db.lock().map_err(|_| SyncError::Worker)?;
        let mut head = load_head(&db)?;
        recover(&mut db, &mut head)?;
        Ok(())
    })
    .await
    .map_err(|_| SyncError::Worker)?
}

/// Accept the real qualified event durably, then complete an idempotent append.
/// A pending event is included once in Wrapped even after an interrupted write.
/// Old receipts are never retroactively assigned a timestamp.
pub(crate) fn record(
    db: &mut Database,
    track_id: Uuid,
    playback_id: Uuid,
    at_ms: u64,
) -> Result<(), DbError> {
    if track_id.is_nil() || playback_id.is_nil() {
        return Err(DbError::Schema);
    }
    let event = Occurrence {
        track_id,
        playback_id,
        at_ms,
    };
    let mut head = load_head(db)?;
    recover(db, &mut head)?;
    if let Some(ordinal) = load_receipt(db, playback_id)? {
        if ordinal >= head.committed {
            return Err(DbError::Corrupt);
        }
        let page = load_page(db, ordinal / u64::from(PAGE))?;
        let existing = page
            .get((ordinal % u64::from(PAGE)) as usize)
            .ok_or(DbError::Corrupt)?;
        if existing.playback_id != playback_id {
            return Err(DbError::Corrupt);
        }
        if existing.track_id != track_id {
            return Err(DbError::CommandCollision);
        }
        return db.record_completed_play(existing.track_id, existing.playback_id, existing.at_ms);
    }
    let legacy = format!(
        "listening.receipt.v1:{}:{}",
        db.binding().vault_id.simple(),
        playback_id.simple()
    );
    if db.local_setting(&legacy)?.is_some()
        || db
            .listening_history()?
            .iter()
            .any(|e| e.last_playback_id == playback_id)
    {
        return db.record_completed_play(track_id, playback_id, at_ms);
    }
    head.pending = Some(event);
    save_head(db, &head)?;
    recover(db, &mut head)
}

fn matches_text(value: &str, expected: &Option<String>) -> bool {
    expected
        .as_ref()
        .is_none_or(|s| value.trim().to_lowercase() == s.trim().to_lowercase())
}
fn valid_rules(r: &SmartRules) -> bool {
    [&r.genre, &r.artist, &r.favorite_set].iter().all(|s| {
        s.as_ref()
            .is_none_or(|s| !s.trim().is_empty() && s.len() <= 512)
    }) && r
        .min_duration_ms
        .zip(r.max_duration_ms)
        .is_none_or(|(min, max)| min <= max)
}
impl ProjectionReader {
    /// Bounded SQL page; all predicates are ANDed. Complete cache keys come
    /// from the live cache manager, never from the obsolete cache_entries table.
    pub async fn smart_playlist(
        &self,
        rules: SmartRules,
        cached_keys: Option<Vec<String>>,
        offset: u32,
        limit: u32,
    ) -> Result<SmartPage, SyncError> {
        if !valid_rules(&rules)
            || !(1..=PAGE).contains(&limit)
            || offset > MAX_EVENTS
            || (rules.offline_only && cached_keys.is_none())
            || cached_keys.as_ref().is_some_and(|keys| {
                keys.len() > MAX_EVENTS as usize || keys.iter().any(|key| key.len() > 80)
            })
        {
            return Err(DbError::Schema.into());
        }
        if rules.min_plays.is_some() || rules.last_listened_since_ms.is_some() {
            repair_pending(self).await?;
        }
        self.read(move |db| {
            let tracks = db.filtered_library(
                None,
                if rules.offline_only {
                    cached_keys.as_deref()
                } else {
                    None
                },
                vault_db::TrackSort::Existing,
                offset,
                limit,
            )?;
            let next_offset = (tracks.len() == limit as usize).then(|| offset + limit);
            let ids: Vec<_> = tracks.iter().map(|t| t.track_id).collect();
            let favorites = rules
                .favorite_set
                .as_ref()
                .map(|s| db.favorite_membership(s, &ids))
                .transpose()?;
            let needs_history = rules.min_plays.is_some() || rules.last_listened_since_ms.is_some();
            let history: HashMap<_, _> = if needs_history {
                db.listening_history()?
                    .into_iter()
                    .map(|e| (e.track_id, e))
                    .collect()
            } else {
                HashMap::new()
            };
            let tracks = tracks
                .into_iter()
                .enumerate()
                .filter_map(|(i, t)| {
                    let m = &t.metadata;
                    let entry = history.get(&t.track_id);
                    let matches = matches_text(&m.genre, &rules.genre)
                        && matches_text(&m.performer, &rules.artist)
                        && ((rules.min_duration_ms.is_none() && rules.max_duration_ms.is_none())
                            || m.duration_ms > 0)
                        && rules.min_duration_ms.is_none_or(|n| m.duration_ms >= n)
                        && rules.max_duration_ms.is_none_or(|n| m.duration_ms <= n)
                        && rules
                            .min_plays
                            .is_none_or(|n| entry.map_or(0, |e| e.completed_plays) >= n)
                        && rules
                            .last_listened_since_ms
                            .is_none_or(|n| entry.is_some_and(|e| e.last_played_ms >= n))
                        && favorites.as_ref().is_none_or(|f| f[i]);
                    matches.then_some(t)
                })
                .collect();
            Ok(SmartPage {
                tracks,
                next_offset,
                play_history_bounded: needs_history,
            })
        })
        .await
    }

    /// Rolling UTC 7/30/365-day windows; inclusive start and end. No synthetic
    /// history, no remote calls, and bounded ledger reads. Current metadata is
    /// used for labels; deleted tracks remain in the totals.
    pub async fn wrapped(
        &self,
        period: WrappedPeriod,
        now_ms: u64,
        top: u32,
    ) -> Result<Wrapped, SyncError> {
        if !(1..=50).contains(&top) {
            return Err(DbError::Schema.into());
        }
        let from_ms = match period {
            WrappedPeriod::Week => now_ms.saturating_sub(7 * DAY),
            WrappedPeriod::Month => now_ms.saturating_sub(30 * DAY),
            WrappedPeriod::Year => now_ms.saturating_sub(365 * DAY),
            WrappedPeriod::AllTime => 0,
        };
        self.read(move |db| {
            let head = load_head(db)?;
            if head
                .committed
                .saturating_add(u64::from(head.pending.is_some()))
                > u64::from(MAX_EVENTS)
            {
                return Err(DbError::Schema);
            }
            let mut counts: BTreeMap<Uuid, u64> = BTreeMap::new();
            let mut activity: BTreeMap<u64, u64> = BTreeMap::new();
            let mut earliest = None::<u64>;
            let mut seen = std::collections::HashSet::new();
            let mut count = |event: Occurrence| -> Result<(), DbError> {
                if !seen.insert(event.playback_id) {
                    return Err(DbError::Corrupt);
                }
                if event.at_ms <= now_ms {
                    earliest = Some(earliest.map_or(event.at_ms, |n| n.min(event.at_ms)));
                }
                if (from_ms..=now_ms).contains(&event.at_ms) {
                    *counts.entry(event.track_id).or_default() += 1;
                    *activity.entry(event.at_ms / DAY * DAY).or_default() += 1;
                }
                Ok(())
            };
            for index in 0..head.committed.div_ceil(u64::from(PAGE)) {
                let page = load_page(db, index)?;
                let expected =
                    (head.committed - index * u64::from(PAGE)).min(u64::from(PAGE)) as usize;
                if page.len() < expected {
                    return Err(DbError::Corrupt);
                }
                // The last page may grow after we captured the head.
                for event in page.into_iter().take(expected) {
                    count(event)?;
                }
            }
            if let Some(event) = head.pending {
                count(event)?;
            }
            let total_plays = counts.values().sum();
            let unique_tracks = counts.len() as u64;
            let ids: Vec<_> = counts.keys().copied().collect();
            let mut tracks = Vec::with_capacity(ids.len());
            let mut artists = BTreeMap::new();
            let mut albums = BTreeMap::new();
            let mut genres = BTreeMap::new();
            for chunk in ids.chunks(PAGE as usize) {
                for (id, track) in chunk.iter().zip(db.tracks_by_ids(chunk)?) {
                    let plays = counts[id];
                    let (title, artist) = if let Some(track) = track {
                        let m = track.metadata;
                        add_group(&mut artists, &m.performer, plays);
                        if !m.album.trim().is_empty() {
                            let credited_to = if m.album_artist.trim().is_empty() {
                                &m.performer
                            } else {
                                &m.album_artist
                            };
                            let album = if credited_to.trim().is_empty() {
                                m.album.clone()
                            } else {
                                format!("{} — {}", credited_to.trim(), m.album.trim())
                            };
                            add_group(&mut albums, &album, plays);
                        }
                        add_group(&mut genres, &m.genre, plays);
                        (Some(m.title), Some(m.performer))
                    } else {
                        (None, None)
                    };
                    tracks.push(WrappedTrack {
                        track_id: *id,
                        title,
                        artist,
                        plays,
                    });
                }
            }
            tracks.sort_by_key(|t| (std::cmp::Reverse(t.plays), t.track_id));
            tracks.truncate(top as usize);
            let day_activity_truncated = activity.len() > 366;
            // Keep the most recent recorded days. For old libraries the
            // response remains bounded and the UI can disclose truncation.
            let mut activity_by_day: Vec<_> = activity
                .into_iter()
                .rev()
                .take(366)
                .map(|(day_start_ms, plays)| WrappedDay {
                    day_start_ms,
                    plays,
                })
                .collect();
            activity_by_day.reverse();
            Ok(Wrapped {
                from_ms,
                through_ms: now_ms,
                total_plays,
                unique_tracks,
                top_tracks: tracks,
                top_artists: top_groups(artists, top),
                top_albums: top_groups(albums, top),
                top_genres: top_groups(genres, top),
                activity_by_day,
                day_activity_truncated,
                earliest_recorded_ms: earliest,
            })
        })
        .await
    }
}
fn add_group(groups: &mut BTreeMap<String, (String, u64)>, name: &str, plays: u64) {
    let name = name.trim();
    if name.is_empty() {
        return;
    }
    let group = groups
        .entry(name.to_lowercase())
        .or_insert_with(|| (name.to_owned(), 0));
    group.1 += plays;
}
fn top_groups(groups: BTreeMap<String, (String, u64)>, top: u32) -> Vec<WrappedGroup> {
    let mut groups: Vec<_> = groups
        .into_values()
        .map(|(name, plays)| WrappedGroup { name, plays })
        .collect();
    groups.sort_by(|a, b| b.plays.cmp(&a.plays).then_with(|| a.name.cmp(&b.name)));
    groups.truncate(top as usize);
    groups
}
