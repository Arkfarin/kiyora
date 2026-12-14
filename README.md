<div align="center">

<img src="flutter/assets/branding/kiyora-mark.svg" width="104" height="104" alt="Kiyora Midnight Blue icon" />

# KIYORA

**Your music. Your library. Your control.**

A personal music player and library built around Telegram-backed storage.

![Status](https://img.shields.io/badge/STATUS-UNDER_ACTIVE_DEVELOPMENT-3B82F6?style=for-the-badge)
![Flutter](https://img.shields.io/badge/Flutter-02569B?style=for-the-badge&logo=flutter&logoColor=white)
![Rust](https://img.shields.io/badge/Rust-000000?style=for-the-badge&logo=rust&logoColor=white)

</div>

---

## 🚧 UNDER ACTIVE DEVELOPMENT

> [!WARNING]
> **KIYORA IS NOT READY FOR GENERAL USE.**
>
> Kiyora is an unfinished project undergoing active development. Features, interfaces, and internal APIs are subject to change. Some functionality may be incomplete, unstable, or unavailable.
>
> **Version 0.2.2 is an early-development release.** Installable builds are available on [GitHub Releases](https://github.com/Arkfarin/kiyora/releases), but compatibility and data integrity are still under active testing. Keep independent backups of important music and data.

## About Kiyora

**Kiyora** is a personal music library and player designed to bring your music collection, playback, and organization into one application, using Telegram as the storage foundation.

The goal is a clean, responsive listening experience backed by a native Rust engine — with control over your library, playlists, metadata, and locally cached music.

Kiyora is being built with **Flutter** for the interface and **Rust** for core functionality.

### Midnight Blue design

The interface uses a unified dark navy palette (`#080D18`, `#101827`, `#19263B`) with focused blue accents (`#3B82F6`). Its light appearance uses the same identity. Shared theme, shape and interaction tokens live in [`kiyora_theme.dart`](flutter/lib/core/theme/kiyora_theme.dart). Album art is displayed in its original colours. The same Kiyora sound-mark is used by the application, Android adaptive icon and desktop branding.

[View the Android-sized Midnight Blue interface screenshots](docs/branding/README.md) (Flutter widget fixtures, not device captures).

## Who Builds It and Why

Kiyora is developed entirely by **Codex (ChatGPT)** for **Arkfarin**. It is a personal project built around Arkfarin's needs, rather than a product intended for mass adoption, but anyone interested is welcome to use it.

The motivation is simple: **“scratch your own itch.”** Arkfarin wants this application but does not know how to develop with Flutter, Dart, or Rust, so Codex handles the development.

## What Kiyora Is Working Toward

- **Telegram-backed music vault** — manage a personal music collection through Telegram-based storage.
- **Built-in music player** — play, pause, seek, shuffle, repeat, and manage the playback queue.
- **Organized library** — browse and search tracks, albums, artists, and playlists.
- **Music management** — import audio, edit metadata and artwork, and manage playlists.
- **Lyrics** — view track lyrics, including timed lyrics where available.
- **Offline listening** — use locally cached audio when it is available.
- **Library recovery and sync** — reconnect to an existing vault and keep the local library in sync.

> These are project goals and development areas, **not a checklist of finished or verified features**.

## Technology

| Layer | Technology |
| --- | --- |
| User interface | [Flutter](https://flutter.dev/) / Dart |
| Core engine | [Rust](https://www.rust-lang.org/) |
| Flutter ↔ Rust communication | [flutter_rust_bridge](https://cjycode.com/flutter_rust_bridge/) |
| Telegram integration | [TDLib](https://core.telegram.org/tdlib) |
| Local library data | SQLite |

The design keeps the user interface separate from the Rust engine responsible for library operations, synchronization, and playback.

## Platform Roadmap

| Platform | Current priority |
| --- | --- |
| 🐧 Linux | **Primary development focus** |
| 🤖 Android | Active development; device acceptance pending |
| 🪟 Windows | Planned after the Linux experience is stabilized |

Platform support and release timing are not guaranteed. A working source tree does not necessarily mean that an installable, tested build is available.

## Building from Source

Kiyora is currently an early-development project. [GitHub Releases](https://github.com/Arkfarin/kiyora/releases) offer a signed Android ARM64 APK and, starting with v0.3.10, a Linux x86_64 **AppImage**. Download the AppImage, run `chmod +x kiyora-*.AppImage`, then launch it directly. Linux compatibility and real-device testing remain limited.

The Flutter application is located in [`flutter/`](flutter/). The native Cargo workspace is in [`rust/`](rust/); build and test scripts use that directory. Native integration, generated bindings, and platform-specific dependencies may be required to build and run it.

For technical context, see the [Flutter migration notes](docs/FLUTTER_LINUX_MIGRATION.md) and the [Flutter release-readiness notes](docs/FLUTTER_LINUX_RELEASE.md). Verification scope and remaining checks are recorded in the [Linux testing notes](docs/FLUTTER_LINUX_TESTING.md).
The [dependency migration audit (2026-12-14)](docs/LIBRARY_MIGRATION_2026-12-14.md) records the assessed third-party libraries, actual replacement sites, compatibility constraints and test protocol.
The [consolidated library integration ledger](docs/LIBRARY_INTEGRATION.md) records additional production integrations merged into `main`.

The [performance architecture and verification report (2026-12-05)](docs/PERFORMANCE_ARCHITECTURE_2026-12-05.md) documents benchmark methodology, database/audio/UI changes, unverified performance budgets, and reproducible Linux/Android acceptance steps.

For Android prerequisites, APK-only packaging and the device verification checklist, see [Android build and testing](docs/ANDROID_BUILD_AND_TESTING.md).
For automatically tested Android/Linux packages, artifact downloads and the required release signing secrets, see [GitHub Actions build guide](docs/CI_BUILD.md).
For actual Android 15 emulator installation results, screenshots, and remaining acceptance items, see [Android emulator QA (2026-11-29)](docs/ANDROID_EMULATOR_QA_2026-11-29.md).

**These packages are experimental. No one-command setup or stable platform compatibility is promised at this stage.**

## Project Status

Linux remains an active regression target, and Android is now an active implementation target. The interface, native integration, reliability, and packaging are all subject to continued development. Windows remains deferred.

If you are following the project, expect frequent changes and occasional breakage while the architecture and user experience are refined.

---

<div align="center">

**KIYORA — Made for your music. Still in the making.**

[Source Code](https://github.com/Arkfarin/kiyora) · [Issues](https://github.com/Arkfarin/kiyora/issues)

</div>
