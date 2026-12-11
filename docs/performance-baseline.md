# Kiyora performance baseline — 2026-12-11

This document is a **measurement ledger** and a reproducible protocol. It does not certify device battery life, the production TDLib network stack, or audio smoothness. Numbers are explicitly classified as **observed**, **test assertion**, **static timeout bound**, or **not measured**. Compare any new run against the same workload and hardware; attach the raw test output or trace before making power or latency claims.

## Environment and provenance

| Item | Observation |
| --- | --- |
| Collection time | 2026-12-11, approximately 21:19 Asia/Bishkek (UTC+06:00) |
| Repository | `main`, `git rev-parse --short=12 HEAD` = `a60f5ad871a4` |
| Working tree | **Dirty**: concurrently edited Rust TDLib, PCM, playback and Android files; results capture the *working tree at test execution*, **not** a reproducible clean-commit release. No edits to those files were made while preparing this report. |
| Host | Linux `7.3.8-1-cachyos`, `x86_64` |
| Rust toolchain | `rustc 1.99.1 (58cf8f9c3 2026-10-13)`; `cargo 1.99.1 (5f94df478 2026-08-27)` |
| Local tools checked | `cargo`, `rustc`, `adb` available; `perf`, `powertop`, `strace`, `bpftrace`, `pidstat`, `hyperfine`, `flutter` absent from `PATH` |
| Real Android | `adb devices -l` reported **no devices** |
| Running Kiyora and OS profiling | No running Kiyora process available for per-thread or OS scheduler sampling in this audit |

Note: earlier documents (`docs/PERFORMANCE_ARCHITECTURE_2026-12-05.md` and `docs/architecture-audit-2026-12-06.md`) contain different historical synthetic SQL benchmarks; they must not be silently merged with current-run measurements.

## Measured Rust checks

Executed from `rust/` using the offline lockfile and the existing test instrumentation:

```bash
CARGO_BUILD_JOBS=2 cargo test --offline --locked -p vault-telegram --test lifecycle abi_worker_correlates -- --nocapture
CARGO_BUILD_JOBS=2 cargo test --offline --locked -p vault-media --lib full_pcm_buffer_idle_worker_wakeups_are_bounded -- --nocapture
```

| Workload / outcome | Captured result | Interpretation |
| --- | --- | --- |
| TDLib ABI fixture: correlation, 40 concurrent requests, cancellation/timeout, close/reopen | **Observed test result:** 1 passed, 0 failed, 2 filtered; test execution reported **0.45 s** | Executed with a **test-only C ABI double**, not a live Telegram account. This runtime includes more than the idle sampling window. |
| TDLib fixture idle receive loop | **Test assertion passed:** difference in `td_fixture_receive_calls()` over **250 ms** is **at most 2 calls** | Exact observed count is **not printed**; the assertion gives a bound for this test run, **not** a measured real TDLib/kernel wakeup count. |
| TDLib fixture send while receiver is idle | **Test assertion passed:** request reply in less than **500 ms** | This is a broad regression threshold, not measured latency P50/P95/P99 or a production guarantee. |
| PCM synthetic cached audio, full ring without draining | **Observed test counter:** **7 producer-loop wakeups in 300 ms**; 1 passed, 0 failed, 62 filtered; test execution reported **0.35 s** | One short sample from `full_pcm_buffer_idle_worker_wakeups_are_bounded`; the test counts *decoder Condvar-loop returns*, not scheduler interrupts or mAh. |

Do not interpret `7 / 0.3 = 23.3` as the continuous wakeup rate of a phone: this is only a descriptive average over **one short, synthetic sample**, including state-transition effects. Re-run 5–10 times on fixed hardware, report distribution and cross-check scheduler trace. In particular, the fixture's idle TDLib behavior cannot prove the real library's internal scheduler behavior.

The parallel checkpoint in `docs/performance/POWER_EFFICIENCY_2026-12-11.md` separately reports **59 before / 7 after** PCM fixture wakeups over 300 ms. That historical before value was **not rerun independently for this ledger** and no matching pre-change build was retained here; cite the original checkpoint and its own provenance if comparing these synthetic tests. An attempted `cargo run --offline --locked --release -p vault-db --example query-benchmark -- 1000 10000` was **interrupted during the initial release dependency compilation**, while other workspace tests and Clippy were active. It produced **no SQL timing measurements**, so this ledger makes no current-run SQL performance claim.

