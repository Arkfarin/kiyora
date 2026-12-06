# Spotify ↔ KIYORA visual parity ledger

Created 2026-12-06. All sizes below are **logical dp** unless specified.
Spotify and KIYORA are evaluated with separate actual interfaces on Android
and Linux. A web thumbnail establishes visual vocabulary, but does not prove
a particular Spotify build's exact widget sizes. Never extrapolate missing
measurements from a scaled media thumbnail.

## Reference provenance

| Reference | Version/date actually established | Source | Use |
| --- | --- | --- | --- |
| Spotify Desktop installed locally | **1.3.8.620.g39b276d5d7ac**, queried 2026-12-06 with `spotify --version` | Local Linux package | Target desktop release; still needs direct screenshot/capture for full geometry |
| Spotify Desktop main app | Spotify's official June 20, 2023 redesign announcement (not the 2026 binary) | [Spotify Newsroom](https://newsroom.spotify.com/2023-06-20/spotify-desktop-experience-redesign-your-library-now-playing-views-customize/) | Left library / center / right Now Playing / persistent player architecture |
| Spotify Desktop current help | Community FAQ last updated **2026-09-29** | [Spotify Community FAQ](https://community.spotify.com/forum/en/kb/articles/929-faq-the-new-spotify-app-for-pc-and-mac) | Current organization and library entry points; exact layout pixels unverified |
| Spotify Android phone | Screenshot from Spotify community, **2026-04-09**, Android Spotify **9.1.40.1486** (user report) | [Community reproduction](https://community.spotify.com/forum/fr/discussion/7402023/bottom-bar-and-now-playing-cover-options-when-searching-within-a-playlist) | Phone mini-player/playlist/footer; do not silently treat it as a December 2026 build |
| Spotify Android tablets/foldables | Update reported **2026-04-16** | [9to5Google](https://9to5google.com/2026/04/16/spotify-tablet-foldable-redesign-update/) | Dedicated multi-pane tablet, bottom tabs and player/context layout |

References are linked here rather than checking Spotify-owned images or
fonts into the KIYORA repository. The app's own screenshots belong in
`qa-results/` or a reviewed release evidence package.

## Intended page and interaction mapping

| Surface | Android | Linux | KIYORA implementation/review target |
| --- | --- | --- | --- |
| Home | Compact greeting, quick tiles, horizontal media shelves | Recent cards, compact top controls, adaptive columns | `features/home/home_view.dart`; verify artwork/card density |
| Global search | Tab + search field, no unexpected keyboard focus | Centered top search with Ctrl+K | `app/music_shell.dart`, library query |
| Library | Single-row scrolling filters, list of 56/64 dp | Resizable/collapsible left sidebar, filter/search | `features/library/library_view.dart`, `core/widgets` |
| Playlist/album/artist | Artwork header, play, compact track list | Artwork and tracks in central pane | `library_view.dart` |
| Now playing | Fullscreen artwork and controls, swipe to dismiss | Right context selected by user | `features/player/player.dart`, `music_shell.dart` |
| Queue and lyrics | Dedicated modal/route | Context tabs and accessible buttons | `features/queue`, `features/lyrics`, `music_shell.dart` |
| Persistent player | Mini-player above tabs | 80 dp full-width bottom bar | `features/player/player.dart` |
| Track actions | Relevant bottom sheet | Context menu | `features/library/track_actions.dart` |
| Offline/downloads | Real download/pin controls | Real cache status/queue | `features/settings/downloads_view.dart`, Rust service |
| Profile/settings | Profile settings, theme, account, cache | Account/context and persistent window state | `features/settings`, `core/state/ui_preferences.dart` |
| Onboarding/auth | Real profile and storage flow | Real login and storage flow | `features/onboarding/onboarding.dart` |

## Viewport matrix and evidence status

| Target | Viewport | Theme | Test environment | Status |
| --- | --- | --- | --- | --- |
| Android small | 360×800 | OLED | Host Flutter fixture | Captured and independently reviewed; native parity outstanding |
| Android standard | 393×873 | OLED | Host Flutter fixture | Captured; native parity outstanding |
| Android large | 412×915 | OLED | Host Flutter fixture | Captured; native parity outstanding |
| Android tablet | 800×1280 | OLED | Host Flutter fixture | Captured and independently reviewed; portrait player fixed |
| Linux minimum | 900×620 | OLED | Host Flutter fixture | Captured; transport recentered |
| Linux HD | 1280×720 | OLED | Host Flutter fixture | Captured; transport recentered |
| Linux workspace | 1440×900 | OLED | Host Flutter fixture | Captured; transport recentered |
| Linux FHD | 1920×1080 | OLED | Host Flutter fixture | Captured; transport recentered |
| Linux HiDPI | logical and physical sizes recorded | OLED / light | Desktop app | Pending scaling comparison |

The host-only widget harness `flutter/test/android_visual_qa_test.dart`
captures synthetic content at 390×844 dp and all listed phone/tablet viewports,
DPR 2, under `qa-results/android-ui`. Linux target captures are DPR 1 under
`qa-results/linux-ui`.
It is **not** a device screenshot and does **not** validate Android IME,
system bars, MediaSession or a real Telegram session. Review image files
manually before making any pixel parity claim. Existing `qa-results/initial.png`
is an older Linux screenshot; see test logs for conditions.

See [QA_REPORT.md](QA_REPORT.md) for local builds, measurements and the
reviewed evidence images preserved in `docs/ui-parity/images/`.

## Acceptance measurements

Compare panel proportions, intrinsic row heights, artwork dimensions, 4/8/12/16
spacing rhythm, typography (line height, emphasis, truncation), selection
behaviors, keyboard/touch/focus states, drag affordances, Back, density and
overflow at every target width. Capture first render, open menus and playback,
record deviations, fix, then capture again. Preserve original media artwork
and actual KIYORA actions; don't fabricate unavailable Spotify features.
