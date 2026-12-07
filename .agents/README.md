# UI agent workflows for KIYORA

The project skills in `.agents/skills/` are version-pinned by
`skills-lock.json`. Keep the local `SKILL.md` and its referenced files intact.

- `flutter-design` coordinates the migration by screen and platform.
- `flutter-audit` diagnoses actual source and screenshot defects.
- `flutter-design-system` controls semantic color, typography, spacing,
  interaction and component contracts.
- `flutter-implementation` applies changes without modifying business state.
- `flutter-visual-qa` requires actual rendering, viewport matrix and refit.
- `flutter-accessibility` checks text scale, screen readers, focus and back.
- `flutter-motion` regulates restrained animations and reduced motion.
- `flutter-custom-design-system` prevents stock Material styling drift.
- `design-polish` refines local alignment and density from visible defects.
- `flutter-build-responsive-layout` uses constraints and width, not OS names.
- `flutter-add-widget-test` exercises accessibility and tap/keyboard contracts.

For this project, **KIYORA Obsidian** is the visual system, inspired by
Namida's public screenshots and interaction principles. Do not copy Namida
source, icons, fonts or artwork; do not use Spotify as a reference.
Read `DESIGN_SYSTEM.md` and `docs/obsidian/AUDIT.md`. Import the shared
package `package:kiyora_ui/kiyora_ui.dart` for new UI. Add missing primitives
to the kit and gallery before using them in a feature; no new local button,
color, geometry or style variants. Legacy UI remains a migration backlog.

Before editing: read the appropriate skill and references, inspect the
existing widget, its state and callers, then identify which token/component
already addresses it. After editing: validate behavior, capture screen,
compare geometry, and correct at least one observed mismatch.

The imported skills have `SKILL.md` and reference materials; most are
textual checklists, not executable scripts. `design-polish` refers to an
`android-emulator` helper that is not part of this required skill set;
the project uses the Flutter widget fixture and the connected Android SDK
when that helper is not installed. Never claim a device render based only
on a host widget fixture.
