# UI regression QA — 2026-12-11

Scope: fullscreen player buffering, shared information tables, and adaptive actions. Android signing, Play Protect and release publishing are outside this checkpoint.

## Automated validation

- `flutter analyze --no-pub`: no issues found.
- `flutter test --no-pub test/player_buffering_layout_test.dart`: 21 passing tests, including three repeated state cycles per viewport, rapid seeks, delayed mock transport, accessibility, and production `FullscreenPlayer` geometry/goldens.
- `flutter test --no-pub test/info_table_geometry_test.dart test/obsidian_action_bar_layout_test.dart`: 82 passing tests. Table matrix: 320/360/393/412/600/900/1280 dp, scales 1.0/1.15/1.3/1.5/2.0, LTR and RTL; standalone loose constraints and goldens. Action groups and overflow tested at compact and expanded widths, including requested phone widths and scales; compact player actions tested separately.
- Combined gallery, table, action and buffering regression run: 124 passing tests with goldens verified without updating. The two existing gallery details goldens were intentionally updated after reviewing the actual alignment differences.
- `cargo test --manifest-path rust/Cargo.toml --workspace --locked`: 418 passed, 10 ignored, zero failures.
- Android `./gradlew :app:testDebugUnitTest --console=plain`: 36 passed, zero failures.

## Native captures

The screenshots below are actual native UI Gallery renders, using offline demo data. Android uses a temporary standalone debug gallery APK on an x86_64 emulator (393 x 852 dp, 2x density), and Linux uses an isolated native GTK/Xvfb gallery (1280 x 800). The buffering switch in the demo simulates the playback state: it is not an indicator added to production player controls. The screenshots do not establish real network/audio behavior, nor are they screenshots of the logged-in production right panel. Production fullscreen layout is exercised separately by the mock-backed widget tests.

| State | Android | Linux |
| --- | --- | --- |
| Before buffering | [Screenshot](android-gallery-player-before.png) | [Screenshot](linux-gallery-buffering-before.png) |
| Buffering | [Screenshot](android-gallery-player-buffering.png) | [Screenshot](linux-gallery-buffering-during.png) |
| After buffering | [Screenshot](android-gallery-player-after.png) | [Screenshot](linux-gallery-buffering-after.png) |
| Details table | [Screenshot](android-gallery-details-table.png) | [Screenshot](linux-gallery-details.png) |
| Overflow menu | [Screenshot](android-gallery-actionbar.png) | — |

The Linux window's bottommost 22 px were outside the physical capture due to the window decoration; the player transport, actions and metadata are visible. Android before/during/after captures use the same scrolled viewport. The overview captures show the complete artwork separately. Physical-phone and authenticated real-stream playback checks are not covered by this run.

Production player golden references: [before](../../../../flutter/test/goldens/player-seek-before.png), [buffering](../../../../flutter/test/goldens/player-seek-buffering.png), [after](../../../../flutter/test/goldens/player-seek-after.png).
