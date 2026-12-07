//! Explicit, profile-scoped public music lookups. No Telegram or vault IDs
//! leave the process; only local track metadata is used to form requests.
use super::{BridgeError, id, runtime};
use std::{
    collections::HashSet,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
};
use tokio::sync::Mutex;
use uuid::Uuid;
use vault_core::{ApiError, Backend, ErrorCode};
use vault_music_intelligence as intelligence;

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct MusicIntelligenceSettings {
    pub lrclib: bool,
    pub music_brainz: bool,
    pub cover_art_archive: bool,
    pub wikidata: bool,
    pub wikimedia: bool,
}

impl MusicIntelligenceSettings {
    fn config(&self) -> intelligence::Config {
        let mut enabled = HashSet::new();
        if self.lrclib {
            enabled.insert(intelligence::Provider::Lrclib);
        }
        if self.music_brainz {
            enabled.insert(intelligence::Provider::MusicBrainz);
        }
        if self.cover_art_archive {
            enabled.insert(intelligence::Provider::CoverArtArchive);
        }
        if self.wikidata {
            enabled.insert(intelligence::Provider::Wikidata);
        }
        if self.wikimedia {
            enabled.insert(intelligence::Provider::Wikimedia);
        }
        intelligence::Config {
            enabled,
            ..Default::default()
        }
    }

    fn any(&self) -> bool {
        self.lrclib
            || self.music_brainz
            || self.cover_art_archive
            || self.wikidata
            || self.wikimedia
    }
}

#[derive(Debug, Clone, Copy)]
pub enum LookupPriority {
    Current,
    Page,
    Visible,
}

impl From<LookupPriority> for intelligence::Priority {
    fn from(value: LookupPriority) -> Self {
        match value {
            LookupPriority::Current => Self::Current,
            LookupPriority::Page => Self::Page,
            LookupPriority::Visible => Self::Visible,
        }
    }
}

#[derive(Debug, Clone)]
pub struct MusicIntelligenceStatus {
    pub configured: bool,
    pub enabled: bool,
    pub settings: MusicIntelligenceSettings,
}

#[derive(Debug, Clone)]
pub struct EnrichmentSource {
    pub provider: String,
    pub url: String,
    pub attribution: String,
    pub license: Option<String>,
}

impl From<intelligence::Source> for EnrichmentSource {
    fn from(value: intelligence::Source) -> Self {
        Self {
            provider: format!("{:?}", value.provider),
            url: value.url,
            attribution: value.attribution,
            license: value.license,
        }
    }
}

#[derive(Debug, Clone)]
pub struct ExternalLyrics {
    pub plain: Option<String>,
    pub synced: Option<String>,
    pub instrumental: bool,
    pub source: EnrichmentSource,
}

#[derive(Debug, Clone)]
pub struct ExternalLyricsCandidate {
    pub id: String,
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub duration_ms: u64,
    pub lyrics: ExternalLyrics,
}

#[derive(Debug, Clone)]
pub struct ExternalRecording {
    pub title: String,
    pub artist: String,
    pub duration_ms: u64,
    pub release_id: Option<String>,
    pub artist_id: Option<String>,
    pub source: EnrichmentSource,
}

#[derive(Debug, Clone)]
pub struct ExternalArtist {
    pub name: String,
    pub country: Option<String>,
    pub disambiguation: Option<String>,
    pub description: Option<String>,
    pub image: Option<Vec<u8>>,
    pub image_mime: Option<String>,
    pub image_author: Option<String>,
    pub image_license: Option<String>,
    pub image_license_url: Option<String>,
    pub source: EnrichmentSource,
}

#[derive(Debug, Clone)]
pub struct ExternalArtwork {
    pub bytes: Vec<u8>,
    pub mime: String,
    pub source: EnrichmentSource,
}

struct Active {
    session_id: Uuid,
    profile_id: Uuid,
    generation: Uuid,
    settings: MusicIntelligenceSettings,
    service: Arc<intelligence::Session>,
}

struct Registry {
    slot: Mutex<Option<Active>>,
    close_revision: AtomicU64,
}

impl Registry {
    const fn new() -> Self {
        Self {
            slot: Mutex::const_new(None),
            close_revision: AtomicU64::new(0),
        }
    }

    fn revision(&self) -> u64 {
        self.close_revision.load(Ordering::Acquire)
    }

