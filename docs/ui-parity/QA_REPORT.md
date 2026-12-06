# KIYORA OLED Blue: UI and behavior evidence

**Review date:** 2026-12-06. The goal is Spotify-like information structure
and control density with original KIYORA identity and blue accent.

## Reviewed render evidence

| Image | Platform / reference condition | Scope |
| --- | --- | --- |
| [Before Linux](images/before-linux-local.png) | Local earlier KIYORA screenshot, 1280×580 physical pixels | Historic actual local screenshot; not comparable pixel-for-pixel to the new 1280×720 fixture |
| [After Linux 900×620](images/after-linux-900x620.png) | Rebuilt Flutter widget harness, Linux target, mocked library | Compact navigation; player retained |
| [After Linux 1440×900](images/after-linux-1440x900.png) | Rebuilt Flutter widget harness, Linux target, mocked library | Full sidebar, content shelves, player |
| [After Linux native onboarding](images/after-linux-native-onboarding.png) | **Actual Linux release app**, GTK/X11-on-Wayland window at 1280×720, isolated empty data directory | Real launch, OLED canvas, profile creation and native rendering |
| [After Android 393×873](images/after-android-home-393x873.png) | Flutter Android target, DPR 2, mocked library | Home with mini-player and navigation |
| [After Android library 360×800](images/after-android-library-360x800.png) | Flutter Android target, DPR 2, mocked library | Scrolling filters, compact actions and rows |
| [After Android player 393×873](images/after-android-player-393x873.png) | Flutter Android target, DPR 2, mocked library | Phone fullscreen player |
| [After Android portrait tablet](images/after-android-tablet-800x1280.png) | Flutter Android target, DPR 2, mocked library | Stacked player composition |
| [After Android native authorization](images/after-android-native-onboarding-redacted.png) | **Actual emulator app** x86_64, 1080×2400 physical px, light system theme | Authentication UI and system bars; temporary Telegram login QR fully redacted |

The home/library/player after images are **test fixtures**, not captured from
a production Spotify binary or a logged-in physical Android device. The two
explicitly labeled native onboarding images are real captures. Album covers
shown in fixture images are placeholders supplied by the test fixture and do
not prove live artwork parity.
Likewise, a standalone widget test does not prove GTK window placement, actual
MediaSession audio or input-method behavior.

## Measured changes independently reviewed after fixes

| Finding | Original rendered condition | Current rendered condition |
| --- | --- | --- |
| Desktop player center 900 dp | Play center x=427 | x=450, window center x=450 |
| Desktop player center 1440 dp | Play center x=798 | x=720, window center x=720 |
| Desktop player center 1280 dp queue | Play center x=688 | x=640, window center x=640 |
| Desktop center progress at 1920 dp | Overextended with window | Capped around 462 dp in fixture |
| Expanded library title | Duplicated title, inner heading wraps mid-word | One compact title; rows start ~70 dp earlier |
| Mobile 360 dp first track artwork | y≈452 dp | y≈342 dp, about 110 dp more usable height |
| Mobile 360 dp visible rows | Three complete track rows | Five complete track rows |
| Portrait Android tablet player | Side-by-side cluster despite portrait | Stacked cover and controls in portrait |

These are dimensions observed from the before/after **KIYORA** render
fixtures, not direct measurements against Spotify's proprietary design.

## Behavior and verification

- Silent local edits: ordinary like/unlike, created, sending, serverAck and
  reconciling transitions do not emit global SnackBars. Actual actionable
  errors remain visible and deduplicated.
- Persistent desktop preferences: left/right width, compact sidebar, selected
  context, current route and filters are stored per profile. Native window
  flags and normal geometry use the existing GTK channel. Temporary narrow
  window constraints do not replace saved user preferences.
- Automatic cache: production service already schedules a background
  `DownloadForOffline` after `Playing` for two seconds, with playback-priority
  scheduling and shared data ranges. New Rust test verifies durable, digest-
  checked unpinned cache; after service/cache reopen with FakeServer offline,
  playback decoder readiness and **zero further download calls**. It does not
  exercise the real audio device or automatic two-second trigger.
- Golden fixtures: deterministic dark/light text and component geometry
  snapshots in `flutter/test/goldens`. UI acceptance additionally uses the
  capture matrix; a passing golden is only regression protection.

## Check results and platform smoke

| Check | Result |
| --- | --- |
| `flutter analyze --no-pub` | **Passed: no issues** |
| `flutter test --no-pub` | **223 passed, 1 skipped, 0 failed** |
| Dark/light token component goldens | **2 passed**; baselines manually inspected |
| Android + Linux synthetic viewport screenshots | **Passed** for 360×800, 393×873, 412×915, 800×1280 and Linux 900×620, 1280×720, 1440×900, 1920×1080 |
| `cargo fmt --all --check` | Passed |
| `cargo clippy --workspace --all-targets --locked` | Passed with warnings from existing Rust code |
| `cargo test --workspace --locked` | Passed; optional real TDLib native test ignored without local pinned library |
| Android app's Gradle `:app:testDebugUnitTest --offline` | Passed |
| `./gradlew testDebugUnitTest --offline` across plugins | **Blocked**: third-party `file_selector_android` lacks locally cached Mockito, AndroidX test core and Robolectric. Not an application test failure |
| Android ARM64 release APK | Built; APK only, no AAB |
| Linux x64 release | Built, native process launched with Flutter Impeller |
| Android x86_64 emulator debug | Installed as an update to the existing debug-signed package; launched and resumed `MainActivity`, no matching fatal Java log lines found |

The release-signed x86_64 APK cannot overwrite the existing debug-signed
package: Android rejects the differing certificate. No uninstall or data
deletion was performed. Linux smoke was a bounded native launch and observed
no immediate fatal exception; it does not establish full profile/Wayland
end-to-end restoration. The release build artifacts live in
`flutter/build/app/outputs/flutter-apk/app-release.apk` and
`flutter/build/linux/x64/release/bundle/`.

## Remaining acceptance limitations

Current Spotify Android **December 2026** exact build screenshot and complete
pixel-by-pixel measurement were unavailable. The desktop reference version
1.3.8.620 was identified locally but not captured authenticated for accurate
geometry overlay; official and community link provenance are documented in
the reference matrix. Actual native Android UI with Telegram-account content,
real audio-output, cross-DPI monitor repositioning and tiled/floating Hyprland
geometry remain unmeasured end to end. Performance frame-time p50/p95/p99
before/after and Golden snapshots of *every* app screen are not established
by the host fixture and should not be reported as completed.
