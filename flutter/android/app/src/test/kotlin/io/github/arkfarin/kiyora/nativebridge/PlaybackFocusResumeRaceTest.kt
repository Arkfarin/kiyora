package io.github.arkfarin.kiyora.nativebridge

import org.junit.Test

class PlaybackFocusResumeRaceTest {
    @Test
    fun transientLossBeforeFirstPlayingUpdateStillResumes() {
        val focus = PlaybackFocusState()
        focus.acquired(true)
        // Native resume has acquired focus, but Rust's last published state
        // remains paused until the next playback update.
        check(focus.publishedKind("paused") == "paused")
        focus.lost(transient = true)
        check(focus.resumePending)
        check(!focus.allowed)
        check(focus.gained())
        check(!focus.gained())
    }

    @Test
    fun transientLossWithoutPlaybackAuthorizationDoesNotResume() {
        val focus = PlaybackFocusState()
        focus.acquired(true)
        focus.paused()
        focus.lost(transient = true)
        check(!focus.resumePending)
        check(!focus.gained())
    }
}