    async fn close(&self) {
        let mut slot = self.slot.lock().await;
        self.close_revision.fetch_add(1, Ordering::AcqRel);
        if let Some(active) = slot.take() {
            active.service.close();
        }
    }
}

static ACTIVE: Registry = Registry::new();

fn unavailable(error: intelligence::Error) -> BridgeError {
    use intelligence::Error as I;
    let code = match error {
        I::InvalidQuery | I::InvalidResponse | I::Ambiguous => ErrorCode::InvalidInput,
        I::Disabled => ErrorCode::Readonly,
        I::Closed | I::Cancelled => ErrorCode::Closed,
        I::Busy => ErrorCode::Backpressure,
        I::RateLimited => ErrorCode::RateLimited,
        I::Network | I::TooLarge => ErrorCode::Network,
        I::RuntimeUnavailable => ErrorCode::Internal,
    };
    ApiError::new(code).into()
}

async fn backend_for(session_id: Uuid) -> Result<(Arc<Backend>, Uuid), BridgeError> {
    let state = runtime().await?;
    let backend = Arc::clone(&state.backend);
    let context = backend
        .context()
        .await
        .ok_or_else(|| ApiError::new(ErrorCode::Closed))?;
    if context.session_id != session_id {
        return Err(ApiError::new(ErrorCode::Closed).into());
    }
    Ok((backend, context.profile_id))
}

pub(super) async fn close_session() {
    ACTIVE.close().await;
}

pub async fn configure_music_intelligence(
    session_id: String,
    settings: MusicIntelligenceSettings,
) -> Result<(), BridgeError> {
    let session_id = id(&session_id)?;
    let revision = ACTIVE.revision();
    // Shutdown clears ACTIVE before closing the backend. Share its lifecycle
    // lock so a configure call cannot resurrect a service in that interval.
    let _lifecycle = super::LIFECYCLE.lock().await;
    let (backend, profile_id) = backend_for(session_id).await?;
    install_session(
        &ACTIVE, &backend, session_id, profile_id, settings, revision,
    )
    .await
}

async fn install_session(
    registry: &Registry,
    backend: &Backend,
    session_id: Uuid,
    profile_id: Uuid,
    settings: MusicIntelligenceSettings,
    revision: u64,
) -> Result<(), BridgeError> {
    let mut active = registry.slot.lock().await;
    if registry.revision() != revision {
        return Err(ApiError::new(ErrorCode::Closed).into());
    }
    // All HTTP services are opt-in. Creating the transport never sends data.
    let transport = Arc::new(intelligence::HttpTransport::new().map_err(unavailable)?);
    let service =
        Arc::new(intelligence::Session::new(settings.config(), transport).map_err(unavailable)?);
    // Validate while holding the same lock as close_session and other
    // configuration calls, before replacing any currently valid service.
    if backend
        .context()
        .await
        .is_none_or(|context| context.session_id != session_id || context.profile_id != profile_id)
    {
        service.close();
        return Err(ApiError::new(ErrorCode::Closed).into());
    }
    if let Some(previous) = active.take() {
        previous.service.close();
    }
    *active = Some(Active {
        session_id,
        profile_id,
        generation: Uuid::new_v4(),
        settings,
        service,
    });
    Ok(())
}

pub async fn music_intelligence_status(
    session_id: String,
) -> Result<MusicIntelligenceStatus, BridgeError> {
    let session_id = id(&session_id)?;
    let active = ACTIVE.slot.lock().await;
    let (_, profile_id) = backend_for(session_id).await?;
    if let Some(current) = active
        .as_ref()
        .filter(|active| active.session_id == session_id && active.profile_id == profile_id)
    {
        Ok(MusicIntelligenceStatus {
            configured: true,
            enabled: current.settings.any(),
            settings: current.settings.clone(),
        })
    } else {
        Ok(MusicIntelligenceStatus {
            configured: false,
            enabled: false,
            settings: MusicIntelligenceSettings::default(),
        })
    }
}

async fn scoped_session(
    session_id: Uuid,
) -> Result<(Arc<Backend>, Arc<intelligence::Session>, Uuid), BridgeError> {
    let active = ACTIVE.slot.lock().await;
    let (backend, profile_id) = backend_for(session_id).await?;
    let value = active
        .as_ref()
        .filter(|value| value.session_id == session_id && value.profile_id == profile_id)
        .ok_or_else(|| ApiError::new(ErrorCode::Readonly))?;
    Ok((backend, Arc::clone(&value.service), value.generation))
}

