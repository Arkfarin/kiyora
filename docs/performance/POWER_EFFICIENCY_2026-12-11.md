# KIYORA — Power and efficiency investigation (2026-12-11)

> This is a checkpoint report and a reproducible protocol, not an assertion that physical-device energy targets have been met. Code and synthetic tests can establish unnecessary wakeups; they cannot establish battery life.

## Repository and baseline environment

| Item | Observation before changes |
| --- | --- |
| Branch / baseline HEAD | `main` / `a60f5ad` (`v0.3.4`, matching `origin/main`) |
| Dirty tracked files | Earlier baseline was recorded before the first performance edits; at this integration checkpoint there were already several uncommitted Rust, Android, Flutter and Linux edits from independent workers. They were preserved and validated together. Unrelated untracked QA, build, output and image paths were left untouched. |
| CI on baseline HEAD | GitHub Actions Build run `48757906453` cancelled (not a passing baseline CI run) |
| Host | CachyOS Linux 7.3.8, x86_64; Rust 1.99.1; project Rust build cache present |
| Android hardware | `adb devices -l` returned no device |
| Profiling tools in PATH | `adb`, `cargo`, `gh`; `flutter`, `dart`, `perf`, `pidstat`, `powertop` not found in the initial shell PATH. Flutter 3.50.0 subsequently located at `/home/arkfarin/.local/share/kiyora-sdk/flutter-3.50.0/bin/flutter`. |
| Audio test baseline | `cargo test -p vault-media --locked --lib -- --test-threads=2`: 61 passed, 1 audio-hardware test ignored |

## Continuous and periodic activity map (code-grounded)

| Component | Original behavior | Trigger / required activity | Potential avoidable activity |
| --- | --- | --- | --- |
| PCM producer, `vault-media/src/pcm.rs` | Condvar timed wait 5 ms at full buffer or EOF | Decoder must fill SPSC ring while consuming; seek/stop/reserve changes are control events | Up to ~200 timeouts/s per non-consuming decoder, including EOF |
| Playback control, `vault-media/src/playback.rs` | `recv_timeout` bounded to 100 ms | Boundary/underrun checks while playing; accurate sleep deadline | ~10 timeouts/s even when idle or paused |
| TDLib, `vault-telegram/src/native.rs` and `client.rs` | Single send+receive loop with `td_receive(0.05)` | Incoming updates and outgoing requests; transport alive | ~20 empty receives/s when no Telegram traffic |
| Android `PlaybackService.kt` | Rust heartbeat ~1s updates MediaSession position; watchdog checks every 10 s | Play/pause/seek/focus/notification, stale active registration | Repeated unchanged Binder updates and idle watchdog Handler wakeups |
| Android WakeLock | `PARTIAL_WAKE_LOCK` with 10-minute cap and renewal during playback | Keep non-hardware native PCM decoding when screen is off | Must ensure releases on pause, stop, error, focus and teardown; no device duration measurements yet |
| Flutter Linux window state | `main.dart` polls `windowState` once per second | Persist window geometry and maximize/minimize events | Poll while geometry is unchanged; GTK already receives configure/state events |
| Flutter audio settings | `audio_controls_settings.dart` 1s timer while settings visible | Display sleep countdown and updated controls | Timer must not run in hidden screens or in background |
| Core maintenance | `service.rs` 30s schedule, `maintenance.rs` default 30s | Snapshot due by age/event/log threshold after idle and online checks | Periodic wake when thresholds cannot be met or offline |
| Music intelligence | `vault-music-intelligence/src/scheduler.rs` async scheduler | Explicit current metadata enrichment | Lower priority than playback and cancellable when unused |
| Telegram reconnect | Authorization watcher with exponential backoff up to 30s | Recover when connectivity returns | Repeated attempts while an OS-reported network is absent; requires native event integration to eliminate |

## Before/after evidence for the first checkpoint

