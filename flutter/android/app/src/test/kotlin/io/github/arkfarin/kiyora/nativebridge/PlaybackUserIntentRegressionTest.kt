package io.github.arkfarin.kiyora.nativebridge

import org.junit.Test

class PlaybackUserIntentRegressionTest {
    @Test
    fun userPauseBeforeRustAcknowledgementCannotBeUndoneByCallOrDuck() {
        val focus = PlaybackFocusState()
        focus.acquired(true)
        focus.userPaused()
        // A focus callback can arrive before the native PCM pause is handled.
        focus.lost(transient = true)
        check(!focus.resumePending)
        check(!focus.gained())
        check(!focus.allowed)
        check(focus.publishedKind("playing") == "paused")
        check(focus.mayAcquire())
        focus.acquired(true)
        check(focus.allowed) // a subsequent explicit play remains possible
    }

    @Test
    fun userStopAfterFocusGainRevokesQueuedResumeAcrossServiceRecreation() {
        val focus = PlaybackFocusState()
        focus.acquired(true)
        focus.lost(transient = true)
        check(focus.gained())
        focus.userPaused()
        focus.released()
        check(!focus.mayAcquire())
        check(!focus.allowed && !focus.resumePending)
        check(focus.mayAcquire())
    }
}
