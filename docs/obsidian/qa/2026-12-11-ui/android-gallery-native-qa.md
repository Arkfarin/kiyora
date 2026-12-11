# Android Gallery: native screenshot verification (2026-12-11)

## Environment and provenance

- **Device:** Android emulator `emulator-5568`, booted and foregrounded with `com.example.kiyora_gallery_qa/.MainActivity`.
- **Display:** `wm size` override **786 × 1704 physical pixels**; `wm density` override **320 dpi**. The corresponding Flutter logical viewport is **393 × 852 dp**.
- **App:** prebuilt **debug APK** from `.qa-local/ui-corrections-gallery-android/build/app/outputs/flutter-apk/app-debug.apk`, installed/launched by the prime agent. This standalone gallery imports the project's actual `kiyora_ui` package and `material_ui`, and runs offline.
- **Capture method:** `adb -s emulator-5568 exec-out screencap -p` to the PNG files listed below. App navigation, scrolling, buffering, and menu actions were driven by Android shell input; Android UI hierarchy (`uiautomator dump`) was used to check action labels, bounds and enabled state. Each output was inspected visually at its full native resolution.
- **Theme/state:** dark theme, Android density, text scale **100%**, default automatic viewport. All player state captures use the **same physical display, scroll offset, track, progress, and layout**; only the demonstration buffering switch was changed. Device status-bar clock/icons change independently.

## Screenshots

| PNG in this folder | Evidence |
| --- | --- |
| `android-gallery-library.png` | Default media library, navigation, media cards, action buttons and mini player. |
| `android-gallery-player-overview.png` | Player heading, artwork, track metadata, waveform and transport before scrolling. |
| `android-gallery-player-before.png` | Stable player action bar, transport, waveform and playback settings with buffering **off**. |
| `android-gallery-player-buffering.png` | Identical scroll position and size, buffering **on**; busy indicator around central pause icon and blue buffering switch. |
| `android-gallery-player-after.png` | Identical scroll position and size after buffering toggled **off**; busy indicator gone, ordinary play button restored. |
| `android-gallery-actionbar.png` | Overflow menu on player: enabled “Добавить в плейлист” and “Удалить”; disabled “Недоступно офлайн”. |
| `android-gallery-details.png` | Track-details header, artwork, four statistic cards, beginning of metadata table. |
| `android-gallery-details-table.png` | Metadata, technical/audio and lyrics-source tables with multiline Russian content. |
| `android-gallery-controls.png` | Buttons, enabled/disabled/secondary/destructive action groups, fields on component gallery. |
| `android-gallery-controls-loading.png` | Button loading spinner, loading label and explicit finish control. |
| `android-gallery-preview-options.png` | Preview configuration confirms Android density, dark theme, automatic viewport and 100% text scale. |

## Native observations

- The player action bar shows queue, track-details and an overflow trigger within the 393 dp viewport. It does not protrude beyond the right edge; adjacent action buttons have matching height in the captured state.
- The overflow menu fits within the screen, and Android accessibility reports `Недоступно офлайн` with `enabled=false` while the two other entries are enabled.
- The waveform, transport and primary action row retain the same positions in the before/buffering/after screenshots. The buffering switch and central transport busy indicator change as expected and return to their initial appearance.
- The metadata and technical table display Cyrillic labels and full multi-line values, including the long source description, without visible horizontal overflow or overlapping cells in the captured Android state.
- Component-gallery controls render their normal, destructive, disabled and busy states. The disabled button appears muted, and the loading button shows an activity indicator while it is disabled.

## Limits of this verification

This is a **native Android Flutter debug harness** rendering the production **UI kit**. It is **not** the production KIYORA Android application or a release APK. The gallery uses **synthetic offline tracks, artwork, waveform samples and UI state**. The captures do not exercise the Rust PCM/audio engine, native audio playback, TDLib, persistent profiles, database, downloads, network, wake locks, lifecycle performance or battery use. The buffering switch demonstrates UI state, not an actual transport/network stall.

Screenshots directly establish the **393 × 852 dp, 100% text scale, dark-theme Android** state only. Broader widths, RTL, 130%/200% scaling and physical hardware rendering are outside this native capture set; automated Flutter widget/golden tests cover some of those separately. A few `uiautomator dump` attempts reported `could not get idle state` while the animation was active; screenshots and subsequent successful UI dumps were used for verification. The pre-existing build was sufficient; **no rebuild, signing, Google services, Rust build or production code edit** was required for this screenshot pass.