| Signal | Before | After | Evidence class |
| --- | --- | --- | --- |
| Full PCM ring, 300ms without consumption | 59 wakeups | 7 wakeups | **Measured synthetic Rust test** on this Linux host; 88% fewer wakeups in this test |
| PCM producer after explicit pause with filled reserve | 5ms periodic timed wait in source | Condvar park until resume/seek/stop | **Code + deterministic lifecycle test**; original pause wake count not individually measured |
| PCM producer after EOF or failure | 5ms periodic wait | Condvar wait for control event | **Code + existing decoder tests** |
| TDLib empty receive timeout | 50ms (~20 per second theoretical) | 1s (~1 per second theoretical) | **Source-level timeout comparison**, plus fixture idle/latency/concurrency tests; native real-world power unmeasured |
| TDLib outgoing request latency | Tied to 50ms combined receiver loop | Event-driven dedicated sender | **Synthetic fixture test**; no live Telegram server measurement |
| Playback worker without active output | 100ms timeout | Blocking channel receive, or direct sleep deadline | **Code-level structural reduction**; no instrumented wake count yet |
| Android MediaSession steady play for 120s | 121 position updates | 13 gated updates | **Synthetic Kotlin gate test**; Binder traffic on device not measured |
| Android watchdog when idle/paused | 10s recurring Handler | Schedule only while playback/focus or promotion requires it | **Code and Kotlin tests**, pending ADB verification |
| Android WakeLock duration | Not measured | Not measured | ADB missing; do not infer improvement from code |

### Unavailable measurements

No physical Android or active instrumented Linux release app was available during the initial audit. CPU usage/time, scheduler wakeups, CPU frequency/idle residency, Android WakeLock duration, battery current/energy, PSS/RSS, heap, disk I/O, network bytes, playback and seek latency, audible underruns, UI p50/p95/p99, and real 24–48h soak **remain unmeasured** for before/after comparison. Release-build and CI results must be appended after the checks finish. Do not substitute the test wait counts above for these metrics.

## Reproducible physical Android protocol

Run only with a connected physical device, a reproducible release APK, and the same cached audio files and settings on each test repetition. Prefer an external USB power monitor or disconnect USB charging during battery-discharge measurements. ADB connection through USB can change the power measurement; `batterystats` alone is supporting evidence, not calibrated power measurement.

1. Record the device build, ROM, battery health/temperature, initial state of charge, network, speaker/Bluetooth, volume, screen state, selected formats, DSP, screen refresh rate and APK commit hash.
2. Before each run, capture `adb shell dumpsys power`, `adb shell dumpsys batterystats`, `adb shell dumpsys cpuinfo`, `adb shell dumpsys meminfo io.github.arkfarin.kiyora`, `adb shell dumpsys media_session` and `adb shell pidof io.github.arkfarin.kiyora`. Do not clear the user's global battery statistics as part of an automated script.
3. Repeat idle, paused (30min and several hours), local cached MP3/FLAC, Telegram stream, Bluetooth, speaker, screen off, background/Activity destroy, focus loss, network loss/recovery and 100 seeks/switches. Repeat at least three times with identical controls.
4. Capture Perfetto scheduling and power/wakeup tracks, Android Studio profiler and optionally Simpleperf; compare `kiyora-decoder`, `kiyora-audio`, `kiyora-tdjson`, `kiyora-tdjson-send`, Java service threads and Flutter raster/UI threads. Correlate with `batterystats` WakeLock intervals and actual audio dropouts.
5. For Poweramp/AIMP/Musicolet, compare **fully local** playback with the same audio format and output settings first; report streaming separately. Never compare a Spotify/Telegram network run with a wholly offline player as though the work were identical.
6. Keep raw samples, sample sizes and trial-to-trial variation; only claim a device power improvement when measured energy and sustained audio stability support it.

Linux measurements should use the actual release executable on Hyprland and compare visible, hidden, paused and playing states with sampled thread CPU (`pidstat`/`perf`), context switches (`/proc/<pid>/task/*/status`), FDs (`/proc/<pid>/fd`), RSS (`/proc/<pid>/status`), and I/O (`/proc/<pid>/io`). Do not enable `powertop --auto-tune` or change the user's PipeWire/governor settings.

## Additional local verification — working-tree checkpoint

These checks ran after the initial checkpoint on the same Linux host. The
working tree includes uncommitted changes and must not be described as a
released Android build. They verify correctness in selected workloads, not
actual phone energy use.

