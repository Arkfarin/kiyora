use super::*;
use reqwest::{Client, StatusCode, Url, redirect::Policy};
use serde_json::Value;
use tokio::{
    sync::Mutex,
    time::{Instant, sleep_until},
};

const JSON_LIMIT: usize = 512 * 1024;
const IMAGE_LIMIT: usize = 2 * 1024 * 1024;
const INTERVAL: Duration = Duration::from_millis(1100);
struct RateState {
    next: Option<Instant>,
    failures: u32,
}
impl RateState {
    const fn new() -> Self {
        Self {
            next: None,
            failures: 0,
        }
    }
    async fn permit(&mut self) -> Result<(), Error> {
        if let Some(instant) = self.next {
            // A cooldown must not hold the per-profile queue hostage.
            if instant.saturating_duration_since(Instant::now()) > INTERVAL {
                return Err(Error::RateLimited);
            }
            sleep_until(instant).await;
        }
        // Keep the deadline even if a caller cancels mid-request.
        self.next = Some(Instant::now() + INTERVAL);
        Ok(())
    }
    fn backoff(&mut self, retry_after: Option<Duration>) {
        self.failures = self.failures.saturating_add(1);
        let exponential = Duration::from_secs(5 * (1u64 << self.failures.min(7)));
        self.next = Some(
            Instant::now()
                + retry_after
                    .unwrap_or(exponential)
                    .max(exponential)
                    .min(Duration::from_secs(86400)),
        );
    }
}
static LRCLIB: Mutex<RateState> = Mutex::const_new(RateState::new());
static MUSICBRAINZ: Mutex<RateState> = Mutex::const_new(RateState::new());
static COVER: Mutex<RateState> = Mutex::const_new(RateState::new());
static WIKIDATA: Mutex<RateState> = Mutex::const_new(RateState::new());
static COMMONS: Mutex<RateState> = Mutex::const_new(RateState::new());
fn gate(provider: Provider) -> &'static Mutex<RateState> {
    match provider {
        Provider::Lrclib => &LRCLIB,
        Provider::MusicBrainz => &MUSICBRAINZ,
        Provider::CoverArtArchive => &COVER,
        Provider::Wikidata => &WIKIDATA,
        Provider::Wikimedia => &COMMONS,
    }
}
fn archive_host(host: &str) -> bool {
    host == "coverartarchive.org" || host == "archive.org" || host.ends_with(".archive.org")
}
fn archive_redirect(mut url: Url) -> Result<Url, Error> {
    if !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
        || url.port().is_some()
        || !url.host_str().is_some_and(archive_host)
    {
        return Err(Error::InvalidResponse);
    }
    // CAA documents legacy HTTP Location values. Never send an HTTP request.
    url.set_scheme("https")
        .map_err(|_| Error::InvalidResponse)?;
    Ok(url)
}
fn retry_after(value: Option<&str>) -> Duration {
    let seconds = value
        .and_then(|s| s.parse::<u64>().ok())
        .map(Duration::from_secs);
    let date = value
        .and_then(|s| httpdate::parse_http_date(s).ok())
        .map(|date| {
            date.duration_since(std::time::SystemTime::now())
                .unwrap_or_default()
        });
    seconds
        .or(date)
        .unwrap_or(Duration::from_secs(60))
        .max(Duration::from_secs(60))
}
pub struct HttpTransport {
    client: Client,
}
impl HttpTransport {
    pub fn new() -> Result<Self, Error> {
        let client = Client::builder()
            .user_agent(concat!(
                "Kiyora/",
                env!("CARGO_PKG_VERSION"),
                " (https://github.com/arkfarin/kiyora)"
            ))
            .https_only(true)
            .no_proxy()
            .connect_timeout(Duration::from_secs(5))
            .timeout(Duration::from_secs(15))
            .redirect(Policy::none())
            .referer(false)
            .retry(reqwest::retry::never())
            .build()
            .map_err(|_| Error::Network)?;
        Ok(Self { client })
    }
    async fn get(
        &self,
        provider: Provider,
        endpoint: &str,
        params: &[(&str, &str)],
        limit: usize,
    ) -> Result<Option<(Vec<u8>, String)>, Error> {
        let mut state = tokio::time::timeout(Duration::from_secs(20), gate(provider).lock())
            .await
            .map_err(|_| Error::Busy)?;
        state.permit().await?;
        let result = tokio::time::timeout(
            Duration::from_secs(20),
            self.get_inner(provider, endpoint, params, limit, &mut state),
        )
        .await;
        match result {
            Ok(Err(Error::Network)) | Err(_) => {
                state.backoff(None);
                Err(Error::Network)
            }
            Ok(Ok(value)) => {
                state.failures = 0;
                Ok(value)
            }
            Ok(Err(error)) => Err(error),
        }
    }
    async fn get_inner(
        &self,
        provider: Provider,
        endpoint: &str,
        params: &[(&str, &str)],
        limit: usize,
        state: &mut RateState,
    ) -> Result<Option<(Vec<u8>, String)>, Error> {
        let mut response = self
            .client
            .get(endpoint)
            .query(params)
            .send()
            .await
            .map_err(|_| Error::Network)?;
        for _ in 0..4 {
            if !response.status().is_redirection() {
                break;
            }
            if provider != Provider::CoverArtArchive {
                return Err(Error::InvalidResponse);
            }
            let location = response
                .headers()
                .get(reqwest::header::LOCATION)
                .and_then(|value| value.to_str().ok())
                .ok_or(Error::InvalidResponse)?;
            let target = response
                .url()
                .join(location)
                .map_err(|_| Error::InvalidResponse)?;
            response = self
                .client
                .get(archive_redirect(target)?)
                .send()
                .await
                .map_err(|_| Error::Network)?;
        }
        let status = response.status();
        if status == StatusCode::TOO_MANY_REQUESTS || status == StatusCode::SERVICE_UNAVAILABLE {
            let delay = retry_after(
                response
                    .headers()
                    .get("retry-after")
                    .and_then(|v| v.to_str().ok()),
            );
            state.backoff(Some(delay));
            return Err(Error::RateLimited);
        }
        if status == StatusCode::NOT_FOUND {
            return Ok(None);
        }
        if !status.is_success() {
            return Err(Error::Network);
        }
        if response
            .content_length()
            .is_some_and(|len| len > limit as u64)
        {
            return Err(Error::TooLarge);
        }
        let mime = response
            .headers()
            .get("content-type")
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .split(';')
            .next()
            .unwrap_or("")
            .to_owned();
        let mut bytes = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|_| Error::Network)? {
            if chunk.len() > limit.saturating_sub(bytes.len()) {
                return Err(Error::TooLarge);
            }
            bytes.extend_from_slice(&chunk);
        }
        Ok(Some((bytes, mime)))
    }
    async fn json(
        &self,
        provider: Provider,
        endpoint: &str,
        params: &[(&str, &str)],
    ) -> Result<Option<Value>, Error> {
        let Some((bytes, mime)) = self.get(provider, endpoint, params, JSON_LIMIT).await? else {
            return Ok(None);
        };
        if mime != "application/json" {
            return Err(Error::InvalidResponse);
        }
        let value: Value = serde_json::from_slice(&bytes).map_err(|_| Error::InvalidResponse)?;
        if let Some(error) = value.get("error") {
            if matches!(error["code"].as_str(), Some("maxlag" | "ratelimited")) {
                gate(provider)
                    .lock()
                    .await
                    .backoff(Some(Duration::from_secs(60)));
                return Err(Error::RateLimited);
            }
            return Err(Error::InvalidResponse);
        }
        Ok(Some(value))
    }
    async fn lookup(&self, request: Request) -> Outcome {
        let provider = request.provider();
        let result = match request {
            Request::Lyrics(query) => {
                let duration = query.duration_secs.to_string();
                let mut params = vec![
                    ("track_name", query.title.as_str()),
                    ("artist_name", query.artist.as_str()),
                    ("duration", duration.as_str()),
                ];
                if let Some(album) = &query.album {
                    params.push(("album_name", album));
                }
                let Some(value) = self
                    .json(provider, "https://lrclib.net/api/get", &params)
                    .await?
                else {
                    return Ok(None);
                };
                parse_lyrics(&query, &value)?
            }
            Request::LyricsCandidates(query) => {
                let params = [
                    ("track_name", query.title.as_str()),
                    ("artist_name", query.artist.as_str()),
                ];
                let Some(value) = self
                    .json(provider, "https://lrclib.net/api/search", &params)
                    .await?
                else {
                    return Ok(None);
                };
                let candidates = parse_lyrics_candidates(&query, &value)?;
                (!candidates.is_empty()).then(|| Match {
                    source: source(provider, "https://lrclib.net/api/search".into(), None),
                    data: Data::LyricsCandidates(candidates),
                })
            }
            Request::Recording(query) => {
                let search = recording_query(&query);
                let Some(value) = self
                    .json(
                        provider,
                        "https://musicbrainz.org/ws/2/recording",
                        &[("query", &search), ("fmt", "json"), ("limit", "25")],
                    )
                    .await?
                else {
                    return Ok(None);
                };
                parse_recording(&query, &value)?
            }
            Request::Artist(id) => {
                let id = id.as_uuid();
                let endpoint = format!("https://musicbrainz.org/ws/2/artist/{id}");
                let Some(value) = self
                    .json(provider, &endpoint, &[("fmt", "json"), ("inc", "url-rels")])
                    .await?
                else {
                    return Ok(None);
                };
                Some(parse_artist(id, &value)?)
            }
            Request::Cover(id) => {
                let id = id.as_uuid();
                let endpoint = format!("https://coverartarchive.org/release/{id}/front-500");
                let Some((bytes, mime)) = self.get(provider, &endpoint, &[], IMAGE_LIMIT).await?
                else {
                    return Ok(None);
                };
                let (bytes, mime) = normalize_image(bytes, mime).await?;
                Some(Match {
                    source: source(
                        provider,
                        format!("https://musicbrainz.org/release/{id}/cover-art"),
                        None,
                    ),
                    data: Data::Cover { bytes, mime },
                })
            }
            Request::Wikidata(id) => {
                let Some(value) = self
                    .json(
                        provider,
                        "https://www.wikidata.org/w/api.php",
                        &[
                            ("action", "wbgetentities"),
                            ("ids", id.as_str()),
                            ("props", "labels|descriptions|claims"),
                            ("languages", "en"),
                            ("format", "json"),
                            ("maxlag", "5"),
                        ],
                    )
                    .await?
                else {
                    return Ok(None);
                };
                parse_wikidata(&id, &value)?
            }
            Request::Commons(file) => {
                let title = format!("File:{}", file.as_str());
                let Some(value) = self
                    .json(
                        provider,
                        "https://commons.wikimedia.org/w/api.php",
                        &[
                            ("action", "query"),
                            ("titles", &title),
                            ("prop", "imageinfo"),
                            ("iiprop", "url|extmetadata"),
                            ("iiurlwidth", "500"),
                            ("format", "json"),
                            ("formatversion", "2"),
                            ("maxlag", "5"),
                        ],
                    )
                    .await?
                else {
                    return Ok(None);
                };
                let Some((src, mut image, image_url)) = parse_commons(&file, &value)? else {
                    return Ok(None);
                };
                let Some((bytes, mime)) = self.get(provider, &image_url, &[], IMAGE_LIMIT).await?
                else {
                    return Ok(None);
                };
                let (bytes, mime) = normalize_image(bytes, mime).await?;
                image.bytes = bytes;
                image.mime = mime;
                Some(Match {
                    source: src,
                    data: Data::Commons(image),
                })
            }
        };
        Ok(result.map(Arc::new))
    }
}
impl Transport for HttpTransport {
    fn fetch(&self, request: Request) -> Pin<Box<dyn Future<Output = Outcome> + Send + '_>> {
        Box::pin(self.lookup(request))
    }
}
fn source(provider: Provider, url: String, license: Option<String>) -> Source {
    let name = match provider {
        Provider::Lrclib => "LRCLIB",
        Provider::MusicBrainz => "MusicBrainz",
        Provider::CoverArtArchive => "Cover Art Archive",
        Provider::Wikidata => "Wikidata",
        Provider::Wikimedia => "Wikimedia Commons",
    };
    Source {
        provider,
        url,
        attribution: name.into(),
        license,
    }
}
fn field(v: &Value, key: &str) -> Result<String, Error> {
    v[key]
        .as_str()
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .ok_or(Error::InvalidResponse)
}
fn optional(v: &Value, key: &str) -> Option<String> {
    v[key].as_str().filter(|s| !s.is_empty()).map(str::to_owned)
}
fn uuid(v: &Value, key: &str) -> Result<Uuid, Error> {
    Uuid::parse_str(&field(v, key)?).map_err(|_| Error::InvalidResponse)
}
fn equal(a: &str, b: &str) -> bool {
    normalized(a) == normalized(b)
}
fn duration_matches(actual: f64, expected: u32) -> bool {
    actual.is_finite() && (actual - f64::from(expected)).abs() <= 2.0
}
fn parse_lyrics(q: &TrackQuery, v: &Value) -> Result<Option<Match>, Error> {
    let title = field(v, "trackName")?;
    let artist = field(v, "artistName")?;
    let duration = v["duration"].as_f64().ok_or(Error::InvalidResponse)?;
    if !equal(&title, &q.title)
        || !equal(&artist, &q.artist)
        || !duration_matches(duration, q.duration_secs)
        || q.album
            .as_ref()
            .is_some_and(|album| !v["albumName"].as_str().is_some_and(|a| equal(a, album)))
    {
        return Err(Error::Ambiguous);
    }
    let id = v["id"].as_u64().ok_or(Error::InvalidResponse)?;
    let lyrics = Lyrics {
        plain: optional(v, "plainLyrics"),
        synced: optional(v, "syncedLyrics"),
        instrumental: v["instrumental"].as_bool().ok_or(Error::InvalidResponse)?,
    };
    if lyrics.plain.is_none() && lyrics.synced.is_none() && !lyrics.instrumental {
        return Ok(None);
    }
    Ok(Some(Match {
        source: source(
            Provider::Lrclib,
            format!("https://lrclib.net/api/get/{id}"),
            None,
        ),
        data: Data::Lyrics(lyrics),
    }))
}

