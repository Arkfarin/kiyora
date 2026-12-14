use super::{BridgeError, auth::Operation, id, invalid, runtime};
use vault_core::{ApiError, ErrorCode, LocalQuery, LocalResponse};

pub async fn catalog_tracks(
    session_id: String,
    album: Option<String>,
    artist: String,
    offset: u32,
    limit: u32,
) -> Result<Vec<super::Track>, BridgeError> {
    page(&artist, limit)?;
    if album.as_ref().is_some_and(|v| v.len() > 1024) {
        return Err(invalid());
    }
    let state = runtime().await?;
    let session = id(&session_id)?;
    let reader = state.backend.local_reader(session).await?;
    let mut tracks = reader
        .catalog_tracks(album, artist, offset, limit)
        .await
        .map_err(ApiError::from)?;
    let overlay = crate::local_overlay::LocalOverlay::load(&reader).await?;
    for track in &mut tracks {
        overlay.track(track);
    }
    state.backend.local_reader(session).await?;
    Ok(tracks.into_iter().map(Into::into).collect())
}

pub async fn play_playlist(
    session_id: String,
    playlist_id: String,
    position: u32,
) -> Result<super::Queue, BridgeError> {
    Ok(runtime()
        .await?
        .backend
        .queue_playlist(id(&session_id)?, id(&playlist_id)?, position, true)
        .await?
        .into())
}

pub async fn play_library_context(
    session_id: String,
    query: Option<String>,
    downloaded_only: bool,
    sort: super::TrackSort,
    selected_track_id: Option<String>,
) -> Result<super::Queue, BridgeError> {
    page(query.as_deref().unwrap_or_default(), 1)?;
    let sort = match sort {
        super::TrackSort::Existing => vault_db::TrackSort::Existing,
        super::TrackSort::Title => vault_db::TrackSort::Title,
        super::TrackSort::Artist => vault_db::TrackSort::Artist,
        super::TrackSort::Album => vault_db::TrackSort::Album,
    };
    Ok(runtime()
        .await?
        .backend
        .queue_library(
            id(&session_id)?,
            query,
            downloaded_only,
            sort,
            selected_track_id.as_deref().map(id).transpose()?,
            true,
        )
        .await?
        .into())
}

pub async fn play_catalog_context(
    session_id: String,
    album: Option<String>,
    artist: String,
    selected_track_id: Option<String>,
) -> Result<super::Queue, BridgeError> {
    page(&artist, 1)?;
    page(album.as_deref().unwrap_or_default(), 1)?;
    Ok(runtime()
        .await?
        .backend
        .queue_catalog(
            id(&session_id)?,
            album,
            artist,
            selected_track_id.as_deref().map(id).transpose()?,
            true,
        )
        .await?
        .into())
}

pub async fn play_favorites_context(
    session_id: String,
    set_name: String,
    selected_track_id: Option<String>,
) -> Result<super::Queue, BridgeError> {
    page(&set_name, 1)?;
    Ok(runtime()
        .await?
        .backend
        .queue_favorites(
            id(&session_id)?,
            set_name,
            selected_track_id.as_deref().map(id).transpose()?,
            true,
        )
        .await?
        .into())
}

pub async fn play_listening_history_context(
    session_id: String,
    selected_track_id: Option<String>,
) -> Result<super::Queue, BridgeError> {
    Ok(runtime()
        .await?
        .backend
        .queue_listening_history(
            id(&session_id)?,
            selected_track_id.as_deref().map(id).transpose()?,
            true,
        )
        .await?
        .into())
}

/// Device-local, real completed listens; no generated recommendations.
pub async fn recently_played(
    session_id: String,
    limit: u32,
) -> Result<Vec<super::Track>, BridgeError> {
    page("", limit)?;
    let runtime = runtime().await?;
    let session = id(&session_id)?;
    let reader = runtime.backend.local_reader(session).await?;
    let history = reader.listening_history().await.map_err(ApiError::from)?;
    let overlay = crate::local_overlay::LocalOverlay::load(&reader).await?;
    // Fetch rows in indexed batches so a home section never issues one
    // SQLite/FRB roundtrip per listening-history entry. Ignore tracks removed
    // from the library and preserve recency among the surviving entries.
    let mut tracks = Vec::new();
    let ids = history
        .into_iter()
        .map(|entry| entry.track_id)
        .collect::<Vec<_>>();
    for window in ids.chunks(64) {
        let details = reader
            .tracks_by_ids(window.to_vec())
            .await
            .map_err(ApiError::from)?;
        for mut track in details.into_iter().flatten() {
            overlay.track(&mut track);
            tracks.push(track.into());
            if tracks.len() >= limit as usize {
                runtime.backend.local_reader(session).await?;
                return Ok(tracks);
            }
        }
    }
    runtime.backend.local_reader(session).await?;
    Ok(tracks)
}