| Check | Observed result | Scope |
| --- | --- | --- |
| `cargo fmt --all --check` | Pass | Rust workspace source formatting |
| `cargo test -p vault-core --lib` | **65 passed, 4 ignored** | Local-first queue, retry, maintenance, cache and service regressions |
| `cargo test -p vault-media --lib` | **63 passed, 1 ignored** | PCM, streaming, effects, crossfade, boundary/seek, cache fault paths |
| `cargo test -p vault-telegram --test lifecycle` | **3 passed** | Test-only C ABI fixture, concurrency, cancellation, shutdown, reopen |
| Native receiver fatal-response regression | Pass within the TDLib ABI fixture | A malformed native JSON response exits the worker, fails pending calls and permits a fresh client without a 50 ms retry loop |
| Android physical screen-off / energy / WakeLock | **Not measured** | No device returned by `adb devices -l` |

An additional offline-recovery guard suppresses repeated authorization
activation attempts while TDLib reports a disconnected state. The first
activation attempt still runs, and TDLib connection-state events drive the
next attempt. The rest of the service's queued local-first work is preserved.
This is a source-level reduction in avoidable retry opportunities; its actual
network byte and CPU savings have not been measured.

Flutter and Linux visibility work is being checked against route visibility,
app pause/resume and pending status reads. `AppLifecycleListener` already
drives the app-wide `TickerMode`; UI-only screens apply route visibility
guards while native playback and synchronization remain independent.

### Additional activity inventory

| Source | Purpose / trigger | Visibility and scheduling after review | Evidence or unresolved measurement |
| --- | --- | --- | --- |
| Flutter root `AppLifecycleListener` | App background/foreground transitions | Common `TickerMode` disables offscreen UI tickers | Code inspection + widget tests; frame times still need DevTools |
| Track offline UI | View temporary offline/download status | 500 ms/2 s polls only on visible route/app; resume obtains fresh state | Focused route/lifecycle tests; no FRB count trace |
| Downloads manager UI | Display live downloads | 2 s poll only while visible; refresh after resume, with in-flight call guard | Focused tests; native download worker keeps running |
| Audio settings sleep countdown | Display a live remaining time | 1 s refresh only on visible settings route/app | Lifecycle/route widget tests; worker-side sleep deadline is independent |
| Playback progress and lyrics | Smooth visible playhead/lyrics | Hidden UI progress/tickers suspended; restore from latest state | Flutter widget tests; real render p50/p95/p99 not captured |
| Linux GTK geometry | Remember changed window size/state | 300 ms single debounce on configure/state events; no 1 s steady poll | Source-level + Linux release build + short isolated Wayland smoke |
| Telegram metadata enrichment | LRCLIB/MusicBrainz and artist/artwork requests | Existing scheduler uses `Notify` for queued requests | Request-count and cancellation profile still required |
| Streaming range reader | Deliver needed audio blocks and automatic cache | On-demand bounded range fetch; 30 s delay is an error-backoff path | Existing range reuse/seek/cancel tests; per-network-byte A/B unavailable |
| Native auth watcher | Restore authenticated session after failure | No timed network retry when TDLib reports disconnected; wake on state change | Source-level recovery gate; on-device network-change latency unmeasured |
| Vault maintenance | Snapshot owner repair/events/age | No timer when clean; event-triggered assessment or exact age deadline | `vault-core` maintenance tests; I/O counters not captured |
| Hidden waveform widget | Observe active-track waveform while downloads change | Suspend `jobRevision` subscription and 1 s retry when ticker/route is hidden; query once on return | Focused widget test reproduced 1→4 FRB mock reads from three hidden unrelated events before fix; post-fix 17 related widget tests pass |

No row above represents a measured number of kernel context switches. A
timeout bound is not a CPU-wakeup sample, and pausing a UI timer is not proof
of a proportional reduction in mWh. The missing measures are listed in
`docs/performance-baseline.md` and must be collected with the same APK or
Linux revision before claiming device-level savings.

## Integration validation and limitations

