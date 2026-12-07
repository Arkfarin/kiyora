# Obsidian visual acceptance — independent gallery review

Date: 2026-12-07. Scope: offline `obsidian_gallery.dart` and shared UI kit,
not authenticated production screens. Verdict: **visual direction accepted;
production gate remains conditional**. The three reference journeys need
their own current native captures before mass migration is signed off.

## Evidence matrix

| Evidence | Viewport / scale | Theme / state |
| --- | --- | --- |
| [Linux library](images/gallery-native-linux-library.png), [player](images/gallery-native-linux-player.png), [settings](images/gallery-native-linux-settings.png), [details](images/gallery-native-linux-details.png), [controls](images/gallery-native-linux-controls.png) | Native GTK/XWayland, 1280×800 px, Linux density, text 1× | Dark, Russian, offline fixture, paused; existing debug bundle kernel 19:36 |
| [Android library](images/gallery-native-android-library.png), [player](images/gallery-native-android-player.png), [settings](images/gallery-native-android-settings.png), [details](images/gallery-native-android-details.png), [controls](images/gallery-native-android-controls.png) | Native emulator-5568, 786×1704 px, 320 dpi / DPR 2, 393×852 dp including system bars, text 1× | Dark, Russian, offline fixture, paused; APK built 19:30 |
| [Android tracks after scrolling](images/gallery-native-android-library-tracks.png), [player actions after scrolling](images/gallery-native-android-player-actions.png) | Same native Android configuration | Scroll reachability, fixed mini player, action grouping |
| `flutter/test/goldens/obsidian/` (11 images) | Host widget rendering, DPR 1, 393×852 / 900×700 / 1280×800 | Light/dark, Russian, scale 1× and settings 2×; deterministic local fixture |

Native captures are actual runtime screenshots, not golden files. Linux captures
were retaken in an isolated rootful XWayland display using the existing debug
bundle: the previous player and library screenshots had identical hashes, and
the previous settings screenshot displayed the player. All five replacements
have distinct SHA-256 hashes and the selected navigation/page title was visually
checked. Android navigation to all five pages worked on the existing APK;
the crash buffer was empty after navigation. No new builds were started by this
review. Both native binaries predate the waveform correction below and Android
also predates the last gallery fixture revision (e.g. buffering row). Do not
present these native images as evidence of the corrected waveform.

## Findings

**Settings — pass for component composition.** Group headers, icons,
descriptions, selected values and switches form a predictable scan path. The
light 900×700 and dark 393×852 at 200% text goldens show wrapping instead of
overlapping controls. The native Android screen's normalization description
wraps naturally; rows retain aligned trailing controls. The gallery is a sample
of grouped settings, not the actual category directory, search, back navigation
or desktop two-pane production implementation. Validate those separately.

**Player — original P1 waveform issue, corrected in goldens.** Native Android
and Linux and the initial player goldens showed a dotted line instead of
amplitudes. The stack inherited the slim slider height, so `_WaveformPainter`
had no vertical space to represent peaks. Reported to prime; the kit was updated
at 19:44, and the regenerated three player goldens at 19:45 show distinct bars
at 393×852, 900×700 and 1280×800. The actual seek thumb, elapsed and total
remain visible. This closes the visual fixture regression; repeat native
captures on updated binaries and verify seek at both edges. No claim is made
about production decoded amplitudes, playback accuracy or audio here.

**Library/details — pass for kit composition, P2 density.** Album and playlist
cards have consistent shapes, the current track has both a filled heart and
selected surface, and action buttons have stable widths and 8dp separation.
Details use four equal statistic cards on Linux and a readable 2×2 grid on
Android. Metadata labels and values align without visible horizontal overflow
in the dark native and light golden examples. The Android library initially
shows only the album section and filters above the fixed mini player; the
actual tracks become visible after scrolling. The Linux first frame exposes
one complete track and a partial second row. This is not blocked access, but
consider reducing artwork/toolbar height or placing track search/list higher
on compact production library layouts. Prefer density based on available height
and preserve tap targets. Android player queue/details actions also begin
below the system-bar fold in the native image; scrolling demonstrates they are
reachable. Gallery chrome consumes space, so reassess in the production shell.

**P2 contrast and state polish.** Dark unplayed waveform bars use the border
role (`#30323B` on black; roughly 1.65:1). The corrected bars are visible, but
weak on low-brightness OLED; consider a dedicated inactive waveform token with
at least 3:1 contrast where the graphic conveys seek position. Off-switch
outline and thumb also have low visual separation; compare enabled-off with
disabled-off states and retain a clear non-color position cue. The gallery's
unavailable equalizer description is blue like actionable values; muted
disabled styling would distinguish it. The native Android navigation system
bar is light grey even in dark mode: align system chrome with theme in the
actual app if its edge-to-edge policy permits. These are refinement items,
not findings of blocked actions or lost data.

## Acceptance and limits

The neutral black/graphite surfaces, restrained blue accent, real Cyrillic
font, equal-width action groups, prominent artwork/transport and fixed mini
player are a coherent direction consistent with the written Namida-inspired
interaction goals in `AUDIT.md`. The design is KIYORA's own, not a pixel-match
to Namida. No visible horizontal overflow, broken glyphs or overlapping actions
were found in the inspected default-size samples. The 200% settings golden
keeps titles, controls and values legible; the large text consumes vertical
space normally and needs scrolling.