#[derive(Debug, Clone)]
pub struct Artwork {
    pub mime_type: String,
    pub digest: String,
    pub bytes: Vec<u8>,
}
impl From<vault_core::ArtworkData> for Artwork {
    fn from(a: vault_core::ArtworkData) -> Self {
        Self {
            mime_type: a.mime_type,
            digest: a.sha256,
            bytes: a.bytes,
        }
    }
}
#[derive(Debug, Clone)]
pub struct ArtworkPath {
    pub path: String,
    pub digest: String,
    pub mime_type: String,
    pub side: u32,
}

/// Optional, bounded, local-only amplitude envelope. No remote downloads.
pub async fn cached_waveform(
    session_id: String,
    track_id: String,
    operation: &Operation,
) -> Result<Option<Vec<f32>>, BridgeError> {
    Ok(runtime()
        .await?
        .backend
        .cached_waveform(id(&session_id)?, id(&track_id)?, &operation.token)
        .await?)
}

pub async fn artwork_path(
    session_id: String,
    track_id: String,
    side: u32,
    operation: &Operation,
) -> Result<Option<ArtworkPath>, BridgeError> {
    Ok(runtime()
        .await?
        .backend
        .artwork_file(id(&session_id)?, id(&track_id)?, side, &operation.token)
        .await?
        .map(|cover| ArtworkPath {
            path: cover.path,
            digest: cover.digest,
            mime_type: cover.mime_type,
            side: cover.side,
        }))
}
pub async fn artwork(
    session_id: String,
    track_id: String,
    operation: &Operation,
) -> Result<Option<Artwork>, BridgeError> {
    Ok(runtime()
        .await?
        .backend
        .artwork(id(&session_id)?, id(&track_id)?, &operation.token)
        .await?
        .map(Into::into))
}
pub async fn playlist_artwork(
    session_id: String,
    playlist_id: String,
    operation: &Operation,
) -> Result<Option<Artwork>, BridgeError> {
    Ok(runtime()
        .await?
        .backend
        .playlist_artwork(id(&session_id)?, id(&playlist_id)?, &operation.token)
        .await?
        .map(Into::into))
}
#[derive(Debug, Clone)]
pub struct LyricLine {
    pub start_ms: Option<u64>,
    pub end_ms: Option<u64>,
    pub text: String,
}
#[derive(Debug, Clone)]
pub struct Lyrics {
    pub language: Option<String>,
    pub lines: Vec<LyricLine>,
}
impl From<vault_domain::LyricsDocument> for Lyrics {
    fn from(d: vault_domain::LyricsDocument) -> Self {
        Self {
            language: d.language,
            lines: d
                .lines
                .into_iter()
                .map(|l| LyricLine {
                    start_ms: l.start_ms,
                    end_ms: l.end_ms,
                    text: l.text,
                })
                .collect(),
        }
    }
}
/// Explicitly inspect the original audio's tags without changing library metadata.
pub async fn embedded_lyrics(
    session_id: String,
    track_id: String,
    operation: &Operation,
) -> Result<Option<Lyrics>, BridgeError> {
    Ok(runtime()
        .await?
        .backend
        .embedded_lyrics(id(&session_id)?, id(&track_id)?, &operation.token)
        .await?
        .map(Into::into))
}

pub async fn lyrics(
    session_id: String,
    track_id: String,
    operation: &Operation,
) -> Result<Option<Lyrics>, BridgeError> {
    Ok(runtime()
        .await?
        .backend
        .lyrics(id(&session_id)?, id(&track_id)?, &operation.token)
        .await?
        .map(Into::into))
}

/// A user's own text or timing correction. These records live in local SQLite
/// under the profile lock, outside both the Telegram vault and provider cache.
#[derive(Debug, Clone)]
pub struct UserLyricsRecord {
    pub track_id: String,
    pub format: String,
    pub text: String,
    pub source: String,
    pub fetched_at_ms: i64,
    pub offset_ms: i32,
    pub source_url: Option<String>,
    pub attribution: Option<String>,
    pub license: Option<String>,
}

impl TryFrom<UserLyricsRecord> for vault_db::UserLyrics {
    type Error = ApiError;

    fn try_from(value: UserLyricsRecord) -> Result<Self, Self::Error> {
        let result = Self {
            track_id: uuid::Uuid::parse_str(&value.track_id)
                .map_err(|_| ApiError::new(ErrorCode::InvalidInput))?,
            format: value.format,
            text: value.text,
            source: value.source,
            fetched_at_ms: value.fetched_at_ms,
            offset_ms: value.offset_ms,
            source_url: value.source_url,
            attribution: value.attribution,
            license: value.license,
        };
        result
            .validate()
            .map_err(|_| ApiError::new(ErrorCode::InvalidInput))?;
        Ok(result)
    }
}

