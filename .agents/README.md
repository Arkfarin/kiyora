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

For this project, **Spotify's current platform-specific layout has priority**
over any skill's suggested aesthetics. Keep black/neutral OLED surfaces and
blue KIYORA accents from `DESIGN_SYSTEM.md`. Record source version and
viewport before each parity comparison. Do not copy Spotify's logo, source,
licensed fonts or artwork. Verify real screen captures and deterministic
widget fixtures; static analysis alone is insufficient.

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