const MAX_LYRICS_CANDIDATES: usize = 8;
const MAX_LYRICS_TEXT: usize = 128 * 1024;

fn parse_lyrics_candidates(q: &TrackQuery, v: &Value) -> Result<Vec<LyricsCandidate>, Error> {
    let rows = v.as_array().ok_or(Error::InvalidResponse)?;
    let mut candidates = Vec::new();
    let mut ids = HashSet::new();
    for row in rows {
        let (Some(id), Some(title), Some(artist), Some(duration), Some(instrumental)) = (
            row["id"].as_u64(),
            row["trackName"].as_str(),
            row["artistName"].as_str(),
            row["duration"].as_f64(),
            row["instrumental"].as_bool(),
        ) else {
            continue;
        };
        // Search is explicit, but don't offer unrelated or substantially different
        // recordings. Album variants and small duration differences stay visible.
        if id == 0
            || !equal(title, &q.title)
            || !equal(artist, &q.artist)
            || !duration.is_finite()
            || !(1.0..=86400.0).contains(&duration)
            || (duration - f64::from(q.duration_secs)).abs() > 10.0
            || public_text(title).is_err()
            || public_text(artist).is_err()
        {
            continue;
        }
        let album = optional(row, "albumName").filter(|a| public_text(a).is_ok());
        let plain = optional(row, "plainLyrics")
            .filter(|s| !s.trim().is_empty() && s.len() <= MAX_LYRICS_TEXT);
        let synced = optional(row, "syncedLyrics")
            .filter(|s| !s.trim().is_empty() && s.len() <= MAX_LYRICS_TEXT);
        if instrumental || (plain.is_none() && synced.is_none()) || !ids.insert(id) {
            continue;
        }
        candidates.push(LyricsCandidate {
            id,
            title: title.into(),
            artist: artist.into(),
            album,
            duration_ms: (duration * 1000.0).round() as u64,
            lyrics: Lyrics {
                plain,
                synced,
                instrumental,
            },
            source: source(
                Provider::Lrclib,
                format!("https://lrclib.net/api/get/{id}"),
                None,
            ),
        });
    }
    candidates.sort_by_key(|c| {
        (
            !q.album
                .as_ref()
                .is_some_and(|a| c.album.as_ref().is_some_and(|b| equal(a, b))),
            c.duration_ms.abs_diff(u64::from(q.duration_secs) * 1000),
            c.lyrics.synced.is_none(),
            c.id,
        )
    });
    candidates.truncate(MAX_LYRICS_CANDIDATES);
    Ok(candidates)
}
fn quoted(s: &str) -> String {
    // Lucene quoted phrase: escape both quote and backslash.
    format!("\"{}\"", s.replace('\\', "\\\\").replace('"', "\\\""))
}
fn recording_query(q: &TrackQuery) -> String {
    let mut result = format!(
        "recording:{} AND artist:{}",
        quoted(&q.title),
        quoted(&q.artist)
    );
    if let Some(album) = &q.album {
        result.push_str(&format!(" AND release:{}", quoted(album)));
    }
    result
}
fn parse_recording(q: &TrackQuery, v: &Value) -> Result<Option<Match>, Error> {
    let recordings = v["recordings"].as_array().ok_or(Error::InvalidResponse)?;
    let mut candidates = Vec::new();
    for r in recordings {
        let Some(title) = r["title"].as_str() else {
            continue;
        };
        if !equal(title, &q.title) {
            continue;
        }
        let Some(length) = r["length"].as_u64() else {
            continue;
        };
        if !duration_matches(length as f64 / 1000.0, q.duration_secs) {
            continue;
        }
        let Some(credits) = r["artist-credit"].as_array() else {
            continue;
        };
        let mut artist = String::new();
        for credit in credits {
            let Some(name) = credit["name"].as_str() else {
                artist.clear();
                break;
            };
            artist.push_str(name);
            artist.push_str(credit["joinphrase"].as_str().unwrap_or(""));
        }
        if !equal(&artist, &q.artist) {
            continue;
        }
        let artist_id = if credits.len() == 1 {
            uuid(&credits[0]["artist"], "id").ok().map(ArtistId)
        } else {
            None
        };
        // Never choose an arbitrary cover among multiple releases.
        let mut releases = Vec::new();
        if let Some(items) = r["releases"].as_array() {
            for item in items {
                if q.album
                    .as_ref()
                    .is_none_or(|album| item["title"].as_str().is_some_and(|a| equal(a, album)))
                    && let Ok(id) = uuid(item, "id")
                    && !releases.contains(&id)
                {
                    releases.push(id);
                }
            }
        }
        if q.album.is_some() && releases.is_empty() {
            continue;
        }
        let release_id = if releases.len() == 1 {
            releases.first().copied().map(ReleaseId)
        } else {
            None
        };
        let id = uuid(r, "id")?;
        let candidate = Recording {
            id,
            title: title.to_owned(),
            artist,
            artist_id,
            release_id,
            duration_ms: length,
        };
        if let Some(previous) = candidates.iter().find(|c: &&Recording| c.id == id) {
            if previous != &candidate {
                return Err(Error::Ambiguous);
            }
        } else {
            candidates.push(candidate);
        }
    }
    if candidates.len() > 1 {
        return Err(Error::Ambiguous);
    }
    let count = v["count"].as_u64().ok_or(Error::InvalidResponse)?;
    if count > recordings.len() as u64 || v["offset"].as_u64().unwrap_or(0) != 0 {
        return Err(Error::Ambiguous);
    }
    Ok(candidates.pop().map(|r| Match {
        source: source(
            Provider::MusicBrainz,
            format!("https://musicbrainz.org/recording/{}", r.id),
            Some("CC0 (core metadata)".into()),
        ),
        data: Data::Recording(r),
    }))
}
fn parse_artist(id: Uuid, v: &Value) -> Result<Match, Error> {
    if uuid(v, "id")? != id {
        return Err(Error::InvalidResponse);
    }
    let mut linked = None;
    if let Some(relations) = v["relations"].as_array() {
        for relation in relations {
            if relation["type"] != "wikidata" {
                continue;
            }
            let Some(resource) = relation["url"]["resource"].as_str() else {
                continue;
            };
            let Ok(url) = Url::parse(resource) else {
                continue;
            };
            if !matches!(url.host_str(), Some("www.wikidata.org" | "wikidata.org")) {
                continue;
            }
            let Some(id) = url
                .path()
                .strip_prefix("/wiki/")
                .or_else(|| url.path().strip_prefix("/entity/"))
                .and_then(|s| WikidataId::parse(s).ok())
            else {
                continue;
            };
            if linked.as_ref().is_some_and(|old| old != &id) {
                return Err(Error::Ambiguous);
            }
            linked = Some(id);
        }
    }
    Ok(Match {
        source: source(
            Provider::MusicBrainz,
            format!("https://musicbrainz.org/artist/{id}"),
            Some("CC0 (core metadata)".into()),
        ),
        data: Data::Artist(Artist {
            id,
            name: field(v, "name")?,
            disambiguation: optional(v, "disambiguation"),
            country: optional(v, "country"),
            wikidata: linked,
        }),
    })
}
fn parse_wikidata(id: &WikidataId, v: &Value) -> Result<Option<Match>, Error> {
    let entity = &v["entities"][id.as_str()];
    if entity.get("missing").is_some() {
        return Ok(None);
    }
    if entity["id"].as_str() != Some(id.as_str()) {
        return Err(Error::InvalidResponse);
    }
    let get_text = |key: &str| entity[key]["en"]["value"].as_str().map(str::to_owned);
    let mut images = Vec::new();
    if let Some(claims) = entity["claims"]["P18"].as_array() {
        for claim in claims {
            if claim["rank"] == "deprecated" {
                continue;
            }
            if let Some(file) = claim["mainsnak"]["datavalue"]["value"]
                .as_str()
                .and_then(|s| CommonsFile::parse(s).ok())
                && !images.contains(&file)
            {
                images.push(file);
            }
        }
    }
    let data = Entity {
        label: get_text("labels"),
        description: get_text("descriptions"),
        commons_file: if images.len() == 1 {
            images.pop()
        } else {
            None
        },
    };
    Ok(Some(Match {
        source: source(
            Provider::Wikidata,
            format!("https://www.wikidata.org/wiki/{}", id.as_str()),
            Some("CC0".into()),
        ),
        data: Data::Wikidata(data),
    }))
}
fn safe_url(s: &str, host: &str) -> bool {
    Url::parse(s).is_ok_and(|u| {
        u.scheme() == "https"
            && u.host_str() == Some(host)
            && u.username().is_empty()
            && u.password().is_none()
            && u.port_or_known_default() == Some(443)
    })
}
fn plain_attribution(value: &str) -> Option<String> {
    if value.len() > 4096 {
        return None;
    }
    // The Commons API often returns the author as an HTML link. Only the
    // visible text is exposed; the file description remains the credit link.
    let mut plain = String::new();
    let mut in_tag = false;
    let mut quote = None;
    for ch in value.chars() {
        if in_tag {
            if let Some(q) = quote {
                if ch == q {
                    quote = None;
                }
            } else if ch == '"' || ch == '\'' {
                quote = Some(ch);
            } else if ch == '>' {
                in_tag = false;
            }
        } else if ch == '<' {
            in_tag = true;
        } else if !ch.is_control() {
            plain.push(ch);
        }
    }
    if in_tag || quote.is_some() {
        return None;
    }
    let plain = plain
        .replace("&amp;", "&")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&nbsp;", " ");
    let plain = plain.trim();
    if plain.is_empty() || plain.len() > 2048 || plain.contains('<') || plain.contains('>') {
        return None;
    }
    Some(plain.to_owned())
}
fn commons_title(s: &str) -> String {
    s.strip_prefix("File:")
        .unwrap_or(s)
        .replace('_', " ")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}
