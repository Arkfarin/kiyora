# KIYORA Obsidian — reliability checkpoint QA (2026-12-09)

Source branch: `feature/obsidian-ui`. This checkpoint is deliberately **not** a new release.

## Automated verification

| Check | Result | Scope |
| --- | --- | --- |
| `cargo fmt --all --check` | Pass | Rust workspace |
| `cargo clippy --workspace --all-targets --locked -- -D warnings` | Pass | Rust workspace, including waveform and reconnect tests |
| `cargo test --workspace --locked` | Pass | Rust unit/integration/doc tests; explicitly ignored native/manual tests remain ignored |
| `cargo test --locked -p vault-sync --test local_edit_outbox` | Pass (2/2) | Includes one-shot Telegram FLOOD_WAIT, durable retry and no duplicate delivery |
| `flutter analyze` | Pass | Whole Flutter application |
| `flutter test --concurrency=4` | Pass (352 passing, 1 skipped) | All Flutter tests after waveform golden updates |
| `flutter test test/backend_controller_test.dart` | Pass (25/25) | Includes permanent vs transient feed errors and profile fencing |
| `flutter test test/settings_surfaces_visual_test.dart test/desktop_shell_test.dart test/obsidian_gallery_test.dart` | Pass (27/27) | Includes narrow-screen settings adjustment and all gallery goldens |
| `flutter test test/player_inline_lyrics_test.dart` | Pass (4/4) | Includes 40 interrupted Artwork/Lyrics switches, overlay count and bounded scheduled callbacks |
| `flutter build linux --release` | Pass | Native GTK Linux release build |
| Android Gradle tests / release APK | **Blocked** | Pinned Android TDLib JNI binary absent (`arm64-v8a/libtdjson.so`); source preparation requires a slow external dependency download |
| Physical Android QA | **Not run** | `adb devices -l` did not list a connected device |

The waveform output uses a versioned, bounded local-only RMS/peak envelope and a separate paint-time RMS reduction for narrow viewports. No audio gain or playback thread timing is modified. Synthetic PCM tests cover actual silence, transient peaks, compressed signals, invalid samples and cancellation. Native cache invalidation tests reject stale envelope versions. **Real-world track comparisons across quiet, heavily mastered and dynamic recordings have not yet been completed on device.**

## Linux native motion evidence

The attached video was recorded from a **real Flutter Linux release binary**, running under an isolated Xvfb/openbox session with an offline synthetic test profile. It is not a widget-test animation or a browser recreation. The capture predates the later category-directory width adjustment; that layout adjustment was verified through Flutter tests separately.

- [Rapid panel switching video](linux-native-rapid-panels.mp4): 99 frames at 25 fps, 1280×800, showing 14 rapid clicks across information and lyrics panels.
- [Contact sheet](native-burst-contact-sheet.png): 18 frames sampled from the native video.
- [Input timing CSV](linux-native-burst-timing.csv): click timing evidence for the rapid sequence.
- [Library screen](native-release-library-1280x800.png): native UI with the full-collection download affordance absent.
- [Final settings screen](native-release-settings-final-1280x800.png): native GTK release rebuilt after the directory-width fix, at 1280×800 with the info panel open. Long category labels including «Воспроизведение» fit without intraword breaks.

No visible stacked context panels, duplicated controls or clipping were found in these frames. This validates that specific Linux interaction path, **not all possible animations or long-running sessions**. The synthetic profile has no Telegram credentials, so reauthentication is expected rather than proof of a successful live Telegram reconnection.

## Follow-up gates before release

1. Prepare pinned Android TDLib/Opus JNI artifacts and run native Android tests plus release APK build (no AAB).
2. Run Android player, waveform, inline LRC and 20–50 rapid-action smoke scenarios on an actual device; capture real device frames/video.
3. Run multi-hour resilience tests against loss/restore of Telegram and changing devices, including genuine FloodWait responses and concurrent edits from two devices.
4. Compare cached waveform against multiple real, fully downloaded tracks with different dynamics; confirm no repeated network acquisition.
5. Assess cache eviction with measured replay traces before introducing persistent frequency/favorite weights or schema migrations.
6. Review optional Audio Path, saved queues, interface density, Ctrl+P command palette and duplicate finder in their own tested checkpoints.

No new version tag or release has been published; a release requires the Android and end-to-end gates above.