The existing local `.qa-local/obsidian-gallery-test-final.log` recorded 21/21
tests passing before the waveform fix: 11 goldens, 5 interaction tests and
5 compact 320×780 / 200% layout tests. This is existing test evidence, not a
new run by the reviewer. All 11 goldens were visually inspected (including
the regenerated player goldens). Native Android was manually navigated and
scrolled; Linux pages were manually captured through native window input.
No manual TalkBack, keyboard-only journey, RTL, 150% native text, 320dp native,
1440dp native, light native, production profile/sync/audio/metadata or actual
Android hardware validation was performed in this review.

Next gate: capture updated native player on both platforms, verify production
settings directory/search and back/two-pane behavior, fullscreen player with
real and absent waveform, and library/details with real or controlled host
fixture data. Keep host-rendered widget fixture evidence explicitly labeled.
Approve mass migration only once those reference screens preserve callbacks
and state and their native visual evidence is reviewed. No production/gallery
code changes, commits, pushes, releases or CI were performed by this reviewer.

## Production Linux release — follow-up native acceptance

Ran the existing `flutter/build/linux/x64/release/bundle/kiyora` release
(built at 19:53 local; executable SHA-256
`f508c5298b97a3afb61ffc551149b9cb4f10a552ceb0ce584b02f1b5cc0eb7ce`)
at 1280×800, DPR 1, dark theme, Russian UI, default text scaling, GTK/XWayland
in isolated rootful display `:91`. The original QA fixture was copied from
`.qa-local/linux-final-fixture-gFg93o/data` into a new disposable directory
`.qa-local/obsidian-production-linux-qa.x4C2qo/data`; `KIYORA_DATA_DIR` and
`XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_CACHE_HOME`, `XDG_STATE_HOME` all pointed
inside the disposable root. Only the copied UI preferences were changed to
1280×800/dark. The fixture contains three four-second test tracks (Alpha,
Beta, Unavailable), two locally cached. No user account, real library,
Telegram authentication, source edits, heavy rebuild or Android access.

| Native evidence | Verified behavior |
| --- | --- |
| [Home](images/production-native-linux-home.png) | Release launches into seeded offline library; three tracks displayed. |
| [Settings directory](images/production-native-linux-settings-directory.png), [Playback category](images/production-native-linux-settings-playback.png) | Category directory and detail pane coexist. Clicking playback changes content and selected category without opening unrelated controls. |
| [Settings search](images/production-native-linux-settings-search.png) | Typing `telegram` returns two matching categories (Account and Sync), with matching setting descriptions. Clear button restores directory; desktop back returns to library. |
| [Library](images/production-native-linux-library.png) | Three real fixture rows, distinct filters, search, favorites and overflow. |
| [Track detail](images/production-native-linux-details.png), [scrolled](images/production-native-linux-details-scrolled.png) | Alpha overflow → Сведения opens detail sheet; equally sized favorite/download actions and separated metadata. Scroll reveals file size, WAV codec, 706 kbps and 4-second duration. |
| [Library while playing](images/production-native-linux-library-playing.png), [playing panel](images/production-native-linux-playing-panel.png) | Clicking cached Alpha changes transport to pause and advances progress (0:00→0:02). The right-hand playing panel opens and displays real track metadata; narrow actions stack. |
| [Queue panel](images/production-native-linux-queue-panel.png) | Queue opens with all three entries; see state mismatch below. |

**P1: settings directory width.** At 1280×800 the 280px directory pane
breaks `Воспроизведение` into `Воспроизведен` / `ие`. The adjacent detail
pane has ample room. Increase directory width or reduce category row
horizontal padding/icon/chevron allocation where appropriate; test the
common Cyrillic category labels at 900/1280px and text 1×/2×. Other control
grouping and two-pane search work as intended.

**P1: playback identity disagreement after unavailable item.** After the
short cached Alpha/Beta tracks advanced to the uncached Unavailable entry,
the queue highlighted Unavailable as `Сейчас играет`, while the bottom
player displayed Beta, paused, at 0:00/0:00. The mismatch persisted after
navigating away/back and waiting. This is a production observation, not a
diagnosis of root cause or evidence of audio output. Align the displayed
track identity and queue cursor with the backend playback/failed state and
give the unavailable track an explicit status. Reported to prime.

**Fullscreen player is not reachable through the Linux production shell.**
`flutter/lib/app/music_shell.dart:291–297` explicitly routes Linux openPlayer
to the right-hand `ContextPanel.playing` rather than the `FullscreenPlayer`
route. The mini-player expand icon opens that panel successfully; no
fullscreen screenshot is claimed. The production panel and bottom transport
use ordinary seek progress in this runtime, so real waveform appearance and
fallback need native Android/fullscreen validation or a future Linux route.

Runtime stayed active across all journeys; no fatal exception was visible in
the captured runtime log. Nonfatal GTK/ATK and portal mount warnings were
present. Fullscreen playback, real sound output, online sync and large-library
performance were outside this smoke. Native Linux settings/library/details
journeys are now verified with the production release; remaining P1 issues
prevent unconditional acceptance. Android emulator handed off to worker-2
before starting this run.