- Full Rust workspace suite (`cargo test --workspace --offline --locked --quiet`) passed after resolving two test-contract issues. First, the `MaintenanceConfig` documentation comment had unintentionally changed a generated IPC-schema description; a plain comment preserves the published schema, and `checked_in_schemas_match_the_runtime_boundary` passes. Second, the automatic-snapshot integration test read its “before” message count after enabling immediate event-driven maintenance; moving that checkpoint before activation of the lowered threshold removes the race. The focused snapshot test passed twice before the full suite rerun.
- `cargo clippy --workspace --all-targets --offline --locked -- -D warnings`, `cargo fmt --all --check`, Flutter analysis and 36 Android Kotlin/JVM tests completed without failures. The **final full Flutter suite after hidden-waveform gating passed 367 tests, with one skip**; 17 targeted waveform/lyrics/progress tests also passed and Flutter analysis found no issues.
- Linux release compiled successfully, including the GTK geometry changes, and a final incremental rebuild succeeded after the last Flutter changes. An isolated short smoke launched the release executable under temporary XDG config/data/cache directories on Wayland; the process remained alive after 5 seconds and was terminated by the test. At that instant `/proc/<pid>/status` showed `VmRSS: 230516 kB`, `Threads: 62`; `/proc/<pid>/fd` had 156 entries, `/proc/<pid>/io` showed `read_bytes: 210128896`, `write_bytes: 1953792`. The final-bundle smoke also remained alive after 4 seconds (`VmRSS: 228112 kB`, `Threads: 62`). These are **separate cold-start observations**, not memory leak evidence, representative playback averages or before/after savings.
- The prescribed Android native-source build was blocked by `curl` TLS EOF fetching pinned OpenSSL 3.5.9 from GitHub. A locally existing TDLib ARM64 binary was verified against its SHA-256 and revision manifest (`1.8.69`, `9d92b49bc5d0d2e29fe518239af647a88f8680e6`). The current Rust ARM64 bridge then rebuilt successfully. Direct Gradle assemble initially included unrelated `armeabi-v7a` Flutter libraries, and the project APK verifier correctly rejected that package. The final `flutter build apk --release --no-pub --target-platform android-arm64` succeeded with **only arm64-v8a**, 4 verified 16-KiB-compatible ELF libraries, ZIP alignment and valid APK signature. Result: `flutter/build/app/outputs/flutter-apk/app-release.apk` (29,363,226 bytes), SHA-256 `6608b2b686f0ea7021095379b6f32d989306d9ac8322bd452d53425ac3551af1`. This is a release build verified on Linux, **not an Android device smoke test**. Native source pins were unchanged.
- No Poco X7 Pro was attached: Android app PSS/WakeLock duration, MediaSession/FGS behavior across real Doze/HyperOS, audio underruns/seek under device load, CPU-frequency/idle residency, mWh, physical temperature and comparative/24–48h soak results remain **unmeasured**. Neither smoke RSS nor a shorter timer is an energy-efficiency result.

### Deferred work and hypotheses (not optimizations claimed as complete)

The current root `AppLifecycleListener` plus global `TickerMode` and per-route
guards are sufficient for this checkpoint's demonstrated hidden-UI timers.
They are **not** yet a cross-platform `PowerPolicyManager` covering Android
Battery Saver, Doze, charging, thermal state, active media decoder, network
transport and discretionary cache/enrichment queues. Add such a single
coordinator only when platform callbacks and backend scheduling can be tested
together, without coupling audio availability to Flutter widget lifetime.

Source inspection identified remaining possible UI hot spots; none has a
before/after runtime trace and none was modified just to change a benchmark:

- `lyrics_view.dart` may continue listening to playback and auto-scroll while
  retained behind a transparent `AnimatedOpacity` layer in `player.dart`.
  Verify with a hidden-route widget/frame trace before changing transition
  behavior.
- `track_enrichment.dart` uses `Image.memory` without explicit decode-width
  limits for 88/144 dp surfaces; evaluate actual raster/heap impact under
  many artwork cards before changing image quality.
- `lyrics_cache.dart` can parse up to 8 MiB JSON synchronously on the Dart UI
  isolate. Compare cached hot-read cost and isolate handoff overhead first.
- Home section refreshes may issue up to six FRB reads per library revision;
  revisions are already coalesced at 120 ms in `BackendController`. Profile
  payload sizes and changes before adding another cache or refresh layer.
- No physical 100k-track library, real Bluetooth route, Android HyperOS
  background kill, power measurement or competitive local-player study was
  available. The optional developer Performance Center and 24–48h soak are
  not demonstrated by these synthetic tests.
