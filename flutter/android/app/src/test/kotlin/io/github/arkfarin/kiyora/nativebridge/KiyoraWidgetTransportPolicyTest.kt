package io.github.arkfarin.kiyora.nativebridge

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class KiyoraWidgetTransportPolicyTest {
    @Test fun toggleDependsOnActualNativePlayback() {
        assertEquals("pause", KiyoraWidgetTransportPolicy.command("kiyora.widget.toggle", "playing"))
        assertEquals("pause", KiyoraWidgetTransportPolicy.command("kiyora.widget.toggle", "buffering"))
        assertEquals("resume", KiyoraWidgetTransportPolicy.command("kiyora.widget.toggle", "paused"))
        assertEquals("resume", KiyoraWidgetTransportPolicy.command("kiyora.widget.toggle", "idle"))
    }

    @Test fun nextAndPreviousAreDistinctAndInvalidCommandsDoNothing() {
        assertEquals("next", KiyoraWidgetTransportPolicy.command("kiyora.widget.next", "paused"))
        assertEquals("previous", KiyoraWidgetTransportPolicy.command("kiyora.widget.previous", "playing"))
        assertNull(KiyoraWidgetTransportPolicy.command("kiyora.widget.favorite", "playing"))
        assertNull(KiyoraWidgetTransportPolicy.command("external.command", "playing"))
    }
}
