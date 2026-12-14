# Playback loudness

Kiyora estimates gated integrated loudness and sample peak from PCM already
decoded for playback using ebur128 0.1.11. It targets −18 LUFS and constrains
gain using the measured sample peak (0.98 maximum where feasible). This is a
sample-peak guard, **not** an oversampled true-peak guarantee. Until enough
samples have been analyzed, the player keeps unity gain or the most recent
estimate. The mixer slews gain gradually; clipping protection remains in place.

The analyzer runs on the decoder worker, outside the PCM queue mutex. It
only runs while normalization is enabled, allocates no work on the audio
callback. Analysis is capped at the first three seconds of decoded stereo PCM
and checked in half-second increments. Seeking starts a fresh analysis
window; stale decoder generations cannot replace the published gain. A
bad measurement never interrupts playback.

This is a streaming estimate, not an offline whole-track or album
ReplayGain scan. It makes no extra reads and persists no analysis,
so no database or Telegram changes are needed. Very short playback
segments may not reach the initial analysis window. The setting,
mixer path, gapless playback and crossfade routing remain unchanged.
