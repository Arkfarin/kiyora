package io.github.arkfarin.kiyora.nativebridge

import org.junit.Test

class PlaybackTransportPromotionTest {
    @Test
    fun unacknowledgedTransportPromotionExpiresDespitePausedHeartbeatsAndRepeatedClicks() {
        val focus = PlaybackFocusState()
        val deadline = TransportPromotionDeadline()
        deadline.arm(100L)
        for (now in listOf(1000L, 4000L, 8099L)) {
            check(focus.publishedKind("paused") == "paused")
            check(deadline.awaitingAuthorization(true, focus.allowed))
            deadline.arm(now)
            check(!deadline.expired(now))
        }
        check(deadline.expired(8100L))
        check(focus.unconfirmedPromotion(foreground = true, beginPending = false))
        focus.userPaused()
        focus.released()
        deadline.clear()
        check(!deadline.expired(100_000L))
        check(!deadline.awaitingAuthorization(true, focus.allowed))
        check(focus.preservePausedRegistration(false, false, "paused"))
        check(focus.mayAcquire())
    }

    @Test
    fun livePlaybackAndPendingNativeBeginAreNotRetired() {
        val focus = PlaybackFocusState()
        check(!focus.unconfirmedPromotion(foreground = false, beginPending = false))
        check(!focus.unconfirmedPromotion(foreground = true, beginPending = true))
        focus.acquired(true)
        check(!focus.unconfirmedPromotion(foreground = true, beginPending = false))
        check(focus.permitsMetadataHandoff(true, true, true))
        val deadline = TransportPromotionDeadline()
        deadline.arm(100L)
        check(!deadline.awaitingAuthorization(true, focus.allowed))
    }

    @Test
    fun prolongedTransientLossDoesNotExpireButUnacknowledgedGainRevokesQueuedResume() {
        val focus = PlaybackFocusState()
        val deadline = TransportPromotionDeadline()
        focus.acquired(true)
        focus.lost(transient = true)
        check(!focus.unconfirmedPromotion(true, false))
        check(focus.resumePending)
        check(focus.gained())
        deadline.arm(100_000L)
        check(focus.unconfirmedPromotion(true, false))
        focus.lost(transient = true)
        deadline.clear()
        check(!focus.unconfirmedPromotion(true, false))
        check(!deadline.expired(200_000L))
        check(!focus.gained()) // already queued; no duplicate resume
        deadline.arm(200_000L)
        check(deadline.expired(208_000L))
        check(focus.unconfirmedPromotion(true, false))
        focus.userPaused()
        focus.released()
        check(!focus.mayAcquire()) // reject the stale automatic resume
        check(focus.mayAcquire()) // explicit user play remains possible
    }

    @Test
    fun retiredOwnerDeadlineDoesNotLeakToReplacement() {
        val deadline = TransportPromotionDeadline()
        deadline.arm(10L)
        deadline.clear()
        deadline.arm(20_000L)
        check(!deadline.expired(20_001L))
        check(deadline.expired(28_000L))
    }
}
