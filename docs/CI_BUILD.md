# GitHub Actions builds

The Build workflow runs on pushes to master, pull requests targeting master,
manual dispatch and v* tags. Both jobs use Ubuntu 24.04 x86_64, Flutter 3.50.0
at the reviewed SDK revision, Rust 1.99.1 and locked application dependencies.
Android uses JDK 21, SDK 36, NDK 28.2.13676358 and Gradle 9.5.0.
The pinned setup-android action installs command-line tools build 15859902,
accepts SDK licenses and sets the SDK environment and PATH explicitly, so the
build does not depend on Android tools preinstalled on the runner.
Native source archives are cached by their pinned manifest and rehashed by the
existing preparation scripts. Package download caches are keyed by toolchains
and lockfiles; no compiled Rust artifacts, signing files, private JSON, or
Gradle build output are cached.

## Regular CI

The Linux job runs Flutter analysis/tests, Rust workspace tests, packaging and
build-configuration checks. Both platforms build real native TDLib and bridge
libraries. Linux verifies the extracted tar with the existing native auth
lifecycle test and runs an X11 launch/close smoke using Xvfb and Openbox.
Linux also checks `cargo fmt`, `cargo clippy` and regenerates bridge bindings
with the pinned code generator. Generated Dart/Rust is formatted consistently
before comparison, and the build fails when the result differs from Git.
Android packages ARM64 only and checks native libraries, ELF/ZIP alignment
and the APK signature. The profile APK is for test use; it uses debug signing.
The Linux CI tar and profile APK contain deliberately synthetic Telegram
application credentials; they are not production distributions.

Download platform artifacts and SHA256SUMS from the workflow run. Artifacts
are retained for 14 days. Superseded branch/PR runs are cancelled; tagged runs
are not cancelled.

## Release configuration (repository administrators)

Create GitHub environment `release` and restrict deployment tags to `v*`.
Configure required reviewers and tag protection/rulesets so only authorized
maintainers can create release tags. Keep the separate `ci` environment free
of secrets. Add these environment secrets to `release`:

| Secret | Contents |
| --- | --- |
| KIYORA_TELEGRAM_CONFIG_JSON | Private JSON with api_id (positive integer) and api_hash (32 hexadecimal digits). |
| KIYORA_ANDROID_KEYSTORE_BASE64 | Base64 encoding of existing Android release keystore. |
| KIYORA_ANDROID_SIGNING_PROPERTIES_BASE64 | Base64 encoding of existing Java properties file, with storeFile=release.p12, storePassword, keyAlias, keyPassword and optional storeType (default PKCS12). |

Use the existing release signing key for update compatibility. Encode files
locally with `base64 -w0 FILE` and paste directly into GitHub environment secrets.
Do not put credential values in Git, shell history, or workflow arguments.
Build jobs restore private files outside the checkout with mode 0600 and delete
them after completion. The Telegram API credentials are embedded in distributed
native binaries by design and can be recovered by recipients; never supply
personal Telegram session data as the build configuration.

Push an authorized version tag (e.g. `v0.1.0`) after updating pubspec.yaml
version/build number as appropriate. The workflow checks the tag version
against `pubspec.yaml`. Both platforms must pass before the separate release
job (the only job with contents:write) checks checksums and
creates a GitHub Release. Assets are:

- kiyora-linux-x64.tar.gz
- kiyora-android-arm64.apk
- kiyora-android-arm64.aab
- SHA256SUMS

A missing secret or invalid signature fails the tag build. The release job
does not overwrite an existing release; use a new version tag for new assets.
Manual dispatch on a regular branch produces CI artifacts; dispatch on a tag
uses the release path. Linux tar is built against Ubuntu 24.04 system libraries;
older distribution compatibility is not certified.

These automated checks do not replace real Android hardware, 16 KiB-page
runtime, Wayland, live Telegram account, or long-duration playback acceptance.
The X11 smoke verifies a mapped window and normal close, not frame rate.
