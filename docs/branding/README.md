# Kiyora Midnight Blue — visual QA

The images in `screenshots/` are **Flutter host-rendered widget fixtures**, not emulator or hardware captures. The test simulates a 390 × 844 Android viewport, a fake signed-in profile, media and playback state with synthetic album artwork; it does not contact Telegram or play audio. It exercises the actual `MusicShell` and theme with an Android target override.

| Screen | Fixture capture |
| --- | --- |
| Home | [01-home.png](screenshots/01-home.png) |
| Search | [02-search.png](screenshots/02-search.png) |
| Settings | [04-settings.png](screenshots/04-settings.png) |
| Player | [06-player.png](screenshots/06-player.png) |

Reproduce on Linux with the repository's pinned Flutter SDK:

```bash
cd flutter
KIYORA_VISUAL_QA=1 flutter test --no-pub test/android_visual_qa_test.dart
```

Generated captures land in `qa-results/android-ui/`; see `render-info.txt` for the exact scope. Device tests, frame pacing and native window captures remain separate acceptance steps.