## Static scheduling opportunities (not measured wakeups)

At the beginning of the audit, before parallel implementation changes, the source showed `td_receive(0.05)` (`rust/crates/vault-telegram/src/native.rs`), an audio command `recv_timeout(100 ms)` (`rust/crates/vault-media/src/playback.rs`) and a decoder `Condvar.wait_timeout(5 ms)` in full/terminal buffer states (`rust/crates/vault-media/src/pcm.rs`). Simple `1 / timeout` arithmetic gives **approximately 20**, **10** and **200 scheduled timeout opportunities per second**, respectively, in those waiting states. These are **static nominal rates**, not evidence of that many kernel wakeups, CPU context switches, TDLib threads or battery drain. Actual rates depend on work, signals, spurious wakes, timeouts and cancellation; concurrent running instances multiply work.

During this audit the working tree was being optimized by other agents. Source inspected after their changes showed:

| Path | Observed implementation at review time | Static consequence and remaining risk |
| --- | --- | --- |
| `vault-telegram/src/native.rs`, `client.rs` | `td_receive(1.0)` plus independent sender waiting on a request channel | Idle receive timeout opportunity is nominally **~1/s** (versus 20/s previously), but send/cancel/shutdown correctness and real TDLib behavior require profiling. This introduces another **Rust sender thread** while retaining a single receiver. |
| `vault-media/src/playback.rs`, `sleep_timer.rs` | `recv_timeout(≤100 ms)` while actively playing; blocking command receive while stopped/paused without an active timer; timed deadline when armed | Active playback still has nominally **≤10 timeout checks/s** for EOF/progress/buffering. Idle state can avoid periodic control-thread timeouts; external events can still wake it. Verify timer and platform callbacks. |
| `vault-media/src/pcm.rs` | Indefinite Condvar wait at EOF/failure or after an **explicit pause** has filled its reserve; while full and not explicitly paused, adaptive **24 ms** after recent consumption, **64 ms** after inactivity | Nominal full-ring timeout opportunities become **~41.7/s active** or **~15.6/s otherwise idle but unpaused**, versus ~200/s before. The newer `set_paused` control path parks a full paused decoder until resume/seek/stop; confirm that control propagation, resumed decoder latency and hardware underruns. |
| `vault-core/src/service.rs`, `maintenance.rs` | `tokio::select!` with notification/channels and `sleep_until(next_maintenance)`; default check interval **30 seconds**, idle threshold **15 seconds** | At most one *configured maintenance check deadline* per 30 seconds by default, subject to actor activity and configuration; not a fast poll. Snapshot work is conditional on sync readiness, online mode, idle, owner and pending-operation checks. |
| `vault-media/src/stream.rs`, `vault-core/src/backend.rs` | On-demand **256 KiB** range requests, bounded dedup/cache and one speculative range; automatic cache request after actual Playing + one 2-second delay | No unconditional short-interval network poll found on these paths. A started download or TDLib's independent activity can still use background network; capture bytes per state. |

Thread budget is **not measured**: visible Rust code creates a TDLib receiver and sender, a playback control thread and decoder thread(s), plus a lazy decoder reaper, while TDLib, Tokio, CPAL/rodio and Android can own further threads. Do not report the counted source constructors as the OS thread total. The original `td_receive` timeout is no longer current code; do not compare test results without preserving a before-revision and using matched scenarios.

## Missing runtime measurements

| Metric | Status | Evidence required |
| --- | --- | --- |
| Kiyora idle CPU, runnable time, context switches, per-thread wakeups | **Not measured** | Live Linux profile/release process + `pidstat`, `perf sched`, `/proc/<pid>/task/*/schedstat`; Android Perfetto `sched`, `freq`, `idle` |
| Device power (mW), mAh/hour, screen-off battery percentage/hour, deep sleep time | **Not measured** | Real Android, stable thermal/network/load conditions, unplugged A/B repeated windows, Perfetto + batterystats and preferably external power measurements |
| Android background playback, thermal throttling, Bluetooth/focus/media buttons | **Not measured** | Real device with locked screen and working foreground media playback, logs and audio dropout trace |
| Frame P50/P95/P99, dropped-vsync percentage, startup latency | **Not measured in this run** | Flutter profile build, opt-in frame JSON, DevTools and Perfetto/system tracing |
| End-to-end audio startup, seek/next latency, actual underruns/dropouts | **Not measured** | On-device route-specific timing and audio callback/underrun instrumentation |
| Background Telegram/cache network bytes, cache hit ratio and wakeups | **Not measured** | Per-app network trace/counters while idle, playing, paused, stopped, offline, metered and under battery saver |
| Long-session peak RSS, decoder/thread lifetime and FD leaks | **Not measured** | Duration-controlled sessions with per-thread, memory and FD snapshots |

