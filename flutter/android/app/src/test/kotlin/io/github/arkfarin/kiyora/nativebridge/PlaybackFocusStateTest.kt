package io.github.arkfarin.kiyora.nativebridge

import org.junit.Test

/** JVM-only Android service policy regressions, discovered by Gradle/JUnit. */
class PlaybackFocusStateTest {
    @Test
    fun transientFocusLossSuppressesPlaybackAndResumesExactlyOnce() {
        val focus = PlaybackFocusState()
        check(focus.publishedKind("buffering") == "paused")
        focus.acquired(true)
        check(focus.allowed && focus.publishedKind("playing") == "playing")
        focus.lost(transient = true, wasPlaying = true)
        check(!focus.allowed && !focus.granted && focus.resumePending)
        // Late bridge updates must not publish PLAYING or reacquire the wake lock.
        check(focus.publishedKind("playing") == "paused")
        check(focus.publishedKind("buffering") == "paused")
        check(focus.gained())
        check(!focus.gained()) // duplicate callback must not enqueue another resume
        check(!focus.allowed && focus.granted)
        focus.paused() // delayed pause acknowledgement precedes resume acquisition
        check(focus.resumePending)
        focus.acquired(true)
        check(focus.allowed && !focus.resumePending)
    }

    @Test
    fun noisyPauseAndPermanentLossCancelAutoResume() {
        val focus = PlaybackFocusState()
        // Noisy output, explicit pause/stop and skip cancel transient auto-resume.
        focus.acquired(true)
        focus.lost(transient = true, wasPlaying = true)
        focus.cancelResume()
        check(!focus.gained() && !focus.allowed)
        focus.released()
        check(!focus.granted && !focus.resumePending)

        focus.acquired(true)
        focus.lost(transient = false, wasPlaying = true)
        check(!focus.gained() && !focus.allowed && !focus.resumePending)
        focus.acquired(false)
        check(!focus.allowed && focus.publishedKind("playing") == "paused")
        check(focus.publishedKind("failed") == "failed")
    }

    @Test
    fun pausedServiceCanBeReclaimedWithoutDiscardingPlaybackRegistration() {
        val focus = PlaybackFocusState()
        check(focus.preservePausedRegistration(false, false, "paused"))
        check(!focus.preservePausedRegistration(true, false, "paused"))
        check(!focus.preservePausedRegistration(false, true, "paused"))
        check(!focus.preservePausedRegistration(false, false, "idle"))
        focus.acquired(true)
        check(!focus.preservePausedRegistration(false, false, "paused"))
    }
}
