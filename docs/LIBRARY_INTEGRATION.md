# KIYORA library migration

This ledger records integrations originating in `feature/library-integration`,
now consolidated into `main`. It distinguishes production entry points from
candidate libraries. This merge does not create a tag or release.

| Package | Production use | Boundary |
| --- | --- | --- |
| animations 3.0.0 | Section fade-through, shared-axis transitions and the fullscreen player route | Existing motion settings and artwork Hero remain intact. |
| pinput 7.0.0 | Fixed-length numeric Telegram and email codes | Unknown lengths, words, phrases and call-number challenges remain ordinary fields. Paste does not submit automatically. |
| desktop_drop 0.8.4 | Linux import drop target for audio files and folders | Pinned to the compatible cross_file series; all items go through the existing draft/import review. Android file picking is unchanged. |
| fl_chart 1.3.2 | Wrapped daily listening activity | Same color tokens, UTC coverage, per-day accessible labels and 366-day cap. |
| reactive_forms 18.2.2 | Bulk metadata field activation and validation | Keeps Obsidian controls and existing draft persistence. The single-track editor keeps its specialized controller and draft synchronization. |
| flutter_slidable 5.2.0 | Touch actions for track rows | Swiping reveals actions without committing them. Desktop, selection and reduced-motion modes keep existing controls. |
| ebur128 0.1.11 | Gated LUFS estimation and sample-peak measurement on already-decoded PCM | Uses the bounded three-second analyzer from `main`, not the feature branch's continuous true-peak meter. See [audio normalization](AUDIO_NORMALIZATION.md). |
| nucleo-matcher 0.3.1 | Bounded fuzzy fallback for the default library search and playback queue | Exact search is unchanged. See [search details](FUZZY_SEARCH.md). |
| smooth_sheets 1.4.0 | Compact player's queue and lyrics modal panels | The fullscreen player remains a Hero-enabled route; Linux context panels and keyboard actions are unchanged. |
| flutter_lyric 4.1.0 | Selects the active synchronized lyric in the inline player and lyrics panel | Replaces the local timing index and binary search. The Rust parser, user offset, end-time gaps and seek mapping remain unchanged. |

The existing lyric list remains the renderer. The
[upstream canvas viewport](https://github.com/ozyl/flutter_lyric)
exposes the active line as a single accessibility label, not focusable
per-line seek actions. Keeping Flutter rows preserves keyboard activation,
screen reader actions, plain rows in mixed documents, and Obsidian motion.
The package controller uses the existing Rust playback updates; it does not
sample its own clock or subscribe separately to playback.

## Still open

- **rusty-chromaprint**: add acoustic matching without confusing an approximate
  match with an exact file hash or silently replacing media. Validate existing
  catalogues, and bound fingerprint work and storage.
- **super_context_menu**: verify native Android/Linux routing and menu behavior
  before replacing current cross-platform menus.
- **realfft**: current waveform is a time-domain amplitude profile. FFT may be
  appropriate for a separate spectrum, not a one-for-one waveform replacement.
- **material_color_utilities**: already resolved indirectly. A dynamic
  cover-derived app palette is contrary to the fixed Obsidian palette.
- **bliss-audio**: upstream is GPL-3.0 and the proposed radio/recommendation use
  is outside the current player scope. It is not a production dependency.

The default branch, session storage, SQLite schema, and Rust–Flutter API contracts
did not change. Native Android APK and Linux AppImage packaging still needs
an environment with the Android SDK/NDK and Linux GTK build dependencies.
The test suite is not a substitute for device performance or audio QA.