async fn check_generation(
    backend: &Backend,
    session_id: Uuid,
    generation: Uuid,
) -> Result<(), BridgeError> {
    check_slot_generation(&ACTIVE.slot, backend, session_id, generation).await
}

async fn check_slot_generation(
    slot: &Mutex<Option<Active>>,
    backend: &Backend,
    session_id: Uuid,
    generation: Uuid,
) -> Result<(), BridgeError> {
    let active = slot.lock().await;
    let current = backend.context().await;
    if active.as_ref().is_none_or(|a| {
        a.session_id != session_id
            || a.generation != generation
            || current
                .as_ref()
                .is_none_or(|c| c.session_id != session_id || c.profile_id != a.profile_id)
    }) {
        return Err(ApiError::new(ErrorCode::Closed).into());
    }
    Ok(())
}

async fn checked_lookup(
    backend: &Backend,
    service: &intelligence::Session,
    session_id: Uuid,
    generation: Uuid,
    request: intelligence::Request,
    priority: LookupPriority,
) -> Result<Option<Arc<intelligence::Match>>, BridgeError> {
    check_generation(backend, session_id, generation).await?;
    let outcome = service.lookup(request, priority.into()).await;
    // A stale generation must win even over a provider error or cache miss.
    check_generation(backend, session_id, generation).await?;
    outcome.map_err(unavailable)
}

async fn query_track(
    session_id: Uuid,
    track_id: &str,
) -> Result<intelligence::TrackQuery, BridgeError> {
    // Reads one track and overlays local user edits; never exposes the ID to HTTP.
    let track = super::content::track(session_id.to_string(), track_id.to_owned())
        .await?
        .ok_or_else(|| ApiError::new(ErrorCode::InvalidInput))?;
    let m = track.metadata;
    let duration = (m.duration_ms / 1000).try_into().unwrap_or(u32::MAX);
    intelligence::TrackQuery::new(
        &m.title,
        &m.artist,
        (!m.album.is_empty()).then_some(m.album.as_str()),
        duration,
    )
    .map_err(unavailable)
}

async fn lookup(
    session_id: &str,
    track_id: &str,
    request: impl FnOnce(intelligence::TrackQuery) -> intelligence::Request,
    priority: LookupPriority,
) -> Result<
    (
        Arc<Backend>,
        Arc<intelligence::Session>,
        Uuid,
        Uuid,
        Option<Arc<intelligence::Match>>,
    ),
    BridgeError,
> {
    let session_id = id(session_id)?;
    let (backend, service, generation) = scoped_session(session_id).await?;
    let query = query_track(session_id, track_id).await;
    check_generation(&backend, session_id, generation).await?;
    let outcome = checked_lookup(
        &backend,
        &service,
        session_id,
        generation,
        request(query?),
        priority,
    )
    .await?;
    Ok((backend, service, session_id, generation, outcome))
}

pub async fn lookup_external_lyrics(
    session_id: String,
    track_id: String,
    priority: LookupPriority,
) -> Result<Option<ExternalLyrics>, BridgeError> {
    let (_, _, _, _, result) = lookup(
        &session_id,
        &track_id,
        intelligence::Request::Lyrics,
        priority,
    )
    .await?;
    Ok(result.and_then(|matched| match &matched.data {
        intelligence::Data::Lyrics(value) => Some(ExternalLyrics {
            plain: value.plain.clone(),
            synced: value.synced.clone(),
            instrumental: value.instrumental,
            source: matched.source.clone().into(),
        }),
        _ => None,
    }))
}

/// Explicit user search; returns bounded real LRCLIB alternatives without
/// changing automatic matching or writing to the local lyric document.
pub async fn lookup_external_lyrics_candidates(
    session_id: String,
    track_id: String,
    priority: LookupPriority,
) -> Result<Vec<ExternalLyricsCandidate>, BridgeError> {
    let (_, _, _, _, result) = lookup(
        &session_id,
        &track_id,
        intelligence::Request::LyricsCandidates,
        priority,
    )
    .await?;
    Ok(result.map_or_else(Vec::new, |matched| match &matched.data {
        intelligence::Data::LyricsCandidates(candidates) => candidates
            .iter()
            .map(|c| ExternalLyricsCandidate {
                id: c.id.to_string(),
                title: c.title.clone(),
                artist: c.artist.clone(),
                album: c.album.clone(),
                duration_ms: c.duration_ms,
                lyrics: ExternalLyrics {
                    plain: c.lyrics.plain.clone(),
                    synced: c.lyrics.synced.clone(),
                    instrumental: c.lyrics.instrumental,
                    source: c.source.clone().into(),
                },
            })
            .collect(),
        _ => Vec::new(),
    }))
}

