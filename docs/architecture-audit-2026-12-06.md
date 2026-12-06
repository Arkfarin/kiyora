# Kiyora architecture and performance checkpoint — 2026-12-06

This is a **partial implementation checkpoint** against the broader Android /
Linux native-player specification. It does not certify a release or a complete
Spotify-equivalent player. The starting revision was `4fbfe59`, version
`0.2.2+4`. The working branch is `master`.

## Confirmed defects and changes

| Area | Confirmed issue | Implemented checkpoint |
| --- | --- | --- |
| Playback queue | Flutter passed at most the loaded page to Rust | Rust resolves complete library/search/artist/album/favorites contexts through SQLite ID-only queries and selected track IDs, with session/generation fencing |
| Queue durability | Restored queue could have no initialized decoder, position or volume | Atomically coalesced position/volume checkpoint with occurrence token; paused state restored without autoplay; explicit Resume starts decoding at saved offset |
| Cached media | Auto-download and stream could request the same range separately; damaged cache entry could block playback | Shared bounded range request registry; verified playback-cache fallback on missing/tampered local entries |
| SQLite search | Prefix-only FTS for tracks disagreed with substring album/artist search | Additive trigram migration, Unicode-aware substring filtering, exact/prefix relevance and indexed candidates |
| Favorites | A single heart paged through the entire favorite list | Single indexed membership query, also available as a batch operation; stale Flutter futures are fenced by session/revision |
| Onboarding | Extended discovery could discard known candidates; no direct chat-ID fallback | Retains confirmed candidates, removes contradictory empty-state copy, supports manual numeric chat ID |
| Android playback | Five-minute pause timer could destroy the service state | Removed time-based logical session reset |
| Linux desktop | Volume control and Mute missing from the UI | Connected native volume action to desktop slider and Mute; restores previous audible slider level |
| Backend locks | Downloaded-only library read held the session mutex through cache and SQLite reads | Copies the reader/cache under a short lock, executes IO outside it, then rechecks active session to reject stale results |
| Linux CI | GTK smoke sometimes compared frames during Openbox's initial window resize | Larger Xvfb desktop, stable managed-window detection, normal close and early-exit checks |

## Reproducible SQL measurements

Command: `cd rust && cargo run --release -p vault-db --example query-benchmark -- 1000 10000 100000`.

These values are **synthetic SQLite microbenchmarks**, measured on the
development Linux host, 51 repetitions per operation. They are not UI frame
times, Android measurements, end-to-end audio switch times, or network tests.

| Rows | Substring search p50 / p95 / p99 | Full queue ID fetch p50 / p95 / p99 |
| ---: | ---: | ---: |
| 1,000 | 346 / 369 / 374 μs | 297 / 307 / 361 μs |
| 10,000 | 325 / 416 / 431 μs | 3,191 / 3,637 / 6,156 μs |
| 100,000 | 615 / 668 / 674 μs | 37,975 / 40,923 / 42,307 μs |

Results may vary substantially with hardware, storage, workload and cache.
The benchmark doesn't establish a before/after production-app baseline.

## Validation boundaries

- Full Flutter analyzer/tests and Rust workspace format, Clippy and tests must
  be run after all code changes settle. Relevant unit and widget regressions
  cover Unicode search, migration, loaded-page-independent queue, duplicate
  favorite IDs, discovery UI, native volume/mute and cache range reuse.
- Local Linux test host does not have Xvfb/Openbox. GTK startup acceptance is
  delegated to GitHub Actions; local smoke unit tests cover parser and state.
- No real Android device, Bluetooth routing, network impairment rig, power
  profiler or multi-device Telegram sync environment was used in this checkpoint.

## Requirements still open

- Gapless transition, next-decoder prefetch, crossfade, normalization,
  automatic audio-route recovery and measured underruns.
- A durable local-first mutation journal for Telegram-shared favorites,
  playlists and metadata, with idempotent conflict resolution.
- Fully persistent prioritized download queue with pause/retry, Wi-Fi/mobile
  network policy, favorite/collection downloads, durable retries and eviction.
- Complete history accounting for real listened time; independent homepage
  sections and meaningful listening-based ordering.
- Full media-library editing/multiselect, targeted Flutter state updates and
  the remaining Android/desktop native UX (tray, MPRIS volume integration,
  audio focus and route tests, keyboard shortcuts, cross-desktop smoke).
- Physical-device p50/p95/p99 frame-time and jank benchmarks, application
  startup latency, audio/FRB/lock-wait instrumentation, stress/regression
  validation at real scale, and signed stable release artifacts.

Do not create a stable release tag from this checkpoint alone.
