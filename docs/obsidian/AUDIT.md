# Project Obsidian — baseline and gates

Base revision: `24e0441` (master, before Obsidian); branch:
`feature/obsidian-ui`. Existing untracked build/QA artifacts are retained.
No Namida source, icons, fonts or artwork are used.

## Evidence and visual direction

Public reference: https://github.com/namidaco/namida#screenshots,
https://docs.namida.app/settings/3-playback-settings/,
https://docs.namida.app/settings/4-customization-settings/.
Reference screenshots show an icon-led settings directory, clear compact
collection/filter groups, grouped track actions, a prominent cover, layered
transport, and a floating mini player. The actual requested attached
screenshots were not present in the current workspace input. Public references
guide interaction and composition only.

Original KIYORA images already recorded in `docs/ui-parity/images` and
`qa-results/android-ui`, `qa-results/linux-ui`:
- `after-android-player-393x873.png`: enormous cover placeholder, large vertical
  gaps, flat transport and little hierarchy beyond the primary play button.
- `after-linux-1440x900.png`: monochrome, Spotify-oriented shell; large empty
  sections, toolbar chips and rows without a common visual grouping.
- `qa-results/settings-surfaces/settings-360-oled.png`: previous host fixture
  uses Ahem, not real Cyrillic; not acceptable as typography evidence.
  Other existing host screenshots with actual glyphs are better for comparison.

Source findings:
- P1: `SettingsView` is a single long ListView with consecutive dropdowns and
  unrelated categories. User must scroll to locate actions; no settings search.
- P1: `TrackDetails` groups seven actions via Wrap, causing variable widths and
  orphaned actions; metadata labels fixed at 136dp even in narrow panels.
- P1: `FullscreenPlayer` uses Wrap for action chips and separate ad-hoc
  geometry. Current progress bar does not represent a real waveform.
- P2: existing shared controls have hard-coded heights for text and a
  Spotify-oriented palette, plus many direct stock controls in features.
- P2: tests have a mixture of host fixtures and native captures; current host
  screenshots are not native acceptance evidence.

Obsidian direction: fixed neutral graphite surfaces, blue only for emphasis,
clear rounded surfaces, consistently grouped actions, expressive but legible
type, real album art untouched, no automatic artwork-derived palette. Native
input and accessibility behavior; reduce motion honored. Noto Sans is chosen
for Cyrillic and deterministic cross-platform font metrics; licensed SIL OFL.
Current SDK Flutter 3.50 explicitly deprecates `package:flutter/material.dart`
in favor of `package:material_ui/material_ui.dart`. Keep that package as
the framework's Material behavior and own appearance in kiyora_ui; mixing
their distinct ThemeData types would break theme inheritance.

## Checkpoint gates

1. Independent package and gallery compile; exercise real glyphs, compact
   320/393dp and wide 900/1440dp, light/dark, scale 1.0/1.5/2.0; keyboard,
   focus, disabled, loading and error. Golden fixture renders deterministic
   data. No auth, FRB, network, or library state inside package.
2. After core gallery review, migrate three reference screens (settings,
   full player, library/details). Record Android and Linux screenshots with
   viewport, DPR, theme and state. Host widget fixtures explicitly labeled.
3. Independent reviewer signs off before mass migration. Preserve every
   existing callback and native state. No generated waveform in production:
   only real supplied amplitudes, otherwise an ordinary seek bar.
4. Complete feature migration, verify layout and accessibility, actual local
   Linux build and Android APK, Rust and Flutter regression tests. Only then
   merge master. Existing tags are never rewritten.

## Categories and constraints

Map existing settings operations to account/profiles, appearance, playback,
equalizer/effects, library, storage/downloads, music data, sync, input/shortcuts,
backup, advanced/diagnostics and about. Do not create fake backup functions
or new music capabilities during redesign; explain unavailable actions.
The app owns cache/audio/preferences/session state; UI kit owns only widgets.
