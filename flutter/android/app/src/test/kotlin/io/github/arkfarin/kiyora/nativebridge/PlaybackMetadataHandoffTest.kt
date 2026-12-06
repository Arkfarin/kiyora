package io.github.arkfarin.kiyora.nativebridge

import org.junit.Test

/** Policy contract for a gapless PCM transition's optional native metadata. */
class PlaybackMetadataHandoffTest {
    private fun permits(focus: PlaybackFocusState) = focus.permitsMetadataHandoff(
        foreground = true,
        registrationCurrent = true,
        sessionActive = true,
    )

    @Test
    fun handoffRequiresExistingFocusForegroundAndSameRegisteredSession() {
        val focus = PlaybackFocusState()
        check(!permits(focus))
        focus.acquired(true)
        check(permits(focus))
        check(!focus.permitsMetadataHandoff(false, true, true))
        check(!focus.permitsMetadataHandoff(true, false, true))
        check(!focus.permitsMetadataHandoff(true, true, false))
        focus.userPaused()
        check(!permits(focus))
        focus.acquired(false)
        check(!permits(focus))
    }

    @Test
    fun transientAndPermanentFocusLossBothInvalidatePreparedHandoff() {
        val focus = PlaybackFocusState()
        focus.acquired(true)
        check(permits(focus))
        focus.lost(transient = true, wasPlaying = true)
        check(!permits(focus))
        check(focus.gained())
        // Gain is only a resume request, NOT authorization of actual PCM.
        check(!permits(focus))
        focus.acquired(true)
        check(permits(focus))
        focus.lost(transient = false, wasPlaying = true)
        check(!permits(focus))
        check(!focus.gained())
        check(!permits(focus))
    }
}