impl From<vault_db::UserLyrics> for UserLyricsRecord {
    fn from(value: vault_db::UserLyrics) -> Self {
        Self {
            track_id: value.track_id.to_string(),
            format: value.format,
            text: value.text,
            source: value.source,
            fetched_at_ms: value.fetched_at_ms,
            offset_ms: value.offset_ms,
            source_url: value.source_url,
            attribution: value.attribution,
            license: value.license,
        }
    }
}

pub async fn read_user_lyrics(
    session_id: String,
    track_id: String,
) -> Result<Option<UserLyricsRecord>, BridgeError> {
    let session = id(&session_id)?;
    let track = id(&track_id)?;
    let state = runtime().await?;
    let record = state
        .backend
        .user_lyrics_io(session, move |path| {
            vault_db::UserLyricsStore::open(path)?
                .read(track)
                .map_err(ApiError::from)
        })
        .await?;
    Ok(record.map(Into::into))
}

pub async fn save_user_lyrics(
    session_id: String,
    record: UserLyricsRecord,
) -> Result<(), BridgeError> {
    let session = id(&session_id)?;
    let record = vault_db::UserLyrics::try_from(record)?;
    let state = runtime().await?;
    state
        .backend
        .user_lyrics_io(session, move |path| {
            vault_db::UserLyricsStore::open(path)?
                .put(&record)
                .map_err(ApiError::from)
        })
        .await?;
    Ok(())
}

pub async fn remove_user_lyrics(session_id: String, track_id: String) -> Result<(), BridgeError> {
    let session = id(&session_id)?;
    let track = id(&track_id)?;
    let state = runtime().await?;
    state
        .backend
        .user_lyrics_io(session, move |path| {
            vault_db::UserLyricsStore::open(path)?
                .remove(track)
                .map_err(ApiError::from)
        })
        .await?;
    Ok(())
}

/// Idempotent legacy JSON import: replay after a process crash cannot
/// overwrite a newer manual edit. The whole collection is one transaction.
pub async fn import_user_lyrics(
    session_id: String,
    records: Vec<UserLyricsRecord>,
) -> Result<(), BridgeError> {
    if records.len() > 4096 {
        return Err(invalid());
    }
    let session = id(&session_id)?;
    let records = records
        .into_iter()
        .map(vault_db::UserLyrics::try_from)
        .collect::<Result<Vec<_>, _>>()?;
    let state = runtime().await?;
    state
        .backend
        .user_lyrics_io(session, move |path| {
            vault_db::UserLyricsStore::open(path)?
                .import_legacy(&records)
                .map_err(ApiError::from)
        })
        .await?;
    Ok(())
}
/// Validate and normalize a local cover before freezing an import request.
/// This uses the same bounded decoder as metadata commits, without uploading.
///
/// # Errors
/// Returns InvalidInput for corrupt, unsupported or oversized artwork.
pub fn prepare_artwork(bytes: Vec<u8>) -> Result<Artwork, BridgeError> {
    let artwork = vault_media::artwork(&bytes, None).map_err(ApiError::from)?;
    Ok(Artwork {
        mime_type: artwork.mime_type,
        digest: artwork.sha256,
        bytes: artwork.bytes,
    })
}