## Repeatable Linux protocol

Prepare a *profile/release* build, a synthetic or disposable test profile and a stable audio route. Keep a control trace with no Kiyora process and match power, CPU governor, desktop refresh rate, screen and network state. Avoid profiling a debug build as a release performance baseline.

```bash
# If Flutter SDK is installed, run a profile build with opt-in frame timings.
cd flutter
flutter run -d linux --profile \
  --dart-define=KIYORA_PROFILE=true \
  --dart-define=KIYORA_FRAME_BUDGET_US=8333

# In another terminal, after identifying the actual app PID:
KIYORA_PID=$(pgrep -n -f 'kiyora' )
ps -T -p "$KIYORA_PID" -o pid,tid,stat,comm
grep -E '^(Threads|VmRSS|VmHWM):' "/proc/$KIYORA_PID/status"
pidstat -h -u -r -w -t -p "$KIYORA_PID" 1 60
perf stat -e task-clock,context-switches,cpu-migrations,page-faults -p "$KIYORA_PID" -- sleep 60
sudo perf sched record -p "$KIYORA_PID" -- sleep 60
sudo perf sched timehist -p "$KIYORA_PID"
```

The `pgrep` example is a starting point: verify the PID and package name, especially when multiple runs or helper processes exist. `pidstat` belongs to `sysstat`; kernel profiling may require permissions and separately installed tools. `perf sched` counts scheduling behavior but not energy. Capture identical 60–120-second windows for **idle authenticated**, paused, playing cached, playing remote, network-disconnected and stopped. For longer-running RSS/FD checks use `ls /proc/$KIYORA_PID/fd | wc -l` with the same interval. `powertop` may give system wakeup context, but whole-system watts cannot be attributed to Kiyora without controls. Frame budget must match refresh: ~16,667 µs at 60 Hz, ~8,333 µs at 120 Hz. Read JSON `kind=kiyora_frame_timing` (and `kind=kiyora_startup`) from the opt-in monitor; `FrameTiming.totalSpan` does **not** by itself measure display-vsync misses.

## Repeatable Android/ADB/Perfetto protocol

Use a **physical** device and a profile APK with the matching source revision, e.g. `KIYORA_ANDROID_ABIS=arm64-v8a bash flutter/tool/package_android.sh --profile` from repo root when dependencies are present. Connect USB debugging, confirm `adb devices -l`, select the device explicitly if multiple are attached, and install only with permission from the device owner. The package application ID in `flutter/android/app/build.gradle.kts` is `io.github.arkfarin.kiyora`.

```bash
# From repo root after profile APK build:
adb devices -l
adb install -r flutter/build/app/outputs/flutter-apk/app-profile.apk

# Identify app and record diagnostic state without resetting device-wide counters.
PKG=io.github.arkfarin.kiyora
adb shell pidof "$PKG"
adb shell dumpsys thermalservice
adb shell dumpsys deviceidle
adb shell dumpsys power
adb shell dumpsys batterystats --charged "$PKG"

# Device trace: check supported categories with `adb shell perfetto --query`
# or `adb shell perfetto --help` if this device rejects a category.
adb shell perfetto -o /data/misc/perfetto-traces/kiyora.perfetto-trace \
  -t 60s sched freq idle am wm gfx view binder_driver
adb pull /data/misc/perfetto-traces/kiyora.perfetto-trace ./kiyora.perfetto-trace
```

