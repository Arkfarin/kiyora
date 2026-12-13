# GitHub Actions builds

The Build workflow runs on pushes to main, pull requests targeting main,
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
libraries. Linux verifies the extracted AppImage payload with the existing
native auth lifecycle test and runs the AppImage itself in an X11 launch/close
smoke using Xvfb and Openbox, without requiring FUSE in the CI runner.
Linux also checks `cargo fmt`, `cargo clippy` and regenerates bridge bindings
with the pinned code generator. Generated Dart/Rust is formatted consistently
before comparison, and the build fails when the result differs from Git.
By default Android packages ARM64 only and checks native libraries, ELF/ZIP alignment
and the APK signature. The profile APK is for test use; it uses debug signing.
The Linux CI AppImage and profile APK contain deliberately synthetic Telegram
application credentials; they are not production distributions.

Download versioned platform artifacts and SHA256SUMS from the workflow run.
Artifact names include the full pubspec version (for example,
`kiyora-0.1.0+1-android-arm64`), and CI package filenames include that version,
platform and architecture. Artifacts
are retained for 14 days. Superseded branch/PR runs are cancelled; tagged runs
are not cancelled.

### Optional Android emulator APK

In Actions → Build → Run workflow, choose a branch and enable
`android_x86_64` (disabled by default). Alternatively:

```sh
gh workflow run build.yml --ref main -f android_x86_64=true
```

This adds a third matrix job, `android-x86_64`, with the Rust
`x86_64-linux-android` target. It builds and verifies a profile APK with the
same packaging script, SDK and native dependency checks as ARM64. Download
the `kiyora-0.1.0+1-android-x86_64` Actions artifact containing
`kiyora-0.1.0+1-android-x86_64-ci-profile.apk` and its own `SHA256SUMS`
(using the actual pubspec version).
It uses synthetic Telegram credentials and development signing; no emulator
runtime test is performed. The default branch/PR builds and tagged releases
retain their two-platform matrix. Even manual dispatch on a tag cannot add
the emulator APK to a release.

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

For this repository, prepare the three secrets in a **git-ignored local file**:

Recommended: launch the interactive setup; it asks only for Telegram API ID/hash,
the password and alias of your existing Android signing key (or helps generate a
new key), and whether to upload the secrets to GitHub. It verifies the keystore
with `keytool`, encodes both files, and writes `release-secrets.env` privately:

```sh
python3 scripts/setup_release_secrets.py
```

Do not replace an existing release signing key if users already have APKs signed
by it; update signatures must match. Alternatively, fill the file manually:

```sh
cp docs/release-secrets.env.example release-secrets.env
chmod 600 release-secrets.env
# Edit release-secrets.env with real values; never commit or upload this file.
base64 -w0 /path/to/existing/release.p12 # copy into KEYSTORE_BASE64 entry
base64 -w0 /path/to/existing/keystore.properties # copy into SIGNING_PROPERTIES_BASE64 entry
python3 scripts/configure_release_secrets.py --check-only
python3 scripts/configure_release_secrets.py
```

The script validates the JSON, Base64 data and required signing property names,
then installs the values as **GitHub Environment secrets** in `release` (not `ci`).
It never prints the values. The release environment must exist and allow the
`v*` tags used by the build workflow; CI on `master` uses the `ci` environment
with synthetic credentials and does not need these private values. A missing
key must be supplied by the maintainer: never generate a replacement key for
an existing Android application without planning signing-key migration.
Build jobs restore private files outside the checkout with mode 0600 and delete
them after completion. The Telegram API credentials are embedded in distributed
native binaries by design and can be recovered by recipients; never supply
personal Telegram session data as the build configuration.

Push an authorized version tag (e.g. `v0.1.0`) after updating pubspec.yaml
version/build number as appropriate. The workflow checks the tag version
against `pubspec.yaml`. Both platforms must pass before the separate release
job (the only job with contents:write) checks checksums and
creates a GitHub Release. Assets are:

- kiyora-v0.3.10-linux-x64.AppImage
- kiyora-v0.1.0-android-arm64.apk
- SHA256SUMS

A missing secret or invalid signature fails the tag build. The release job
does not overwrite an existing release; use a new version tag for new assets.
Manual dispatch on a regular branch produces CI artifacts; dispatch on a tag
uses the release path. Linux AppImage is built against Ubuntu 24.04 system libraries;
older distribution compatibility is not certified.

These automated checks do not replace real Android hardware, 16 KiB-page
runtime, Wayland, live Telegram account, or long-duration playback acceptance.
The X11 smoke verifies a mapped window and normal close, not frame rate.
