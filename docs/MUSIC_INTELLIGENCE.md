# KIYORA Music Intelligence

This integration uses public music catalogue data on demand. It never uploads
audio files or modifies the user's private Telegram vault in order to enrich a
track. Music Intelligence is optional; the player continues without network
access or without any provider.

## Sources and requests

| Provider | Public data sent or requested | When used |
| --- | --- | --- |
| [LRCLIB](https://lrclib.net/docs) | Title, artist, album and duration (seconds) | Manual lyrics search or an enabled automatic lyrics lookup |
| [MusicBrainz](https://musicbrainz.org/doc/MusicBrainz_API) | Public title/artist/album and duration as a recording search | Explicitly enabled metadata, artwork or artist lookup |
| [Cover Art Archive](https://musicbrainz.org/doc/Cover_Art_Archive/API) | A public MusicBrainz release ID | Enabled missing-album-art lookup after matching a recording |
| [Wikidata](https://www.wikidata.org/wiki/Wikidata:Data_access) | A public Wikidata item ID obtained from the matched artist | Enabled artist information/image lookup |
| [Wikimedia Commons](https://www.mediawiki.org/wiki/API:Imageinfo) | Public `File:` title obtained from Wikidata | Enabled artist image lookup, with license and creator metadata |

The request layer validates public music text to reject paths, URLs, control
characters, obvious audio filenames and UUIDs. No request contains Telegram
credentials, Telegram chat/channel/vault identifiers, local filesystem paths,
user-uploaded audio bytes or user-specific account identifiers. The provider
itself can see the client's IP address, requested public music metadata and
the application's User-Agent as with any ordinary HTTP request.

External lookups are opt-in in **Настройки → Музыкальные данные**. Provider
toggles and mobile-data permission are device-local. Clicking the manual lyrics
search is an explicit request and can work when automatic lyrics lookup is
off, but it will not override a disabled LRCLIB provider. Android checks
whether the active connection is metered before making requests; network
status detection errors fail closed. No whole-library scan runs at startup.

## Rate limits, reliability and response bounds

- The MusicBrainz Web Service documents an average maximum of **one request
  per second**, with a descriptive application User-Agent. The Rust client
  identifies itself as `Kiyora/<version> (https://github.com/arkfarin/kiyora)`
  and uses a shared 1.1-second rate gate per provider, including MusicBrainz.
- LRCLIB's [API documentation](https://lrclib.net/docs) requires considerate
  usage and documents HTTP 429 responses. This implementation observes
  `Retry-After` when supplied and backs off after failures; it never attempts
  the challenge-protected publication endpoints.
- HTTPS-only with proxies disabled, explicit restricted redirects for Cover
  Art Archive, five-second connection timeout and bounded requests. JSON
  responses are limited to 512 KiB; image responses to 2 MiB.
- One job runs at a time per profile, up to 24 are pending, and identical
  requests share the same in-flight result. Both positive and negative
  results are kept in a bounded in-memory TTL/LRU cache; errors and rate limits
  do not produce false negative cache entries.
- Profile changes and shutdown close the associated Rust lookup session and
  invalidate stale results. Optional provider failures cannot interrupt audio.

## Metadata provenance and licenses

MusicBrainz and LRCLIB responses include a public source URL. Wikimedia image
lookups use the imageinfo `extmetadata` fields to verify suitable licenses,
retain attribution, and reject unexpected hosts or oversized images. Album
artwork belongs to its rights holders; a MusicBrainz release ID is not a
blanket copyright license. Retrieved covers are displayed as external album
artwork and never represented as a user-owned file.

KIYORA retains the highest-priority user-edited lyrics. A delayed network
response cannot overwrite a manual text edit, and the local lyrics cache
evicts automatic entries before manual edits. Lyrics saved by the user and
already fetched lyrics stay available offline in the local profile-scoped
cache. Provider-fetched public artist, recording and artwork data for opened
tracks is saved in a separately bounded per-profile device cache with source,
attribution, license information and a seven-day expiry. It is never
uploaded to Telegram.

## Known limitations

- MusicBrainz matching is conservative; ambiguous recording matches are not
  automatically applied to a private Telegram track.
- The initial public provider integration returns the best confidence-ranked
  recording result only when it is unambiguous. The lyrics screen supports
  choosing among up to eight matching LRCLIB alternatives; selecting alternate
  MusicBrainz releases or artists is not yet implemented.
- The UI exposes source and attribution; license URLs and attribution can
  also require a clickable link in future enrichment detail views.
- Settings provide an on-demand entry point to the current song's enrichment
  panel. The cache-clear action deletes downloaded external lyrics and public
  music enrichment for the active profile, preserving manually edited lyrics.
- No audio duration for actual time spent listening is recorded in the
  `QualifiedListening` receipt. Wrapped does **not** synthesize total minutes
  from song durations. Historical receipts lacking a timestamp are excluded
  from time-based summaries, and day activity over 366 recorded days is
  explicitly marked as truncated.
- The filter engine currently uses the existing library projection, so
  unrecorded creation/addition timestamps cannot drive a truthful
  "date added" filter.

Reference policies: [MusicBrainz API rate limiting](https://musicbrainz.org/doc/MusicBrainz_API/Rate_Limiting),
[LRCLIB docs](https://lrclib.net/docs),
[Wikimedia API access policy](https://www.mediawiki.org/wiki/Wikimedia_APIs/Access_policy).