fn parse_commons(
    file: &CommonsFile,
    v: &Value,
) -> Result<Option<(Source, CommonsImage, String)>, Error> {
    let pages = v["query"]["pages"]
        .as_array()
        .ok_or(Error::InvalidResponse)?;
    if pages.len() != 1 {
        return Err(Error::Ambiguous);
    }
    let page = &pages[0];
    if page.get("missing").is_some() {
        return Ok(None);
    }
    let title = field(page, "title")?;
    if commons_title(&title) != commons_title(file.as_str()) {
        return Err(Error::Ambiguous);
    }
    let info = page["imageinfo"]
        .as_array()
        .and_then(|a| a.first())
        .ok_or(Error::InvalidResponse)?;
    let description_url = field(info, "descriptionurl")?;
    let image_url = field(info, "thumburl")?;
    if !safe_url(&description_url, "commons.wikimedia.org")
        || !safe_url(&image_url, "upload.wikimedia.org")
    {
        return Err(Error::InvalidResponse);
    }
    let metadata = &info["extmetadata"];
    let plain = |key: &str| metadata[key]["value"].as_str().and_then(plain_attribution);
    let Some(license) = plain("LicenseShortName") else {
        return Err(Error::InvalidResponse);
    };
    let author = plain("Attribution").or_else(|| plain("Artist"));
    let license_url = plain("LicenseUrl").filter(|url| {
        Url::parse(url).is_ok_and(|u| {
            u.scheme() == "https"
                && matches!(
                    u.host_str(),
                    Some("creativecommons.org" | "www.creativecommons.org")
                )
                && u.username().is_empty()
                && u.password().is_none()
                && u.port().is_none()
        })
    });
    // Do not automatically display art when the API does not supply a usable
    // license and attribution. This deliberately excludes other licenses.
    let public_domain =
        license.eq_ignore_ascii_case("Public domain") || license.eq_ignore_ascii_case("CC0");
    let creative_commons = license.starts_with("CC BY ") || license.starts_with("CC BY-SA ");
    if !public_domain && !(creative_commons && author.is_some() && license_url.is_some()) {
        return Err(Error::InvalidResponse);
    }
    let mut src = source(
        Provider::Wikimedia,
        description_url.clone(),
        Some(license.clone()),
    );
    if let Some(author) = &author {
        src.attribution = format!("Wikimedia Commons / {author}");
    }
    Ok(Some((
        src,
        CommonsImage {
            description_url,
            author,
            license: Some(license),
            license_url,
            bytes: Vec::new(),
            mime: String::new(),
        },
        image_url,
    )))
}
static IMAGE_DECODERS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(2);
async fn normalize_image(bytes: Vec<u8>, mime: String) -> Result<(Vec<u8>, String), Error> {
    let permit = IMAGE_DECODERS.acquire().await.map_err(|_| Error::Busy)?;
    tokio::task::spawn_blocking(move || {
        let _permit = permit;
        normalize_image_bytes(&bytes, &mime)
    })
    .await
    .map_err(|_| Error::InvalidResponse)?
}
fn normalize_image_bytes(bytes: &[u8], mime: &str) -> Result<(Vec<u8>, String), Error> {
    if bytes.len() > IMAGE_LIMIT {
        return Err(Error::TooLarge);
    }
    let format = image::guess_format(bytes).map_err(|_| Error::InvalidResponse)?;
    let expected = match mime {
        "image/jpeg" => image::ImageFormat::Jpeg,
        "image/png" => image::ImageFormat::Png,
        "image/webp" => image::ImageFormat::WebP,
        _ => return Err(Error::InvalidResponse),
    };
    if format != expected {
        return Err(Error::InvalidResponse);
    }
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(2048);
    limits.max_image_height = Some(2048);
    limits.max_alloc = Some(48 * 1024 * 1024);
    let mut reader = image::ImageReader::with_format(std::io::Cursor::new(bytes), format);
    reader.limits(limits.clone());
    let (w, h) = reader.into_dimensions().map_err(image_error)?;
    if w == 0 || h == 0 || w > 2048 || h > 2048 || u64::from(w) * u64::from(h) > 4_194_304 {
        return Err(Error::TooLarge);
    }
    let mut reader = image::ImageReader::with_format(std::io::Cursor::new(bytes), format);
    reader.limits(limits);
    let decoded = reader.decode().map_err(image_error)?;
    // Return a bounded static image without metadata or embedded animation.
    let mut png = std::io::Cursor::new(Vec::new());
    decoded
        .write_to(&mut png, image::ImageFormat::Png)
        .map_err(image_error)?;
    if png.get_ref().len() <= IMAGE_LIMIT {
        return Ok((png.into_inner(), "image/png".into()));
    }
    let mut jpeg = Vec::new();
    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut jpeg, 85)
        .encode_image(&decoded.to_rgb8())
        .map_err(image_error)?;
    if jpeg.len() > IMAGE_LIMIT {
        return Err(Error::TooLarge);
    }
    Ok((jpeg, "image/jpeg".into()))
}
fn image_error(error: image::ImageError) -> Error {
    if matches!(error, image::ImageError::Limits(_)) {
        Error::TooLarge
    } else {
        Error::InvalidResponse
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    use serde_json::json;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[test]
    #[allow(
        clippy::unwrap_used,
        reason = "valid lyric fixtures must parse successfully"
    )]
    fn lyrics_search_returns_real_bounded_deduplicated_candidates() {
        let query = TrackQuery::new("Song", "Artist", Some("Album"), 180).unwrap();
        let row = |id: u64, title: &str, album: &str, duration: f64| {
            json!({
                "id": id, "trackName": title, "artistName": "Artist", "albumName": album,
                "duration": duration, "instrumental": false,
                "plainLyrics": "Actual plain", "syncedLyrics": "[00:03.42]Actual timed"
            })
        };
        let mut rows = vec![
            row(1, "Song", "Other", 179.0),
            row(2, "Song", "Album", 180.25),
            row(2, "Song", "Album", 180.25),
            row(3, "Other song", "Album", 180.0),
            row(4, "Song", "Album", 250.0),
            json!({"id":5}),
        ];
        for id in 10..30 {
            rows.push(row(id, "Song", "Other", 183.0));
        }
        let candidates = parse_lyrics_candidates(&query, &json!(rows)).unwrap();
        assert_eq!(candidates.len(), MAX_LYRICS_CANDIDATES);
        assert_eq!(candidates[0].id, 2);
        assert_eq!(candidates[0].duration_ms, 180250);
        assert_eq!(
            candidates[0].lyrics.synced.as_deref(),
            Some("[00:03.42]Actual timed")
        );
        assert_eq!(candidates[0].source.url, "https://lrclib.net/api/get/2");
        assert_eq!(candidates[1].id, 1);
        assert!(!candidates.iter().any(|c| (3..=5).contains(&c.id)));
        assert_eq!(
            candidates
                .iter()
                .map(|c| c.id)
                .collect::<HashSet<_>>()
                .len(),
            candidates.len()
        );
    }

    #[test]
    #[allow(
        clippy::unwrap_used,
        reason = "valid lyric fixtures must parse successfully"
    )]
    fn lyrics_search_does_not_invent_timing_or_offer_empty_instrumental_results() {
        let query = TrackQuery::new("Song", "Artist", None, 180).unwrap();
        let rows = json!([
            {"id":1,"trackName":"Song","artistName":"Artist","duration":180,"instrumental":false,"plainLyrics":"Plain"},
            {"id":2,"trackName":"Song","artistName":"Artist","duration":180,"instrumental":true},
            {"id":3,"trackName":"Song","artistName":"Artist","duration":180,"instrumental":false,"syncedLyrics":"  "},
            {"id":4,"trackName":"Song","artistName":"Artist","duration":180,"instrumental":false,"plainLyrics":"x".repeat(MAX_LYRICS_TEXT+1)}
        ]);
        let candidates = parse_lyrics_candidates(&query, &rows).unwrap();
        assert_eq!(candidates.len(), 1);
        assert_eq!(candidates[0].lyrics.plain.as_deref(), Some("Plain"));
        assert!(candidates[0].lyrics.synced.is_none());
        assert_eq!(
            parse_lyrics_candidates(&query, &json!({})),
            Err(Error::InvalidResponse)
        );
    }

    async fn mock_http(
        response: &'static [u8],
        limit: usize,
    ) -> Result<Option<(Vec<u8>, String)>, Error> {
        // This test-only client targets the loopback server. The production
        // constructor and all production endpoints remain HTTPS-only.
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", 0))
            .await
            .map_err(|_| Error::Network)?;
        let address = listener.local_addr().map_err(|_| Error::Network)?;
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.map_err(|_| Error::Network)?;
            let mut request = Vec::new();
            while !request.ends_with(b"\r\n\r\n") {
                if request.len() >= 8192 {
                    return Err(Error::TooLarge);
                }
                let mut byte = [0u8];
                stream
                    .read_exact(&mut byte)
                    .await
                    .map_err(|_| Error::Network)?;
                request.extend(byte);
            }
            stream
                .write_all(response)
                .await
                .map_err(|_| Error::Network)?;
            Ok::<(), Error>(())
        });
        let transport = HttpTransport {
            client: Client::builder()
                .no_proxy()
                .redirect(Policy::none())
                .timeout(Duration::from_secs(3))
                .build()
                .map_err(|_| Error::Network)?,
        };
        let mut state = RateState::new();
        let result = transport
            .get_inner(
                Provider::Lrclib,
                &format!("http://{address}/"),
                &[],
                limit,
                &mut state,
            )
            .await;
        tokio::time::timeout(Duration::from_secs(3), server)
            .await
            .map_err(|_| Error::Network)?
            .map_err(|_| Error::Network)??;
        result
    }

    #[tokio::test]
    async fn http_bounds_declared_and_chunked_bodies() -> Result<(), Error> {
        assert_eq!(mock_http(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 6\r\nConnection: close\r\n\r\n123456", 5).await, Err(Error::TooLarge));
        assert_eq!(mock_http(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n3\r\n123\r\n3\r\n456\r\n0\r\n\r\n", 5).await, Err(Error::TooLarge));
        assert_eq!(
            mock_http(
                b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                5
            )
            .await?,
            None
        );
        assert_eq!(mock_http(b"HTTP/1.1 429 Too Many Requests\r\nRetry-After: 120\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", 5).await, Err(Error::RateLimited));
        assert_eq!(mock_http(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}", 5).await?, Some((b"{}".to_vec(), "application/json".into())));
        Ok(())
    }

    fn track() -> Result<TrackQuery, Error> {
        TrackQuery::new("Song", "Artist", Some("Album"), 120)
    }
    fn lyric_response() -> Value {
        json!({"id":42,"trackName":"Song","artistName":"Artist","albumName":"Album","duration":120,"instrumental":false,"plainLyrics":"text","syncedLyrics":"[00:01.00] text"})
    }
    #[test]
    fn lyrics_require_title_artist_duration_and_album() -> Result<(), Error> {
        let q = track()?;
        let v = lyric_response();
        assert!(matches!(
            parse_lyrics(&q, &v)?,
            Some(Match {
                data: Data::Lyrics(_),
                ..
            })
        ));
        for (field, wrong) in [
            ("trackName", json!("Song (live)")),
            ("artistName", json!("Other")),
            ("albumName", json!("Other")),
            ("duration", json!(123)),
        ] {
            let mut mismatch = v.clone();
            mismatch[field] = wrong;
            assert_eq!(parse_lyrics(&q, &mismatch), Err(Error::Ambiguous));
        }
        let mut instrumental = v;
        instrumental["instrumental"] = json!(true);
        instrumental["plainLyrics"] = Value::Null;
        instrumental["syncedLyrics"] = Value::Null;
        assert!(matches!(
            parse_lyrics(&q, &instrumental)?,
            Some(Match {
                data: Data::Lyrics(Lyrics {
                    instrumental: true,
                    ..
                }),
                ..
            })
        ));
        Ok(())
    }
    fn recording() -> Value {
        json!({"id":"a77a9d9b-7d88-42de-89aa-dc74e12a791a","title":"Song","length":120000,"artist-credit":[{"name":"Artist","artist":{"id":"88c01cd4-c369-4a12-a92f-eed7dfa9bf9c"}}],"releases":[{"id":"33a4ad22-d933-43b6-b262-83474d0aab83","title":"Album"}]})
    }
    #[test]
    fn recording_rejects_ambiguous_and_truncated_candidates() -> Result<(), Error> {
        let q = track()?;
        let r = recording();
        let data = parse_recording(&q, &json!({"count":1,"offset":0,"recordings":[r.clone()]}))?;
        assert!(matches!(
            data,
            Some(Match {
                data: Data::Recording(Recording {
                    artist_id: Some(_),
                    release_id: Some(_),
                    ..
                }),
                ..
            })
        ));
        let mut other = r.clone();
        other["id"] = json!("98274738-578b-49bf-b064-ff97a20abfad");
        assert_eq!(
            parse_recording(&q, &json!({"count":2,"recordings":[r.clone(),other]})),
            Err(Error::Ambiguous)
        );
        assert_eq!(
            parse_recording(&q, &json!({"count":2,"recordings":[r.clone()]})),
            Err(Error::Ambiguous)
        );
        let mut ambiguous_release = r;
        ambiguous_release["releases"] = json!([
            {"id":"33a4ad22-d933-43b6-b262-83474d0aab83","title":"Album"},
            {"id":"b0faf940-b071-49cc-998d-c3146793b943","title":"Album"}
        ]);
        assert!(matches!(
            parse_recording(&q, &json!({"count":1,"recordings":[ambiguous_release]}))?,
            Some(Match {
                data: Data::Recording(Recording {
                    release_id: None,
                    ..
                }),
                ..
            })
        ));
        assert_eq!(
            parse_recording(&q, &json!({"count":0,"recordings":[]}))?,
            None
        );
        Ok(())
    }
    #[test]
    fn public_ids_and_archive_redirect_are_validated() -> Result<(), Error> {
        assert!(TrackQuery::new("/home/private/song", "Artist", None, 120).is_err());
        assert!(TrackQuery::new("song.mp3", "Artist", None, 120).is_err());
        assert!(TrackQuery::new("Song", "AC/DC", None, 120).is_ok());
        assert!(serde_json::from_str::<WikidataId>(r#""../../private""#).is_err());
        assert!(CommonsFile::parse("File:a.jpg|File:b.jpg").is_err());
        let target = Url::parse("http://archive.org/download/public/cover.jpg")
            .map_err(|_| Error::InvalidResponse)?;
        assert_eq!(archive_redirect(target)?.scheme(), "https");
        for url in [
            "https://archive.org.evil.test/file",
            "https://user@archive.org/file",
            "https://archive.org:8443/file",
            "http://127.0.0.1/file",
        ] {
            assert!(
                archive_redirect(Url::parse(url).map_err(|_| Error::InvalidResponse)?).is_err()
            );
        }
        Ok(())
    }
    #[test]
    fn artist_and_wikidata_link_are_not_name_guesses() -> Result<(), Error> {
        let id = Uuid::parse_str("88c01cd4-c369-4a12-a92f-eed7dfa9bf9c")
            .map_err(|_| Error::InvalidQuery)?;
        let artist = parse_artist(
            id,
            &json!({"id":id,"name":"Artist","relations":[{"type":"wikidata","url":{"resource":"https://www.wikidata.org/wiki/Q42"}}]}),
        )?;
        let Data::Artist(artist) = artist.data else {
            return Err(Error::InvalidResponse);
        };
        let qid = artist.wikidata.ok_or(Error::InvalidResponse)?;
        let entity = parse_wikidata(
            &qid,
            &json!({"entities":{"Q42":{"id":"Q42","labels":{"en":{"value":"Artist"}},"claims":{"P18":[{"rank":"normal","mainsnak":{"datavalue":{"value":"Portrait.jpg"}}}]}}}}),
        )?;
        assert!(matches!(
            entity,
            Some(Match {
                data: Data::Wikidata(Entity {
                    commons_file: Some(_),
                    ..
                }),
                ..
            })
        ));
        assert_eq!(
            parse_wikidata(&qid, &json!({"entities":{"Q42":{"id":"Q43"}}})),
            Err(Error::InvalidResponse)
        );
        Ok(())
    }
    #[test]
    fn commons_requires_validated_attribution_and_host() -> Result<(), Error> {
        let file = CommonsFile::parse("Portrait.jpg")?;
        let mut response = json!({"query":{"pages":[{"title":"File:Portrait.jpg","imageinfo":[{"descriptionurl":"https://commons.wikimedia.org/wiki/File:Portrait.jpg","thumburl":"https://upload.wikimedia.org/wikipedia/commons/thumb/a/b/Portrait.jpg/500px-Portrait.jpg","extmetadata":{"Artist":{"value":"<a href=\"https://commons.wikimedia.org/wiki/User:Creator\">Creator</a>"},"LicenseShortName":{"value":"CC BY-SA 4.0"},"LicenseUrl":{"value":"https://creativecommons.org/licenses/by-sa/4.0/"}}}]}]}});
        let (src, image, _) = parse_commons(&file, &response)?.ok_or(Error::InvalidResponse)?;
        assert_eq!(image.author.as_deref(), Some("Creator"));
        assert_eq!(src.license.as_deref(), Some("CC BY-SA 4.0"));
        response["query"]["pages"][0]["imageinfo"][0]["thumburl"] =
            json!("https://upload.wikimedia.org.evil.test/image");
        assert_eq!(parse_commons(&file, &response), Err(Error::InvalidResponse));
        Ok(())
    }
    #[test]
    fn image_decode_validates_type_dimensions_and_truncation() -> Result<(), Error> {
        let mut png = std::io::Cursor::new(Vec::new());
        image::DynamicImage::new_rgba8(8, 8)
            .write_to(&mut png, image::ImageFormat::Png)
            .map_err(image_error)?;
        let data = png.into_inner();
        let (normalized, mime) = normalize_image_bytes(&data, "image/png")?;
        assert_eq!(mime, "image/png");
        assert!(!normalized.is_empty());
        assert_eq!(
            normalize_image_bytes(&data, "image/jpeg"),
            Err(Error::InvalidResponse)
        );
        assert!(normalize_image_bytes(&data[..data.len() / 2], "image/png").is_err());
        let mut big = std::io::Cursor::new(Vec::new());
        image::DynamicImage::new_rgba8(2049, 1)
            .write_to(&mut big, image::ImageFormat::Png)
            .map_err(image_error)?;
        assert_eq!(
            normalize_image_bytes(big.get_ref(), "image/png"),
            Err(Error::TooLarge)
        );
        assert_eq!(
            normalize_image_bytes(&vec![0; IMAGE_LIMIT + 1], "image/png"),
            Err(Error::TooLarge)
        );
        Ok(())
    }
    #[tokio::test(start_paused = true)]
    async fn rate_gate_spacing_and_backoff() -> Result<(), Error> {
        let mut state = RateState::new();
        state.permit().await?;
        let start = Instant::now();
        state.permit().await?;
        assert!(Instant::now().duration_since(start) >= INTERVAL);
        state.backoff(Some(Duration::from_secs(60)));
        assert_eq!(state.permit().await, Err(Error::RateLimited));
        tokio::time::advance(Duration::from_secs(59)).await;
        state.permit().await?;
        assert_eq!(retry_after(Some("120")), Duration::from_secs(120));
        Ok(())
    }
    proptest! {
        #[test]
        fn accepted_wikidata_ids_are_safe_path_components(value in ".{0,80}") {
            if let Ok(id) = WikidataId::parse(&value) {
                prop_assert!(id.as_str().starts_with('Q'));
                prop_assert!(id.as_str().as_bytes()[1..].iter().all(u8::is_ascii_digit));
            }
        }
    }
}