Open the trace in [Perfetto UI](https://ui.perfetto.dev/) or Android Studio System Trace. Correlate thread names, CPU residency, scheduling wakeups, binder, graphics and background-service behavior. Some Android builds restrict trace categories or path access; preserve the exact error and use Android Studio's CPU/System Trace instead of reporting a missing trace as a pass. `batterystats` is an **estimated historical accounting source**, not a direct current measurement; do not call `dumpsys batterystats --reset` on a personal device. A device can disconnect, throttle, or kill background processes while recording: mark those windows invalid for strict A/B comparison.

To collect Flutter frame timings on a connected target, install Flutter and run from `flutter/`:

```bash
flutter run -d <ADB_DEVICE_ID> --profile \
  --dart-define=KIYORA_PROFILE=true \
  --dart-define=KIYORA_FRAME_BUDGET_US=8333
```

For app-level energy/Doze comparison, perform at least three matched windows per state (foreground playing with screen on; foreground service with screen off; paused; stopped; remote stream; cached offline), recording battery saver, temperature, network type, brightness, audio route and volume. Interpret the difference from a same-device control idle window; battery percentage changes over a few minutes are too coarse for reliable attribution. Confirm MediaSession buttons, focus loss/return, headset unplug, Bluetooth reconnect, crossfade, sleep timer and process restart before changing wake-lock/service behavior. Consult `PlaybackService.kt`: there is a **conditional 10-second service watchdog** and a timed wake lock renewed on an active playing/buffering path; their presence alone is not proof of continuous CPU use.

## Power and lifecycle policy to evaluate (proposed, not yet verified)

Playing in a foreground media service should keep the minimal resources needed for uninterrupted audio. Pausing should stop PCM consumption and speculative network work when safe; stopping or switching profiles should cancel producers, pending fetches, native handles and timer tasks with generation/session fences. Background downloads/metadata enrichment should respect explicit user choices, connectivity and metered/roaming constraints, and battery saver; defer nonessential cache repair when playback is active or the device is power constrained. Do not hold a permanent wake lock for a paused or idle session, and never bypass Android foreground-service restrictions. Do not change these behaviors until profiling and explicit product requirements justify the policy.

Implement timers as deadlines or `watch`/`mpsc`/`Notify` and use backoff for failed I/O; preserve update coalescing without losing required state transitions. The real-time callback must remain **nonblocking, allocation free and free of file/network I/O, logging, locking or Condvar signaling**. Refilling a full PCM ring requires bounded recheck latency while the mixer itself cannot make OS wake calls. Sleep timer expiry, EOF, audio focus and media-session state remain correctness requirements even when the UI is hidden.

## Regression and acceptance checklist

1. **TDLib:** one receive owner; outgoing calls during idle blocking receive; request correlation; hundreds of update bursts; request deadline and cancellations; `close` and reopen; auth states and FloodWait; reconnect/update-lag recovery. Existing fixture entry: `cargo test --offline --locked -p vault-telegram --test lifecycle`.
2. **PCM/control:** paused/full ring wake budget, EOF/failure indefinite wait and wake on seek/stop, resume refill latency, 100 fast Play/Pause/Seek/Next transitions, sleep timer replacement/expiry, end-of-track gapless, decoder reaper bounds, actual device underruns. Existing test entry: `cargo test --offline --locked -p vault-media --lib`.
3. **Maintenance/network/cache:** no unexpected requests in idle/offline, preserved cache integrity, rate-limit backoff, remote read cancellation, priority of active playback, sync recovery on reconnect, pending-GC guard. Run focused `vault-core`, `vault-media` streaming, and `vault-sync` tests on fixture profiles.
4. **Android/Flutter:** media session and foreground service lifecycle, audio focus, screen-off/Doze, disconnect/reconnect, 60/120-Hz frame timings, OS process reclaim, 1k/10k/100k library scrolling. Unit tests alone cannot certify this behavior.
5. **CI:** `.github/workflows/build.yml` runs Rust fmt/Clippy/workspace tests, Flutter analyze/tests, Android Kotlin unit tests and Linux smoke. It currently has **no device energy, scheduler-wakeup or Perfetto acceptance gate**. Keep device profiling as separately collected artifacts; add CI gates only for repeatable assertions backed by reliable runners.

An optimization is accepted when functional regressions pass and repeated measured **after** traces improve the targeted metric without unacceptable latency, underruns, crashes, network work or UX regressions. If no matched baseline exists, report the new measurement as a first baseline only; do not claim a percentage improvement. Archive device metadata, raw logs/traces and exact commands with the result.
