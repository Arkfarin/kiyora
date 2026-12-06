# KIYORA — OLED Blue design system

The reference is Spotify's information architecture and density on each
platform, with KIYORA branding and an independent Telegram media backend.
The mood is **compact, neutral, legible and focused on artwork**. Blue
communicates a selected state or a primary music action. It is not used as a
general background tint. UI surfaces must not tint original album artwork.

## Token source

`flutter/lib/core/theme/kiyora_theme.dart` is the source of truth.
Read `Theme.of(context).extension<KiyoraColors>()!` for semantic colours and
`KiyoraMetrics` for geometry, spacing and motion. Do not add literal colours,
ad-hoc delays or arbitrary padding in screen widgets if a token already exists.

Typography is `KiyoraTypography`: 32/28/24 dp for three headline levels,
22 dp title large, 16 dp title medium/body large, 14 dp body medium, 12 dp
body small/label medium. Heading line height is 1.2; body line height is 1.4.
Read these through `Theme.of(context).textTheme` so accessibility text
scaling continues to work, rather than freezing font sizes inside layout code.

| Role | Dark value | Use |
| --- | --- | --- |
| canvas | `#000000` | Window, Android system bars, background |
| panel | `#121212` | Left/right navigation panels, dialogs, bottom sheets |
| raised | `#181818` | Raised input and group surfaces |
| card | `#242424` | Home tiles and media groups |
| hover | `#2A2A2A` | Hovered rows and card interactions |
| pressed | `#333333` | Press/selected neutral states |
| border | `#292929` | Hairlines, focus-neutral dividers |
| accent | `#3B82F6` | Play, liked, active toggles and progress |
| accentHover | `#60A5FA` | Accent hover |
| accentPressed | `#2563EB` | Accent press |
| onSurface | `#F5F5F5` | Primary text |
| secondary | `#B3B3B3` | Secondary text, icons |
| muted | `#808080` | Supplemental information |
| danger | `#F87171` | Failure and destructive warnings |
| success | `#34D399` | Genuine success status only, never as brand colour |
| warning | `#FBBF24` | Actionable warnings |

Light mode is supported by the existing paired `KiyoraColors.light` mapping;
system theme follows the OS selection. Preserve contrast and natural album
artwork in both modes. Dynamic palettes from artwork belong only to the
full-screen player content; they must never alter global accent actions.

## Geometry, size and interaction

Spacing steps: **4, 8, 12, 16, 20, 24, 32, 40, 48 dp**. A row usually
contains 12 dp between 48 dp artwork and the text block. Scroll sections use
16 dp page edges on Android and 24 dp for Linux content; related items use
8–12 dp. Control corner radius is 8 dp, panels 8 dp, overlays 12 dp.

| Token | dp | Behavior |
| --- | ---: | --- |
| trackRowHeight | 56 | Single compact track row |
| playlistRowHeight | 64 | Playlist and library row |
| artworkRow | 48 | Track and media list cover |
| artworkGridMobile | 128 | Compact card grid |
| artworkGridDesktop | 160 | Desktop card grid |
| iconSmall / iconNormal / iconLarge | 16 / 20 / 24 | Semantic icon scale |
| interactiveTarget | 48 | Preferred minimum tap target |
| compactControlHeight | 36 | Visual chip height, with padding around it |
| inputHeight | 48 | Search field |
| desktopTopBarHeight | 64 | Navigation and global search |
| desktopPlayerHeight | 80 | Persistent transport |
| mobileMiniPlayerHeight | 64 | Mobile miniplayer |
| sidebarCompactWidth | 72 | Collapsed library |
| sidebarDefaultWidth | 280 | Initial library width |
| contextDefaultWidth | 320 | Initial right context |
| compactDesktopBreakpoint | 1040 | Force compact left navigation temporarily |
| contextPanelBreakpoint | 1184 | Allow docked right context |

`press` is 90 ms; `fast` is 120 ms; normal transitions are 200 ms and use
`Curves.easeOutCubic`. Rapid repeated input must not queue animations or
rebuild the whole page. Respect reduced motion where animations are added.

## Component contracts

The `core/widgets/kiyora_controls.dart` module provides reusable
`KiyoraIconButton`, `KiyoraPrimaryButton`, `KiyoraSecondaryButton`,
`KiyoraFilterChip`, `KiyoraSearchField`, `KiyoraSectionHeader`,
`KiyoraTrackRow`, `KiyoraPlaylistRow`, `KiyoraMediaCard`,
`KiyoraEmptyState`, `KiyoraSkeleton`, `KiyoraSidebar` and
`KiyoraResizeHandle`. Existing `MusicArtwork` is the established reusable
artwork component: it has revision-aware requests and decoded-image caching;
do not clone it under a new name. Similarly, reuse `PlayerBar`,
`FullscreenPlayer`, existing track action menus, dialog flows and sheets
until a meaningful reusable behavior justifies an adapter.

Maintain actions, enabled/disabled states, keyboard focus, accessible names,
target sizes and profile-epoch guards. A skeleton represents an actual
in-flight load. Avoid generic toast feedback when an action is immediately
visible in the control. Neutral controls use neutral foregrounds; interactive
blue is reserved for selected and primary actions.

## Cross-platform review

Android has three core tabs, a mini-player, one-row scrollable filters and
context sheets. Linux has a global navigation/search bar, independent library
and context panels, and a full-width player. A temporary width constraint
must never overwrite the user's preferred panel width or openness.

Inspect the real screenshot and compare it with the recorded reference before
calling any screen finished. Required matrix, known gaps, reference sources,
and evidence are tracked in `docs/ui-parity/REFERENCE_MATRIX.md`. Run
`flutter analyze`, `flutter test`, the opt-in visual fixture, and native builds.
Golden baseline changes require an inspected before/after diff.

## Skills and process

See `.agents/README.md`. The project copies of Flutter agent skills and
`skills-lock.json` pin provenance and guidelines for future changes. They
are guidance; the Spotify reference and this design system own UI decisions.
