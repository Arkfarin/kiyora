# Kiyora Android performance and correctness audit — 2026-11-30

## Scope and findings

Reviewed Flutter rebuilds and image loading, the Android media service/JNI
bridge and document staging, playback/queue behavior, Rust PCM/audio, TDLib,
sync status and SQLite projections. Work was performed on the existing
`master` working tree; the original account data and unrelated untracked
files were preserved.

The Android jank reports exposed several concrete sources of excess work:

1. `PlaybackService.updatePlayback` reposted a foreground notification on
   each position update; periodic paused/idle states also repeated side effects.
   MediaSession position updates are now independent of notification promotion.
2. The PCM callback wrote a release atomic flag for each interleaved sample.
   Buffering transitions now occur at block boundaries, and the standalone
   sample counter uses relaxed ordering.
3. Several player paths materialized the entire SQLite `State` to retrieve a
   single track, artwork, lyrics, an existing queue membership, or playlist
   ordering. These paths now use indexed queries and preserve playlist
   duplicates and queue revision fencing.
4. SQLite `lower()` was only ASCII-aware, causing Cyrillic album/artist
   searches to miss case variants. A deterministic Unicode lowercase
   function and regression test cover this.
5. Playback position notifications caused unnecessary Flutter root/mini-player
   rebuilds. Selected fields now drive rebuilds, and artwork requests are
   shared, cancellable, digest-fenced and cached within 16 MiB / 64 entries.
   Display decoding is bounded by surface size; dynamic palette extraction
   uses a 128-pixel image.
6. Queue page responses and actions could outlive their revision or widget;
   they now reject stale results. Import history used to refresh on every
   event and build up to 1,000 children for a collapsed job; refreshes are
   coalesced and expanded file lists have lazy pages of 25 rows.
7. A ten-second Android main-looper stall could make a best-effort playback
   status update report a native-device failure and stop music. The JNI bridge
   now separates best-effort state updates from safety-critical controls.
   Failed seek/next/previous enqueue no longer tears down playback.
   Document staging handles cancellation, stream-close errors, and rollback
   following rename failures more safely.

## Verification performed

- Flutter analyze: no diagnostics. Flutter full suite: **108 passed,
  1 skipped**, including nine focused tests for queue races, selected
  rebuilds, image request lifetime and import pagination.
- `cargo test --workspace --locked --offline --jobs 2`: **240 passed,
  2 ignored, 0 failed** across the complete Rust workspace. SQLite
  playlist-order/duplicate and Cyrillic search tests passed, as did
  TDLib/sync/domain/protocol/snapshot/database and audio regressions.
- Rust `cargo clippy` for changed crates with `-D warnings`: passed.
  Kotlin `:app:compileProfileKotlin` for x86_64: passed.
- An opt-in native TDLib lifecycle test against the locally installed
  `libtdjson.so`: passed, without touching Telegram channel content.
- An x86_64 Flutter **profile-mode** APK was built, signed with development
  credentials, verified for 16-KiB ELF/ZIP alignment and installed on a
  headless Android 15 emulator. Its `MainActivity` cold launch completed
  without an AndroidRuntime crash; the login screen rendered normally.
  `adb shell am start -W` reported **1039 ms**, and an idle login-screen
  snapshot reported **138,661 KiB PSS / 255,548 KiB RSS**. Screenshot:
  `qa-results/kiyora_android_profile_2026-11-30.png`.
- The final **ARM64 Flutter profile APK** compiled successfully with all current
  Rust/Flutter/Kotlin fixes and passed signing, native-ABI, 16-KiB ELF and ZIP
  alignment checks. Output: `flutter/build/app/outputs/flutter-apk/app-profile.apk`
  (about 34 MiB), SHA-256:
  `d62b2ec59ea8bdf16fc3cc216063d44f539d91adfc1a7940f49bfdbffc5821cb`.
  It is meant for local profiling; an ARM64 physical device was not attached.
- The existing desktop profile's TDLib auth status returned `READY` and
  local library and playback-status reads succeeded. No account credentials
  or personal track metadata are reproduced here.

These are functional and isolated performance checks, **not a measured
before/after frame-time comparison**. The Android emulator has no authenticated
library and uses software rendering. Android `dumpsys gfxinfo` does not
measure Flutter's SurfaceView rasterization reliably. A physical ARM64 device
with an authenticated library is required to establish real scrolling FPS,
thermal behavior and Bluetooth/audio resilience.

## Reproduction

Build a locally installable Flutter AOT profile APK using:

```sh
KIYORA_ANDROID_ABIS=arm64-v8a bash flutter/tool/package_android.sh --profile
adb install -r flutter/build/app/outputs/flutter-apk/app-profile.apk
```

Use Flutter DevTools in profile mode while scrolling a long library, dragging
the queue, rapidly seeking, and expanding a 1,000-item import job. Capture UI
and raster thread frame times, allocations, and repeated runs under identical
conditions. The desktop account's `READY` state does not imply the emulator
is authorized; it has separate app storage.

Remaining investigation on a real phone: the Home screen issues up to six
bounded queries per coalesced library revision; a high-frequency sync burst
may still make them overlap. Also verify media notification/focus transitions
and provider cancellation on physical Android devices.
