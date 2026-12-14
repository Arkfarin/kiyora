# KIYORA — Obsidian Blue

Visual reference: Namida's public screenshots and interactions. KIYORA has
its own independent design. Never copy Namida code or proprietary resources.
Do not use Spotify as the design reference. See
[Obsidian audit and acceptance gates](docs/obsidian/AUDIT.md).

## Source of truth

`flutter/packages/kiyora_ui/lib/kiyora_ui.dart` is the public interface.
The package is presentation only. It must not import the host application,
backend, Rust bridge, Telegram, SQLite, network or global media controllers.
Data and callbacks enter via public properties. Existing app imports under
`core/theme` and `core/widgets/kiyora_controls.dart` re-export the same
implementations during migration; never fork them.

Use `KiyoraColors.of(context)`, `Theme.of(context).colorScheme`,
`Theme.of(context).textTheme`, `KiyoraMetrics`, `ObsidianDensity` and
`KiyoraMotion`. New feature code uses the public kit export.

| Role | Dark | Light |
|---|---|---|
| canvas | #000000 | #F5F5F7 |
| background | #0D0D10 | #F0F0F3 |
| surface / panel | #15151A | #FFFFFF |
| elevated / raised | #1B1C22 | #EBEBEF |
| card | #22232A | #E4E5EA |
| hover | #2B2D35 | #DADCE3 |
| pressed | #353741 | #D0D2DA |
| border | #30323B | #C4C6CF |
| primary | #3B82F6 | #1D4ED8 |
| primary soft | #82AFFF | use light primary |
| on surface | #F5F5F7 | #171820 |
| secondary | #B3B3BB | #535561 |
| muted | #93939E | #555763 |

Dark blue primary controls use dark foreground for contrast. Muted text
is deliberately brighter than the initial #80808A proposal. Never use
artwork or wallpaper-derived global colors. Artwork retains its real colors.
Status colors use theme roles, not arbitrary accent colors.

## Geometry and type

Spacing: 4/8/12/16/20/24/32/40/48dp. Small radii 8, controls 12,
cards 16, dialogs 24, sheets 28. Separate density tokens for Android/Linux.
Interactive touch targets 48dp, text may increase height. Use constraints
rather than fixed heights on text rows and controls. Grid and action layout
respond to allocated width and text scale, not operating system alone.

Noto Sans (regular, medium, bold) bundled under SIL OFL with its copyright and
license in the package. Consistent Cyrillic; do not disable text scaling.
Use rounded/outline Material icons consistently; selected states include a
visual shape or state marker as well as color. Icons must have accessible names.

## Components

- `ObsidianPressable`: shared hover, pressed, focus and selected feedback.
- `ObsidianButton`: primary, secondary, subtle, destructive, disabled/loading.
  Existing `KiyoraPrimaryButton` and `KiyoraSecondaryButton` adapt to it.
- `ObsidianField`, `ObsidianSelect`, `ObsidianSwitch`, `ObsidianSlider`:
  framework input semantics with kit styling.
- `ActionGroup`, `SegmentedActionGroup`, `AdaptiveActionBar`,
  `AdaptiveToolbar`: equal actions, predictable stacking, rare actions in
  overflow, no Wrap for critical actions.
- `SettingsGroup`, `SettingsTile`, `SettingsSelectTile`,
  `SettingsSwitchTile`: consistent icon, title, description and value.
- `MediaSection`, `ResponsiveGrid`, `KiyoraTrackRow`,
  `KiyoraPlaylistRow`, `KiyoraMediaCard`, `InfoGroup`, `InfoRow`.
- `ObsidianArtwork`, `ObsidianMiniPlayer`, `ObsidianSeekBar`,
  `ObsidianTransport`, `ObsidianPlayerSurface`, `ObsidianStat`.
  Actual playback remains in the host. Never invent a waveform.
- `KiyoraEmptyState`, `KiyoraSkeleton`, `KiyoraSidebar`,
  `KiyoraResizeHandle`. Keep existing revision-aware `MusicArtwork` in host.

## Motion and platform behavior

Use `KiyoraMotion` for role durations and curves. Reduced motion takes precedence.
The `kiyora_ui` package delegates section and detail transitions to Flutter's
`animations` package (`FadeThroughTransition` and `SharedAxisTransition`).
The compact fullscreen player keeps its Navigator route and artwork Hero; its
route uses a vertical shared-axis transition. Desktop keeps its existing panel.
Do not reimplement the package's transitions with custom opacity/offset tweens.
No continuous hidden animations; no heavy I/O or work in paint/build.
Android uses compact navigation and a floating mini player. Linux uses
independent panels, context tabs and keyboard/focus support. Panel preferences
and window geometry remain owned by the existing preference store.

## Agent workflow

Read project skills in `.agents/skills/` and inspect current components.
If a primitive is missing, extend the kit and demonstrate it in the gallery
before using it in a feature. New feature code must not introduce raw colors,
arbitrary geometry or duplicate stock button implementations. Existing debt
is recorded by the architecture gate, not a license to add more.
Use tests for behavior, deterministic goldens and real screenshots for UI.
Do not call a host-rendered widget fixture a native device capture. Inspect
before/after and fix visible defects before approval. A separate reviewer
must assess the reference screens before mass migration. See audit gates.
