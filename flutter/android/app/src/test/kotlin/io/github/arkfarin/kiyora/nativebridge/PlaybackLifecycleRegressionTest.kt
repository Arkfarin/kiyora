package io.github.arkfarin.kiyora.nativebridge

import org.junit.Test

class PlaybackLifecycleRegressionTest {
    @Test
    fun noisyCancelAfterGainRejectsAlreadyQueuedResume() {
        val focus = PlaybackFocusState()
        focus.acquired(true)
        focus.lost(transient = true)
        check(focus.gained())
        focus.cancelResume()
        focus.released()
        check(!focus.mayAcquire())
        check(!focus.allowed && !focus.resumePending)
        check(focus.mayAcquire()) // subsequent explicit play is possible
    }

    @Test
    fun secondTransientLossDoesNotReacquireOrDuplicateQueuedResume() {
        val focus = PlaybackFocusState()
        focus.acquired(true)
        focus.lost(transient = true)
        check(focus.gained())
        focus.lost(transient = true)
        check(!focus.mayAcquire())
        check(focus.resumePending && !focus.allowed)
        check(focus.gained())
        check(!focus.gained())
        check(focus.mayAcquire())
        focus.acquired(true)
        check(focus.allowed && !focus.resumePending)
    }

    @Test
    fun secondGainBeforeQueuedResumeDoesNotEnqueueAnother() {
        val focus = PlaybackFocusState()
        focus.acquired(true)
        focus.lost(transient = true)
        check(focus.gained())
        focus.lost(transient = true)
        check(!focus.gained())
        check(!focus.mayAcquire())
        // The replacement is queued only after the stale request is consumed,
        // hence behind the second pause.
        check(focus.dispatchPendingResume())
        check(!focus.dispatchPendingResume())
        check(focus.mayAcquire())
    }

    @Test
    fun permanentLossRevokesQueuedResumeButNewOwnerStartsClean() {
        val focus = PlaybackFocusState()
        focus.acquired(true)
        focus.lost(transient = true)
        check(focus.gained())
        focus.lost(transient = false)
        focus.released()
        check(!focus.mayAcquire())
        focus.acquired(true)
        focus.lost(transient = true)
        check(focus.gained())
        focus.cancelResume()
        // The old owner's revoked request survives service teardown.
        focus.released()
        check(PlaybackFocusState().mayAcquire()) // a new registration
        check(!focus.mayAcquire())
    }

    @Test
    fun failedPromotionBeforeDispatchDoesNotPoisonNextExplicitPlay() {
        val focus = PlaybackFocusState()
        focus.acquired(true)
        focus.lost(transient = true)
        check(focus.gained())
        focus.resumeNotSent()
        focus.cancelResume()
        focus.released()
        check(focus.mayAcquire())
    }

    @Test
    fun rejectedNotificationPromotionPreservesOnlyPausedRegistration() {
        val focus = PlaybackFocusState()
        for (action in listOf(NativePlayback.RESUME, NativePlayback.NEXT, NativePlayback.PREVIOUS)) {
            check(focus.preserveAfterRejectedPromotion(action, false, "paused"))
            check(!focus.preserveAfterRejectedPromotion(action, true, "paused"))
            check(!focus.preserveAfterRejectedPromotion(action, false, "playing"))
        }
        check(!focus.preserveAfterRejectedPromotion(NativePlayback.STOP, false, "paused"))
        focus.acquired(true)
        check(!focus.preserveAfterRejectedPromotion(NativePlayback.RESUME, false, "paused"))
    }

}
