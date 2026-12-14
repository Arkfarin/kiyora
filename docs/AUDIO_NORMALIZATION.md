# Playback loudness

Kiyora estimates gated integrated loudness and true peak from PCM already
decoded for playback using ebur128. It targets −14 LUFS and caps measured
true peak at −1 dBTP. Before there are enough samples, the player keeps unity
gain (or the last estimate for the current source). The mixer slews gain
gradually; clipping protection remains in place.

The analyzer runs on the decoder worker, outside the PCM queue mutex. It
only runs while normalization is enabled, allocates no work on the audio
callback, and uses a bounded histogram. Seeking starts a fresh analysis
window; stale decoder generations cannot replace the published gain. A
bad measurement never interrupts playback.

This is a streaming estimate, not an offline whole-track or album
ReplayGain scan. It makes no extra reads and persists no analysis,
so no database or Telegram changes are needed. Very short playback
segments may not reach the initial 400 ms measurement window. The setting,
mixer path, gapless playback and crossfade routing remain unchanged.
