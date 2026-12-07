//! On-demand public music metadata. Create one session per opted-in profile.
//! Never submit local filenames, Telegram identifiers or private tags.
mod providers;
mod scheduler;
pub use providers::HttpTransport;
pub use scheduler::Session;

use serde::{Deserialize, Serialize};
use std::{collections::HashSet, future::Future, pin::Pin, sync::Arc, time::Duration};
use uuid::Uuid;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum Provider {
    Lrclib,
    MusicBrainz,
    CoverArtArchive,
    Wikidata,
    Wikimedia,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Priority {
    Visible,
    Page,
    Current,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct TrackQuery {
    title: String,
    artist: String,
    album: Option<String>,
    duration_secs: u32,
}
impl TrackQuery {
    pub fn new(
        title: &str,
        artist: &str,
        album: Option<&str>,
        duration_secs: u32,
    ) -> Result<Self, Error> {
        if !(1..=86400).contains(&duration_secs) {
            return Err(Error::InvalidQuery);
        }
        Ok(Self {
            title: public_text(title)?,
            artist: public_text(artist)?,
            album: album.map(public_text).transpose()?,
            duration_secs,
        })
    }
}
fn public_text(s: &str) -> Result<String, Error> {
    let s = s.trim();
    let lower = s.to_ascii_lowercase();
    if s.is_empty()
        || s.len() > 512
        || s.chars().any(char::is_control)
        || s.contains("://")
        || s.contains('\\')
        || s.starts_with('/')
        || s.starts_with("~/")
        || s.contains("../")
        || s.matches('/').count() > 1
        || [
            ".mp3", ".flac", ".m4a", ".wav", ".ogg", ".opus", ".aac", ".aiff",
        ]
        .iter()
        .any(|suffix| lower.ends_with(suffix))
        || Uuid::parse_str(s).is_ok()
    {
        return Err(Error::InvalidQuery);
    }
    Ok(s.to_owned())
}
fn normalized(s: &str) -> String {
    s.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "String")]
pub struct WikidataId(String);
impl TryFrom<String> for WikidataId {
    type Error = Error;
    fn try_from(value: String) -> Result<Self, Error> {
        Self::parse(&value)
    }
}
impl WikidataId {
    pub fn parse(value: &str) -> Result<Self, Error> {
        let Some(rest) = value.strip_prefix('Q') else {
            return Err(Error::InvalidQuery);
        };
        if rest.is_empty()
            || rest.len() > 16
            || rest.starts_with('0')
            || !rest.bytes().all(|b| b.is_ascii_digit())
        {
            return Err(Error::InvalidQuery);
        }
        Ok(Self(value.to_owned()))
    }
    pub fn as_str(&self) -> &str {
        &self.0
    }
}
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "String")]
pub struct CommonsFile(String);
impl TryFrom<String> for CommonsFile {
    type Error = Error;
    fn try_from(value: String) -> Result<Self, Error> {
        Self::parse(&value)
    }
}
impl CommonsFile {
    pub fn parse(s: &str) -> Result<Self, Error> {
        let s = s.strip_prefix("File:").unwrap_or(s);
        if s.contains('/')
            || s.contains(':')
            || s.contains('#')
            || s.contains('?')
            || s.contains('|')
        {
            return Err(Error::InvalidQuery);
        }
        Ok(Self(public_text(s)?))
    }
    pub fn as_str(&self) -> &str {
        &self.0
    }
}
/// Public MusicBrainz artist identifier obtained from a matched recording.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize)]
pub struct ArtistId(Uuid);
impl ArtistId {
    pub fn as_uuid(self) -> Uuid {
        self.0
    }
}
/// Public MusicBrainz release identifier obtained from a matched recording.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize)]
pub struct ReleaseId(Uuid);
impl ReleaseId {
    pub fn as_uuid(self) -> Uuid {
        self.0
    }
}
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum Request {
    Lyrics(TrackQuery),
    LyricsCandidates(TrackQuery),
    Recording(TrackQuery),
    Artist(ArtistId),
    Cover(ReleaseId),
    Wikidata(WikidataId),
    Commons(CommonsFile),
}
impl Request {
    pub fn provider(&self) -> Provider {
        match self {
            Self::Lyrics(_) | Self::LyricsCandidates(_) => Provider::Lrclib,
            Self::Recording(_) | Self::Artist(_) => Provider::MusicBrainz,
            Self::Cover(_) => Provider::CoverArtArchive,
            Self::Wikidata(_) => Provider::Wikidata,
            Self::Commons(_) => Provider::Wikimedia,
        }
    }
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Source {
    pub provider: Provider,
    pub url: String,
    pub attribution: String,
    pub license: Option<String>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Lyrics {
    pub plain: Option<String>,
    pub synced: Option<String>,
    pub instrumental: bool,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LyricsCandidate {
    pub id: u64,
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub duration_ms: u64,
    pub lyrics: Lyrics,
    pub source: Source,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Recording {
    pub id: Uuid,
    pub title: String,
    pub artist: String,
    pub artist_id: Option<ArtistId>,
    pub release_id: Option<ReleaseId>,
    pub duration_ms: u64,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Artist {
    pub id: Uuid,
    pub name: String,
    pub disambiguation: Option<String>,
    pub country: Option<String>,
    pub wikidata: Option<WikidataId>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entity {
    pub label: Option<String>,
    pub description: Option<String>,
    pub commons_file: Option<CommonsFile>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CommonsImage {
    pub description_url: String,
    pub author: Option<String>,
    pub license: Option<String>,
    pub license_url: Option<String>,
    pub bytes: Vec<u8>,
    pub mime: String,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Data {
    Lyrics(Lyrics),
    LyricsCandidates(Vec<LyricsCandidate>),
    Recording(Recording),
    Artist(Artist),
    Cover { bytes: Vec<u8>, mime: String },
    Wikidata(Entity),
    Commons(CommonsImage),
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Match {
    pub source: Source,
    pub data: Data,
}
pub type Outcome = Result<Option<Arc<Match>>, Error>;
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum Error {
    #[error("invalid public metadata query")]
    InvalidQuery,
    #[error("provider disabled")]
    Disabled,
    #[error("profile session closed")]
    Closed,
    #[error("request cancelled")]
    Cancelled,
    #[error("no async runtime available")]
    RuntimeUnavailable,
    #[error("request queue full")]
    Busy,
    #[error("provider unavailable")]
    Network,
    #[error("provider rate limited")]
    RateLimited,
    #[error("invalid provider response")]
    InvalidResponse,
    #[error("provider response exceeds limits")]
    TooLarge,
    #[error("ambiguous metadata match")]
    Ambiguous,
}
#[derive(Debug, Clone)]
pub struct Config {
    pub enabled: HashSet<Provider>,
    pub positive_ttl: Duration,
    pub negative_ttl: Duration,
}
impl Default for Config {
    fn default() -> Self {
        Self {
            enabled: HashSet::new(),
            positive_ttl: Duration::from_secs(86400),
            negative_ttl: Duration::from_secs(900),
        }
    }
}
/// Injectable provider boundary; production uses HttpTransport. Errors never carry private metadata.
pub trait Transport: Send + Sync + 'static {
    fn fetch(&self, request: Request) -> Pin<Box<dyn Future<Output = Outcome> + Send + '_>>;
}
