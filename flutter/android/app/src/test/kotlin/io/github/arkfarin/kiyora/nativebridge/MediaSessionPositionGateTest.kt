package io.github.arkfarin.kiyora.nativebridge

import org.junit.Test

class MediaSessionPositionGateTest {
    @Test
    fun steadyPlaybackUsesClockExtrapolationInsteadOfPublishingEveryHeartbeat() {
        val gate = MediaSessionPositionGate()
        val published = (0L..120L).count { second ->
            gate.shouldPublish("track-a", "playing", second * 1_000L, second * 1_000L)
        }
        // First state and one resynchronization every ten seconds.
        check(published == 13)
    }

    @Test
    fun transitionAndTrackHandoffAlwaysPublishAtTheSameTimestamp() {
        val gate = MediaSessionPositionGate()
        check(gate.shouldPublish("track-a", "playing", 3_000L, 100L))
        check(!gate.shouldPublish("track-a", "playing", 3_000L, 100L))
        check(gate.shouldPublish("track-a", "buffering", 3_000L, 100L))
        check(gate.shouldPublish("track-b", "buffering", 0L, 100L))
        check(gate.shouldPublish("track-b", "playing", 0L, 100L))
    }

    @Test
    fun seekAndUnexpectedPositionDiscontinuityPublishImmediately() {
        val gate = MediaSessionPositionGate()
        check(gate.shouldPublish("track-a", "playing", 2_000L, 1_000L))
        check(!gate.shouldPublish("track-a", "playing", 3_200L, 2_000L))
        check(gate.shouldPublish("track-a", "playing", 60_000L, 2_500L))
        check(!gate.shouldPublish("track-a", "playing", 60_100L, 2_600L))
        // A platform seek forces the next reported position even for small jumps.
        gate.invalidate()
        check(gate.shouldPublish("track-a", "playing", 60_300L, 2_650L))
    }

    @Test
    fun pausedSeekUpdatesPositionWithoutPeriodicBinderCalls() {
        val gate = MediaSessionPositionGate()
        check(gate.shouldPublish("track-a", "paused", 10_000L, 0L))
        check(!gate.shouldPublish("track-a", "paused", 10_000L, 9_999L))
        check(!gate.shouldPublish("track-a", "paused", 10_000L, 1_000_000L))
        check(gate.shouldPublish("track-a", "paused", 10_001L, 1_000_001L))
        check(!gate.shouldPublish("track-a", "paused", 10_001L, 1_000_001L))
    }

    @Test
    fun forcedPauseRecordsStateAndReactivationPublishesImmediately() {
        val gate = MediaSessionPositionGate()
        check(gate.shouldPublish("track-a", "playing", 5_000L, 1_000L))
        gate.record("track-a", "paused", 5_500L, 1_500L)
        check(!gate.shouldPublish("track-a", "paused", 5_500L, 1_600L))
        check(gate.shouldPublish("track-a", "playing", 5_500L, 1_700L))
    }
}
