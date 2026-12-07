package io.github.arkfarin.kiyora.nativebridge

import org.junit.Assert.*
import org.junit.Test
import java.util.UUID

class WidgetFavoriteRequestsTest {
    private val track = UUID.randomUUID().toString()
    private val target = WidgetFavoriteRequests.Target(UUID.randomUUID().toString(), track)
    private val profile = WidgetFavoriteRequests.Profile("profile-a", "session-a")

    private fun registry(capacity: Int = 32) = WidgetFavoriteRequests(capacity).also {
        it.observe(target)
        assertTrue(it.bind(target, profile))
    }

    @Test fun forgedNonceCannotCreateRequest() {
        val requests = registry()
        val legitimate = requireNotNull(requests.issue())
        assertFalse(requests.accept(UUID.randomUUID().toString()))
        assertTrue(requests.drain().isEmpty())
        assertTrue(requests.accept(legitimate))
        assertEquals(legitimate, requests.drain().single().token)
    }

    @Test fun nonceIsConsumedOnceEvenAfterDrain() {
        val requests = registry()
        val token = requireNotNull(requests.issue())
        assertTrue(requests.accept(token))
        assertFalse(requests.accept(token))
        assertEquals(listOf(token), requests.drain().map { it.token })
        assertFalse(requests.accept(token))
        assertTrue(requests.drain().isEmpty())
    }

    @Test fun rapidTapsAreDeliveredSeparatelyAndInOrder() {
        val requests = registry()
        val first = requireNotNull(requests.issue())
        val second = requireNotNull(requests.issue())
        assertNotEquals(first, second)
        assertTrue(requests.accept(first))
        assertTrue(requests.accept(second))
        val delivered = requests.drain()
        assertEquals(listOf(first, second), delivered.map { it.token })
        assertTrue(delivered.all { it.target == target && it.profile == profile })
        assertTrue(requests.drain().isEmpty())
    }

    @Test fun sameTrackUnderNewOwnerInvalidatesIssuedAndAcceptedRequests() {
        val requests = registry()
        val issued = requireNotNull(requests.issue())
        val accepted = requireNotNull(requests.issue())
        assertTrue(requests.accept(accepted))
        val replacement = target.copy(owner = UUID.randomUUID().toString())
        val otherProfile = WidgetFavoriteRequests.Profile("profile-b", "session-b")
        assertFalse(requests.bind(target, otherProfile))
        requests.observe(replacement)
        assertFalse(requests.matches(target, profile))
        assertNull(requests.issue())
        assertFalse(requests.accept(issued))
        assertTrue(requests.drain().isEmpty())
        assertFalse(requests.bind(target, profile))
        assertTrue(requests.bind(replacement, otherProfile))
        assertFalse(requests.matches(replacement, profile))
        val fresh = requireNotNull(requests.issue())
        assertTrue(requests.accept(fresh))
        assertEquals(otherProfile, requests.drain().single().profile)
    }

    @Test fun queueCapacityCountsBothIssuedAndAcceptedRequests() {
        val requests = registry(capacity = 2)
        val first = requireNotNull(requests.issue())
        assertTrue(requests.accept(first))
        val second = requireNotNull(requests.issue())
        assertNull(requests.issue())
        assertTrue(requests.accept(second))
        assertNull(requests.issue())
        assertEquals(listOf(first, second), requests.drain().map { it.token })
        assertNotNull(requests.issue())
    }
}
