//! Local listening statistics; independent of external provider consent.
use super::{BridgeError, Track, id, runtime};
use vault_core::{ApiError, ErrorCode};

#[derive(Debug, Clone, Default)]
pub struct SmartPlaylistRules {
    pub genre: Option<String>,
    pub artist: Option<String>,
    pub min_duration_ms: Option<u64>,
    pub max_duration_ms: Option<u64>,
    pub min_plays: Option<u64>,
    pub last_listened_since_ms: Option<u64>,
    pub favorite_set: Option<String>,
    pub offline_only: bool,
}

impl From<SmartPlaylistRules> for vault_sync::SmartRules {
    fn from(r: SmartPlaylistRules) -> Self {
        Self {
            genre: r.genre,
            artist: r.artist,
            min_duration_ms: r.min_duration_ms,
            max_duration_ms: r.max_duration_ms,
            min_plays: r.min_plays,
            last_listened_since_ms: r.last_listened_since_ms,
            favorite_set: r.favorite_set,
            offline_only: r.offline_only,
        }
    }
}

#[derive(Debug, Clone)]
pub struct SmartPlaylistPage {
    pub tracks: Vec<Track>,
    /// Continue even if tracks is empty; this is the raw catalogue cursor.
    pub next_offset: Option<u32>,
    /// Play rules use a bounded legacy history (up to 1000 distinct tracks).
    pub play_history_bounded: bool,
    /// True means the raw scan reached its safety bound, not catalogue exhaustion.
    pub scan_limit_reached: bool,
}

impl From<vault_core::SmartPlaylistResult> for SmartPlaylistPage {
    fn from(page: vault_core::SmartPlaylistResult) -> Self {
        Self {
            tracks: page.tracks.into_iter().map(Into::into).collect(),
            next_offset: page.next_offset,
            play_history_bounded: page.play_history_bounded,
            scan_limit_reached: page.scan_limit_reached,
        }
    }
}

/// Rules evaluate committed projection metadata, not pending local edits.
pub async fn smart_playlist(
    session_id: String,
    rules: SmartPlaylistRules,
    offset: u32,
    limit: u32,
) -> Result<SmartPlaylistPage, BridgeError> {
    let state = runtime().await?;
    let page = state
        .backend
        .smart_playlist(id(&session_id)?, rules.into(), offset, limit)
        .await?;
    if state.closed.is_cancelled() {
        return Err(ApiError::new(ErrorCode::Closed).into());
    }
    Ok(page.into())
}

#[derive(Debug, Clone, Copy)]
pub enum WrappedPeriod {
    Week,
    Month,
    Year,
    AllTime,
}

impl From<WrappedPeriod> for vault_sync::WrappedPeriod {
    fn from(period: WrappedPeriod) -> Self {
        match period {
            WrappedPeriod::Week => Self::Week,
            WrappedPeriod::Month => Self::Month,
            WrappedPeriod::Year => Self::Year,
            WrappedPeriod::AllTime => Self::AllTime,
        }
    }
}

#[derive(Debug, Clone)]
pub struct WrappedTrack {
    pub track_id: String,
    pub title: Option<String>,
    pub artist: Option<String>,
    pub plays: u64,
}

#[derive(Debug, Clone)]
pub struct WrappedGroup {
    pub name: String,
    pub plays: u64,
}

impl From<vault_sync::WrappedGroup> for WrappedGroup {
    fn from(group: vault_sync::WrappedGroup) -> Self {
        Self {
            name: group.name,
            plays: group.plays,
        }
    }
}

#[derive(Debug, Clone)]
pub struct WrappedDay {
    pub day_start_ms: u64,
    pub plays: u64,
}