pub async fn lookup_external_recording(
    session_id: String,
    track_id: String,
    priority: LookupPriority,
) -> Result<Option<ExternalRecording>, BridgeError> {
    let (_, _, _, _, result) = lookup(
        &session_id,
        &track_id,
        intelligence::Request::Recording,
        priority,
    )
    .await?;
    Ok(result.and_then(|matched| match &matched.data {
        intelligence::Data::Recording(value) => Some(ExternalRecording {
            title: value.title.clone(),
            artist: value.artist.clone(),
            duration_ms: value.duration_ms,
            release_id: value.release_id.map(|id| id.as_uuid().to_string()),
            artist_id: value.artist_id.map(|id| id.as_uuid().to_string()),
            source: matched.source.clone().into(),
        }),
        _ => None,
    }))
}

async fn lookup_recording(
    session_id: &str,
    track_id: &str,
    priority: LookupPriority,
) -> Result<
    Option<(
        Arc<Backend>,
        Arc<intelligence::Session>,
        Uuid,
        Uuid,
        intelligence::Recording,
    )>,
    BridgeError,
> {
    let (backend, service, id, generation, result) = lookup(
        session_id,
        track_id,
        intelligence::Request::Recording,
        priority,
    )
    .await?;
    Ok(result.and_then(|matched| match &matched.data {
        intelligence::Data::Recording(value) => {
            Some((backend, service, id, generation, value.clone()))
        }
        _ => None,
    }))
}

pub async fn lookup_external_cover(
    session_id: String,
    track_id: String,
    priority: LookupPriority,
) -> Result<Option<ExternalArtwork>, BridgeError> {
    let Some((backend, service, id, generation, recording)) =
        lookup_recording(&session_id, &track_id, priority).await?
    else {
        return Ok(None);
    };
    let Some(release) = recording.release_id else {
        return Ok(None);
    };
    let outcome = checked_lookup(
        &backend,
        &service,
        id,
        generation,
        intelligence::Request::Cover(release),
        priority,
    )
    .await?;
    Ok(outcome.and_then(|matched| match &matched.data {
        intelligence::Data::Cover { bytes, mime } => Some(ExternalArtwork {
            bytes: bytes.clone(),
            mime: mime.clone(),
            source: matched.source.clone().into(),
        }),
        _ => None,
    }))
}

