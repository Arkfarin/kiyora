package io.github.arkfarin.kiyora.nativebridge

import org.junit.Test

class PlaybackWakeAccountingTest {
    @Test
    fun renewalDoesNotPretendToBeANewContinuousAcquisition() {
        val counters = PlaybackWakeAccounting()
        counters.acquired(1_000L, "active_playback")
        counters.acquired(61_000L, "playback_renewal")
        counters.released(76_000L, "pause")
        check(counters.acquisitions == 1L)
        check(counters.renewals == 1L)
        check(counters.releases == 1L)
        check(counters.totalHeldMs == 75_000L)
        check(counters.longestHeldMs == 75_000L)
    }

    @Test
    fun independentSessionsAccumulateDurationsAndIgnoreDuplicateRelease() {
        val counters = PlaybackWakeAccounting()
        counters.acquired(500L, "active_playback")
        counters.released(1_500L, "pause")
        counters.released(3_000L, "stop")
        counters.acquired(4_000L, "active_playback")
        counters.released(4_250L, "service_destroyed")
        check(counters.acquisitions == 2L)
        check(counters.releases == 2L)
        check(counters.totalHeldMs == 1_250L)
        check(counters.longestHeldMs == 1_000L)
    }

    @Test
    fun expiredLockDoesNotInventAnUnobservedHoldDuration() {
        val counters = PlaybackWakeAccounting()
        counters.acquired(0L, "active_playback")
        counters.noLongerHeld("lock_expired_before_renewal")
        counters.acquired(800_000L, "active_playback")
        counters.released(801_000L, "stop")
        check(counters.unobservedExpirations == 1L)
        check(counters.acquisitions == 2L)
        check(counters.totalHeldMs == 1_000L)
    }
}
