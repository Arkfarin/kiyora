# Linux build and release status

This document also preserves a historical tar packaging checkpoint from
2026-11-24. Starting with **v0.3.10**, the release pipeline builds and verifies
an executable Linux x86_64 AppImage instead of publishing that tar archive.
The AppImage is a portable application bundle, not a fully validated system installer.

## AppImage distribution (v0.3.10 onward)

Release assets are named `kiyora-vX.Y.Z-linux-x64.AppImage`. Download one from
[GitHub Releases](https://github.com/Arkfarin/kiyora/releases) and launch it:

```sh
chmod +x kiyora-vX.Y.Z-linux-x64.AppImage
./kiyora-vX.Y.Z-linux-x64.AppImage
```

On systems without FUSE, use
`APPIMAGE_EXTRACT_AND_RUN=1 ./kiyora-vX.Y.Z-linux-x64.AppImage`.
The user profile and Vault state stay in private application storage, not in the
AppImage. As before, an unlocked Secret Service provider is required for account
credentials, and older distribution compatibility is not guaranteed.

`python3 flutter/tool/package_desktop.py` now creates a Linux AppImage. The
tag-triggered CI verifies the AppImage checksum, packaged Flutter/Rust/TDLib
files, third-party licenses, native dependency resolution, and an X11 window
smoke test before publication. Use the matching `SHA256SUMS` to verify the
downloaded asset. The historical tar checks below are retained for reference.

## Reproduced build

### Private Telegram application configuration

Flutter onboarding uses the application's bundled Telegram configuration. Users
enter only their account authentication details (phone/QR, code, optional 2FA).
The Flutter bridge accepts no application ID/hash and exposes no getter for them.
Existing profiles reconnect using their original OS-protected configuration.

Before building, provision a private JSON file outside the checkout, containing
`api_id` (positive integer) and `api_hash` (32 hexadecimal characters). Set
`KIYORA_TELEGRAM_CONFIG` to its absolute path, or use
`$XDG_CONFIG_HOME/kiyora-build/telegram.json` (default
`$HOME/.config/kiyora-build/telegram.json`). On Unix the file must have mode `0600`.
Supply CI configuration through a secret file, never command-line credential
values, Dart defines, source files, or Flutter assets.

Cargo embeds validated bytes in the native library. Changes to the file trigger
recompilation. An invalid, insecure or explicitly missing file fails the build
without printing its contents. Release builds require configuration; debug builds
without a file support offline development and show a configuration error when
login is requested. The private file is not required on end-user devices.

The binary necessarily contains recoverable application credentials. Keeping
them out of Git, Dart and logs prevents accidental disclosure, but does not make
a distributed desktop application's credentials secret from its recipient.
Treat the native binaries and build caches accordingly. Session/database keys
continue to use the existing OS-backed secret storage.

Linux needs an available, unlocked Secret Service provider, such as KDE's
KWallet/KSecretD or GNOME Keyring. KIYORA does not select or replace the user's
provider. KDE documents its Secret Service backend in the
[KWallet README](https://github.com/KDE/kwallet/blob/master/README.md).

### Development bundle

Host: CachyOS x86_64; Flutter 3.50.0; FRB 2.13.0; repository Cargo.lock and
Flutter pubspec.lock. Flutter, Rust/Cargo, CMake, Ninja, a C++ toolchain, pkg-config,
GTK3, ALSA and D-Bus development libraries are required.

```sh
cd flutter
flutter pub get --enforce-lockfile
flutter build linux --debug --no-pub
```

Result: `flutter/build/linux/x64/debug/bundle/kiyora`. Keep its `lib/` and `data/`
directories together. CMake builds `kiyora-flutter-bridge` from the Rust workspace
and installs it into `bundle/lib/`; the executable has `$ORIGIN/lib` RPATH.
`ldd` resolved all executable and Rust bridge dependencies on this host.

The debug bundle was launched with working directory `/tmp`, using temporary
`KIYORA_DATA_DIR`, through native Wayland and X11 via XWayland on the Umbriel
compositor. Both produced a 1280×720 first-frame window and exited with code 0
on an ordinary compositor close request. No pre-close runtime errors were logged.
Private D-Bus helper processes logged disconnection messages when their test bus
was torn down after application exit. This was not a clean installation test,
visual acceptance, or a test of native Xorg/KDE/GNOME.

## Historical TDLib and tar packaging (2026-11-24)

Plain `flutter build linux` does not bundle TDLib. Onboarding/profile-only tests
do not need it and do not prove Telegram connectivity. The native resolver accepts
an explicit `KIYORA_TDJSON` path, then searches bundle resources and paths relative
to the executable. It does not search the working directory.

The Linux packaging entry point at this checkpoint was:

```sh
python3 flutter/tool/package_desktop.py
```

At that checkpoint, it prepared pinned native sources, built a release bundle, added TDLib
and license files, and creates a tar archive with SHA256SUMS under
`flutter/build/packages/`. The Linux payload now includes the existing decoder
licenses and the license/patch notice for the modified MPRIS dependency.

Verified artifact: `flutter/build/packages/kiyora-flutter-linux-x64-release.tar.gz`
(33,019,310 bytes in this run). SHA-256:
`582a8f1e4c5339ef41034862eac0e9be0208861093db9906e78d20dc5cd4d5cd`.

```sh
python3 flutter/tool/verify_linux_package.py \
  flutter/build/packages/kiyora-flutter-linux-x64-release.tar.gz --window-smoke
```

The verifier checks the archive digest, required payload and license files,
executable permissions, pinned TDLib identity/digest and host dynamic dependency
resolution. It extracts into a temporary path containing spaces and runs the
actual packaged Rust bridge/TDLib through first connection, unavailable keyring
and process-restart recovery. It uses the bundle resource resolver, without a
developer TDLib override or a native rebuild. The optional `--window-smoke` uses
the Umbriel compositor to check real Wayland and XWayland first-frame windows
(1280×720) and ordinary close (exit 0), with disposable data and an unrelated
working directory. It removes only the temporary extraction and test data.

To run the tar distribution, extract it into a user-owned directory, keep its
`lib/`, `native/`, `data/` and `licenses/` together, then launch `./kiyora`. The
extracted directory can be removed without deleting the separately stored
profiles. An unlocked Secret Service provider is needed for account connection.

The host uses glibc 2.44. Directly bundled ELF files require symbols up to
GLIBC_2.38; this is a lower-bound observation, not compatibility certification
for every system with glibc 2.38. System GTK/ALSA/D-Bus and other dependencies
must also be available. No older-distribution baseline has been tested.

An optional `--deb` path exists but remains unvalidated. Do not infer Debian
support from its hard-coded dependency list. No release has been published.

Before distribution: complete real account/Vault/playback acceptance, a clean
machine installation, launcher/icon integration, the full third-party notice
audit and supported-distribution dependency baselines. The current tar checks
do not constitute stable release acceptance. No automatic release publication.

## Diagnostics and uninstall

Record the actual binary path, OS/compositor, build mode, `ldd` failures, error
message and whether a separate temporary profile reproduces the failure. Keep
Telegram API secrets and session files out of diagnostic reports.

Removing a development bundle must only remove that bundle. Do not remove the
existing application data root or keyring entries to reinstall or troubleshoot.
No uninstaller or migration script has been verified here.

## Import editor development checkpoint (2026-11-26)

The prepared-import editor and artwork preflight API were built successfully with
`CI=true flutter build linux --debug --no-pub` in the isolated
`kiyora-import-stability` checkout. The development artifact is
`flutter/build/linux/x64/debug/bundle/kiyora` in that checkout. This rebuild is
not the historical release tar described above; no replacement release package
was created or published. Runtime account/Vault and release acceptance remain open.

## Usability and Linux smoke checkpoint (2026-11-28)

The working tree was audited for usability, first-run authentication, bulk and
prepared imports, metadata conflicts, lyrics, desktop navigation and playback
controls. Fixes include avoiding duplicate navigation history, readable track
menus on narrow screens, safe recovery from rejected metadata edits, clearer
bulk-import duplicate review, consistent cancellation and transport controls,
and bounded settings layout. Duplicate reviews from a raw batch are handled by
reselecting the file and using the prepared-import editor.

Validation on the current development host:

- `flutter analyze --no-pub` reported no issues.
- `flutter test --no-pub` passed, including UI navigation, authentication,
  imports and player regression tests.
- `cargo test --locked --workspace` passed. Tests requiring a configured audio
  device remain explicitly ignored where applicable.
- `python3 flutter/tool/test_native.py` passed both native bridge lifecycle
  phases (seed and restore).
- `flutter build linux --debug --no-pub` produced the Linux debug bundle.
- `python3 flutter/tool/smoke_linux_window.py
  flutter/build/linux/x64/debug/bundle --preferences` passed eight first-frame,
  normal-close and window-preference cases: Wayland/X11, normal/reopened and
  maximized/reopened.

These checks cover an isolated development runtime. Real Telegram account,
Vault synchronization and audio-device acceptance, an installable release and
clean-machine compatibility certification remain separate release gates.