pub async fn lookup_external_artist(
    session_id: String,
    track_id: String,
    priority: LookupPriority,
) -> Result<Option<ExternalArtist>, BridgeError> {
    let Some((backend, service, id, generation, recording)) =
        lookup_recording(&session_id, &track_id, priority).await?
    else {
        return Ok(None);
    };
    let Some(artist_id) = recording.artist_id else {
        return Ok(None);
    };
    let matched = checked_lookup(
        &backend,
        &service,
        id,
        generation,
        intelligence::Request::Artist(artist_id),
        priority,
    )
    .await?;
    let Some(matched) = matched else {
        return Ok(None);
    };
    let intelligence::Data::Artist(artist) = &matched.data else {
        return Ok(None);
    };
    let mut response = ExternalArtist {
        name: artist.name.clone(),
        country: artist.country.clone(),
        disambiguation: artist.disambiguation.clone(),
        description: None,
        image: None,
        image_mime: None,
        image_author: None,
        image_license: None,
        image_license_url: None,
        source: matched.source.clone().into(),
    };
    if let Some(wikidata) = &artist.wikidata
        && let Ok(Some(entity)) = checked_lookup(
            &backend,
            &service,
            id,
            generation,
            intelligence::Request::Wikidata(wikidata.clone()),
            priority,
        )
        .await
    {
        check_generation(&backend, id, generation).await?;
        if let intelligence::Data::Wikidata(data) = &entity.data {
            response.description = data.description.clone();
            if let Some(file) = &data.commons_file
                && let Ok(Some(image)) = checked_lookup(
                    &backend,
                    &service,
                    id,
                    generation,
                    intelligence::Request::Commons(file.clone()),
                    priority,
                )
                .await
            {
                check_generation(&backend, id, generation).await?;
                if let intelligence::Data::Commons(data) = &image.data {
                    response.image = Some(data.bytes.clone());
                    response.image_mime = Some(data.mime.clone());
                    response.image_author = data.author.clone();
                    response.image_license = data.license.clone();
                    response.image_license_url = data.license_url.clone();
                }
            }
        }
    }
    // Optional provider failures are nonfatal, but never return partial data
    // from a generation that was closed during an optional lookup.
    check_generation(&backend, id, generation).await?;
    Ok(Some(response))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_provider_enabled_without_explicit_opt_in() {
        let settings = MusicIntelligenceSettings::default();
        assert!(!settings.any());
        assert!(settings.config().enabled.is_empty());
        let checked = MusicIntelligenceSettings {
            lrclib: true,
            ..Default::default()
        };
        assert_eq!(
            checked.config().enabled,
            HashSet::from([intelligence::Provider::Lrclib])
        );
    }

    #[tokio::test]
    async fn no_global_runtime_cannot_leak_external_metadata() {
        let value = lookup_external_lyrics(
            Uuid::new_v4().to_string(),
            Uuid::new_v4().to_string(),
            LookupPriority::Current,
        )
        .await;
        assert!(value.is_err());
    }

    #[tokio::test]
    async fn queued_configuration_cannot_replace_new_profile_or_resurrect_closed_session() {
        use std::{
            future::{Future, poll_fn},
            task::Poll,
        };
        let root = tempfile::tempdir().unwrap();
        let backend = Backend::new(
            vault_security::ProfileStore::at(root.path()).unwrap(),
            "missing-tdjson.so",
        );
        let first = backend.create_profile("First".into()).unwrap();
        let second = backend.create_profile("Second".into()).unwrap();
        let old = backend
            .switch_profile(first.profile_id)
            .await
            .unwrap()
            .context;
        let registry = Registry::new();
        let settings = MusicIntelligenceSettings {
            lrclib: true,
            ..Default::default()
        };
        install_session(
            &registry,
            &backend,
            old.session_id,
            old.profile_id,
            settings.clone(),
            registry.revision(),
        )
        .await
        .unwrap();
        let old_generation = registry.slot.lock().await.as_ref().unwrap().generation;

        // Suspend a configure call on the registry mutex while the backend
        // changes profiles. The context must be checked after acquiring it.
        let guard = registry.slot.lock().await;
        let mut queued = Box::pin(install_session(
            &registry,
            &backend,
            old.session_id,
            old.profile_id,
            settings.clone(),
            registry.revision(),
        ));
        poll_fn(|cx| {
            assert!(queued.as_mut().poll(cx).is_pending());
            Poll::Ready(())
        })
        .await;
        let new = backend
            .switch_profile(second.profile_id)
            .await
            .unwrap()
            .context;
        drop(guard);
        assert_eq!(queued.await.unwrap_err().code, "Closed");
        assert_eq!(
            check_slot_generation(&registry.slot, &backend, old.session_id, old_generation)
                .await
                .unwrap_err()
                .code,
            "Closed"
        );

        registry.close().await;
        install_session(
            &registry,
            &backend,
            new.session_id,
            new.profile_id,
            settings.clone(),
            registry.revision(),
        )
        .await
        .unwrap();
        let generation = registry.slot.lock().await.as_ref().unwrap().generation;
        let before_close = registry.revision();
        registry.close().await;
        // Even when the backend context is unchanged, a call started before
        // close cannot resurrect the service.
        assert_eq!(
            install_session(
                &registry,
                &backend,
                new.session_id,
                new.profile_id,
                settings.clone(),
                before_close
            )
            .await
            .unwrap_err()
            .code,
            "Closed"
        );
        assert!(registry.slot.lock().await.is_none());
        install_session(
            &registry,
            &backend,
            new.session_id,
            new.profile_id,
            settings,
            registry.revision(),
        )
        .await
        .unwrap();
        assert_eq!(
            check_slot_generation(&registry.slot, &backend, new.session_id, generation)
                .await
                .unwrap_err()
                .code,
            "Closed"
        );
        registry.close().await;
        backend.shutdown().await.unwrap();
    }
}
