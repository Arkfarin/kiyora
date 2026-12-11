---
name: kiyora-performance
description: Profile and optimize KIYORA's Rust PCM pipeline, TDLib, Android native playback service and Flutter/Linux lifecycle without sacrificing gapless audio or local-first correctness.
---

# KIYORA performance and power engineering

Apply this skill to performance, battery, idle CPU, memory, UI rendering, streaming or background scheduling changes. Read `docs/performance/POWER_EFFICIENCY_2026-12-11.md`, the measurement ledger and device commands in `docs/performance-baseline.md`, and the actual code before editing. Use the repository's `rust-skills`, `rust-testing`, `tmv-tdlib` and Flutter test skills when appropriate.

## Invariants

1. Never allocate, lock a mutex, invoke a syscall, notify a condition variable, log, decode, or access the filesystem from the realtime `rodio::Source::next` audio callback. Producer PCM slots remain lock-free SPSC; ring generation, seek and transition fences must stay correct.
2. Do not exchange underruns or delayed seek/next for lower CPU usage. Keep all existing format decoding, gapless/crossfade, normalization, equalizer and cached/streaming behavior.
3. Activity that has no work must block on an event when there is an appropriate non-realtime event producer. Where the audio callback cannot signal safely, bound adaptive waits using actual buffer duration; distinguish current playback, idle, paused, prepared and EOF. Record the tradeoff.
4. A paused playback producer can park only after it has filled its bounded reserve; a non-realtime control path must signal resume, seek and teardown. Never assume a prepared candidate is already playing.
5. The Android playback partial WakeLock and media foreground service may be required for stable custom software PCM. Preserve audio focus and transport controls; release WakeLocks on pause/stop/error, and never replace a bounded lock with a process-wide lock.
6. Retain TDLib authorization/update semantics and `@extra` request correlation across cancellation and timeout. Only one thread may receive; send must be supported by the installed native API and synchronized with pending replies.
7. Flutter lifecycle gates apply to UI-only animations and rendering. Do not dispose the Rust backend, Telegram session, audio output or critical synchronization when an Activity is hidden. Restore the latest snapshot, not all missed intermediate UI updates.
8. Preserve local-first outbox durability, automatic audio caching, shared-range request deduplication, partial download recovery and cache quota guarantees. Do not alter user data or system-level power settings for a benchmark.

## Evidence and testing

- Record branch, commit, local changes, platform, available tools and whether a real Android device is attached before changing code. Never mix one app's streaming energy use with another's fully-local playback in comparisons.
- Measure or explicitly mark unavailable: thread CPU time, context switches, scheduler wakeups, CPU idle/frequency residency, WakeLock, RSS/PSS, network and disk bytes, underruns, audio transport latency, frame time p50/p95/p99 and battery energy. An isolated unit-test count is synthetic evidence, not a battery measurement.
- Write a behavior-sensitive regression for concurrency and lifecycle changes, including paused/seek/resume, EOF, rapid replacement, cancellation, native send/receive and repeated foreground/background transitions.
- Run `cargo fmt --all --check`, `cargo clippy --workspace --all-targets --locked -- -D warnings` and `cargo test --workspace --locked` in `rust/`, plus `flutter analyze`, `flutter test`, Android Kotlin tests and Linux/Android release checks when toolchains are available. Do not silently skip failures.
- Run on a physical Android device with screen off, cached MP3/FLAC and streaming, speaker and Bluetooth, Battery Saver/Doze, and at least three comparable repetitions before claiming a battery improvement. Compare against a reference player only using the same files and output conditions.
- Keep diagnostics opt-in and cheap. Write before/after tables with methodology, sample counts, tested builds, limitations and reproducible commands. Keep untouched user files and existing Git history intact.