#[derive(Debug, Clone)]
pub struct KiyoraWrapped {
    pub from_ms: u64,
    pub through_ms: u64,
    pub total_plays: u64,
    pub unique_tracks: u64,
    pub top_tracks: Vec<WrappedTrack>,
    pub top_artists: Vec<WrappedGroup>,
    pub top_albums: Vec<WrappedGroup>,
    pub top_genres: Vec<WrappedGroup>,
    /// UTC days with recorded plays, at most the most recent 366 recorded days.
    pub activity_by_day: Vec<WrappedDay>,
    pub day_activity_truncated: bool,
    /// None means no recorded occurrences, not a complete legacy history.
    pub earliest_recorded_ms: Option<u64>,
}

impl From<vault_sync::Wrapped> for KiyoraWrapped {
    fn from(report: vault_sync::Wrapped) -> Self {
        Self {
            from_ms: report.from_ms,
            through_ms: report.through_ms,
            total_plays: report.total_plays,
            unique_tracks: report.unique_tracks,
            top_tracks: report
                .top_tracks
                .into_iter()
                .map(|track| WrappedTrack {
                    track_id: track.track_id.to_string(),
                    title: track.title,
                    artist: track.artist,
                    plays: track.plays,
                })
                .collect(),
            top_artists: report.top_artists.into_iter().map(Into::into).collect(),
            top_albums: report.top_albums.into_iter().map(Into::into).collect(),
            top_genres: report.top_genres.into_iter().map(Into::into).collect(),
            activity_by_day: report
                .activity_by_day
                .into_iter()
                .map(|day| WrappedDay {
                    day_start_ms: day.day_start_ms,
                    plays: day.plays,
                })
                .collect(),
            day_activity_truncated: report.day_activity_truncated,
            earliest_recorded_ms: report.earliest_recorded_ms,
        }
    }
}

/// Rolling 7/30/365-day or all-time report ending at the device UTC clock.
/// No synthetic statistics or external lookups are performed.
pub async fn kiyora_wrapped(
    session_id: String,
    period: WrappedPeriod,
    top: u32,
) -> Result<KiyoraWrapped, BridgeError> {
    let state = runtime().await?;
    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(|_| ApiError::new(ErrorCode::Internal))?
        .as_millis();
    let now_ms = u64::try_from(now_ms).map_err(|_| ApiError::new(ErrorCode::Internal))?;
    let report = state
        .backend
        .wrapped(id(&session_id)?, period.into(), now_ms, top)
        .await?;
    if state.closed.is_cancelled() {
        return Err(ApiError::new(ErrorCode::Closed).into());
    }
    Ok(report.into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_scan_page_preserves_continuation_and_history_limitation() {
        let page = SmartPlaylistPage::from(vault_core::SmartPlaylistResult::from(
            vault_sync::SmartPage {
                tracks: vec![],
                next_offset: Some(256),
                play_history_bounded: true,
            },
        ));
        assert!(page.tracks.is_empty());
        assert_eq!(page.next_offset, Some(256));
        assert!(page.play_history_bounded);
        assert!(!page.scan_limit_reached);
        let capped = SmartPlaylistPage::from(vault_core::SmartPlaylistResult::from(
            vault_sync::SmartPage {
                tracks: vec![],
                next_offset: Some(100_001),
                play_history_bounded: false,
            },
        ));
        assert_eq!(capped.next_offset, None);
        assert!(capped.scan_limit_reached);
    }

    #[test]
    fn wrapped_preserves_unknown_labels_and_missing_coverage() {
        let report = KiyoraWrapped::from(vault_sync::Wrapped {
            from_ms: 0,
            through_ms: 100,
            total_plays: 0,
            unique_tracks: 0,
            top_tracks: vec![],
            top_artists: vec![],
            top_albums: vec![],
            top_genres: vec![],
            activity_by_day: vec![],
            day_activity_truncated: false,
            earliest_recorded_ms: None,
        });
        assert_eq!(report.total_plays, 0);
        assert_eq!(report.earliest_recorded_ms, None);
        assert!(report.top_tracks.is_empty());
        assert!(report.top_albums.is_empty());
        assert!(report.activity_by_day.is_empty());
        assert!(!report.day_activity_truncated);
    }
}
