package io.github.arkfarin.kiyora.nativebridge

/** Pure mapping for widget gestures. Service ownership is checked separately. */
internal object KiyoraWidgetTransportPolicy {
    fun command(widgetAction: String, state: String): String? = when (widgetAction) {
        KiyoraWidgetProvider.ACTION_TOGGLE ->
            if (state == "playing" || state == "buffering") "pause" else "resume"
        KiyoraWidgetProvider.ACTION_NEXT -> "next"
        KiyoraWidgetProvider.ACTION_PREVIOUS -> "previous"
        else -> null
    }
}