/// Existing parser retains LRC/SRT/WebVTT timestamps and leaves plain text untimed.
pub fn parse_lyrics(text: String, format: String) -> Result<Lyrics, BridgeError> {
    Ok(vault_media::parse_lyrics(&text, &format)
        .map_err(ApiError::from)?
        .into())
}
#[derive(Debug, Clone)]
pub struct Album {
    pub title: String,
    pub artist: String,
    pub track_count: u64,
}
#[derive(Debug, Clone)]
pub struct Artist {
    pub name: String,
    pub track_count: u64,
}
fn page(query: &str, limit: u32) -> Result<(), BridgeError> {
    if query.len() > 1024 || limit == 0 || limit > 500 {
        return Err(invalid());
    }
    Ok(())
}
pub async fn albums(
    session_id: String,
    query: String,
    offset: u32,
    limit: u32,
) -> Result<Vec<Album>, BridgeError> {
    page(&query, limit)?;
    match runtime()
        .await?
        .backend
        .query(
            id(&session_id)?,
            LocalQuery::Albums {
                query,
                offset,
                limit,
            },
        )
        .await?
    {
        LocalResponse::Albums(items) => Ok(items
            .into_iter()
            .map(|a| Album {
                title: a.title,
                artist: a.artist,
                track_count: a.track_count,
            })
            .collect()),
        _ => Err(ApiError::new(ErrorCode::Internal).into()),
    }
}
pub async fn artists(
    session_id: String,
    query: String,
    offset: u32,
    limit: u32,
) -> Result<Vec<Artist>, BridgeError> {
    page(&query, limit)?;
    match runtime()
        .await?
        .backend
        .query(
            id(&session_id)?,
            LocalQuery::Artists {
                query,
                offset,
                limit,
            },
        )
        .await?
    {
        LocalResponse::Artists(items) => Ok(items
            .into_iter()
            .map(|a| Artist {
                name: a.name,
                track_count: a.track_count,
            })
            .collect()),
        _ => Err(ApiError::new(ErrorCode::Internal).into()),
    }
}
#[derive(Debug, Clone)]
pub struct Playlist {
    pub id: String,
    pub title: String,
    pub revision: String,
    pub artwork_digest: Option<String>,
}
pub async fn playlists(
    session_id: String,
    query: Option<String>,
    offset: u32,
    limit: u32,
) -> Result<Vec<Playlist>, BridgeError> {
    page(query.as_deref().unwrap_or_default(), limit)?;
    let state = runtime().await?;
    let session = id(&session_id)?;
    let reader = state.backend.local_reader(session).await?;
    let mut playlists = reader
        .playlists(query, offset, limit)
        .await
        .map_err(ApiError::from)?;
    let overlay = crate::local_overlay::LocalOverlay::load(&reader).await?;
    for playlist in &mut playlists {
        overlay.playlist(playlist);
    }
    state.backend.local_reader(session).await?;
    Ok(playlists
        .into_iter()
        .map(|p| Playlist {
            id: p.playlist_id.to_string(),
            title: p.title,
            revision: p.updated_order.to_string(),
            artwork_digest: p.artwork.map(|a| a.sha256),
        })
        .collect())
}

#[derive(Debug, Clone)]
pub struct Metadata {
    pub title: String,
    pub artist: String,
    pub album: String,
    pub album_artist: String,
    pub duration_ms: u64,
    pub year: u32,
    pub genre: String,
    pub track_number: u32,
    pub track_total: u32,
    pub disc_number: u32,
    pub bitrate: u32,
    pub codec: String,
    pub composer: String,
    pub comment: String,
    pub copyright: String,
    pub publisher: String,
    pub language: String,
    pub artwork_digest: Option<String>,
    pub lyrics_digest: Option<String>,
}
impl From<vault_domain::Metadata> for Metadata {
    fn from(m: vault_domain::Metadata) -> Self {
        Self {
            title: m.title,
            artist: m.performer,
            album: m.album,
            album_artist: m.album_artist,
            duration_ms: m.duration_ms,
            year: m.year,
            genre: m.genre,
            track_number: m.track_number,
            track_total: m.track_total,
            disc_number: m.disc_number,
            bitrate: m.bitrate,
            codec: m.codec,
            composer: m.composer,
            comment: m.comment,
            copyright: m.copyright,
            publisher: m.publisher,
            language: m.language,
            artwork_digest: m.artwork.map(|a| a.sha256),
            lyrics_digest: m.lyrics.map(|l| l.sha256),
        }
    }
}
#[derive(Debug, Clone)]
pub struct Source {
    pub id: String,
    pub digest: Option<String>,
    pub size_bytes: Option<u64>,
}
#[derive(Debug, Clone)]
pub struct TrackDetail {
    pub id: String,
    pub revision: String,
    pub metadata: Metadata,
    pub preferred_source_id: Option<String>,
    pub sources: Vec<Source>,
}
impl From<vault_domain::Track> for TrackDetail {
    fn from(track: vault_domain::Track) -> Self {
        Self {
            id: track.track_id.to_string(),
            revision: track.updated_order.to_string(),
            metadata: track.metadata.into(),
            preferred_source_id: track.preferred_source_id.map(|v| v.to_string()),
            sources: track
                .sources
                .into_values()
                .map(|source| Source {
                    id: source.source_id.to_string(),
                    digest: source.sha256,
                    size_bytes: source.size_bytes,
                })
                .collect(),
        }
    }
}
pub async fn track(
    session_id: String,
    track_id: String,
) -> Result<Option<TrackDetail>, BridgeError> {
    let state = runtime().await?;
    let session = id(&session_id)?;
    let reader = state.backend.local_reader(session).await?;
    let mut track = reader.track(id(&track_id)?).await.map_err(ApiError::from)?;
    let overlay = crate::local_overlay::LocalOverlay::load(&reader).await?;
    if let Some(track) = &mut track {
        overlay.track(track);
    }
    state.backend.local_reader(session).await?;
    Ok(track.map(Into::into))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn artwork_preflight_rejects_corrupt_and_oversized_input_without_a_session() {
        for bytes in [
            Vec::new(),
            b"not an image".to_vec(),
            vec![0; 8 * 1024 * 1024 + 1],
        ] {
            assert_eq!(prepare_artwork(bytes).unwrap_err().code, "InvalidInput");
        }
    }
}
