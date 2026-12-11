package io.github.arkfarin.kiyora.nativebridge

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaMetadata
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock

/** Main-thread policy; a focus callback alone cannot authorize PCM playback. */
internal class PlaybackFocusState {
    var granted = false
        private set
    var allowed = false
        private set
    var resumePending = false
        private set
    private var resumeDispatched = false
    private var resumeInvalidated = false
    // A resume sent to Rust cannot be removed from its command queue. If
    // headphones disconnect or the user cancels in the meantime, reject its
    // next focus acquisition rather than restarting sound on the speaker.
    private var rejectQueuedResume = false

    fun acquired(success: Boolean) {
        granted = success
        allowed = success
        resumePending = false
        resumeDispatched = false
        resumeInvalidated = false
    }

    // Focus acquisition authorizes playback before Rust publishes its next
    // state update. In particular, a resume may still report "paused".
    fun lost(transient: Boolean, wasPlaying: Boolean = allowed) {
        if (!transient) cancelResume()
        else if (resumeDispatched) resumeInvalidated = true
        resumePending = transient && (resumePending || (allowed && wasPlaying))
        granted = false
        allowed = false
        // Keep an already queued resume fenced across another transient loss.
        // A second gain must not queue a duplicate before the first is handled.
    }

    fun gained(): Boolean {
        granted = true
        return dispatchPendingResume()
    }

    fun dispatchPendingResume(): Boolean {
        if (!granted || !resumePending || resumeDispatched) return false
        resumeDispatched = true
        return true
    }

    fun paused() { allowed = false }

    // Explicit user intent must revoke authorization immediately. Waiting for
    // the Rust pause acknowledgement leaves a window where an intervening
    // transient focus loss can schedule an unwanted automatic resume.
    fun userPaused() {
        cancelResume()
        allowed = false
    }

    fun cancelResume() {
        if (resumeDispatched) rejectQueuedResume = true
        resumePending = false
        resumeDispatched = false
        resumeInvalidated = false
    }

    fun resumeNotSent() {
        resumeDispatched = false
        resumeInvalidated = false
    }

    fun mayAcquire(): Boolean {
        if (rejectQueuedResume) {
            rejectQueuedResume = false
            return false
        }
        if (resumeDispatched && (!granted || resumeInvalidated)) {
            // A second loss has queued a newer pause, so the first resume
            // must not authorize PCM even if focus has already returned.
            resumeNotSent()
            return false
        }
        return true
    }

    fun released() {
        cancelResume()
        granted = false
        allowed = false
    }

    fun publishedKind(kind: String): String =
        if (!allowed && (kind == "playing" || kind == "buffering")) "paused" else kind

    // A PCM boundary can keep the same device and foreground service only
    // while the OS still authorizes audio. Metadata-only advancement must
    // never request focus or turn a paused session back into playback.
    fun permitsMetadataHandoff(foreground: Boolean, registrationCurrent: Boolean, sessionActive: Boolean): Boolean =
        granted && allowed && foreground && registrationCurrent && sessionActive

    fun preservePausedRegistration(foreground: Boolean, beginPending: Boolean, lastPublished: String?): Boolean =
        !foreground && !allowed && !beginPending && lastPublished == "paused"

    fun preserveAfterRejectedPromotion(action: String?, beginPending: Boolean, reportedKind: String): Boolean =
        action in listOf(NativePlayback.RESUME, NativePlayback.NEXT, NativePlayback.PREVIOUS) &&
            preservePausedRegistration(false, beginPending, reportedKind)

    // Waiting for the OS to return transient focus is intentional. Waiting
    // forever for an already dispatched transport command is not.
    fun unconfirmedPromotion(foreground: Boolean, beginPending: Boolean): Boolean =
        foreground && !allowed && !beginPending && (!resumePending || (resumeDispatched && granted))

}

/** A transport request can promote the service before Rust accepts it. A
 * paused heartbeat must not extend this deadline, nor may repeated clicks. */
internal class TransportPromotionDeadline {
    private var startedAt: Long? = null

    fun arm(now: Long) { if (startedAt == null) startedAt = now }
    fun clear() { startedAt = null }
    fun expired(now: Long): Boolean = startedAt?.let { now - it >= 8_000L } == true
    fun awaitingAuthorization(foreground: Boolean, allowed: Boolean): Boolean =
        startedAt != null && foreground && !allowed
}

/** Android extrapolates a playing MediaSession position from its elapsed-realtime
 * timestamp. Rust's frequent heartbeats should not each trigger a Binder update. */
internal class MediaSessionPositionGate {
    private var trackId: String? = null
    private var kind: String? = null
    private var positionMs = 0L
    private var publishedAtMs = 0L

    fun invalidate() { kind = null }

    fun record(track: String?, state: String, position: Long, now: Long) {
        trackId = track
        kind = state
        positionMs = position
        publishedAtMs = now
    }

    fun shouldPublish(track: String?, state: String, position: Long, now: Long): Boolean {
        val elapsed = (now - publishedAtMs).coerceAtLeast(0L)
        val estimated = positionMs + if (kind == "playing") elapsed else 0L
        val discontinuity = if (state == "playing" && kind == "playing") {
            kotlin.math.abs(position - estimated) >= 1_500L
        } else position != positionMs
        // A paused/buffering position does not advance on Android's clock;
        // publishing an identical position every ten seconds only wakes IPC.
        if (kind == state && trackId == track && !discontinuity &&
            (state != "playing" || elapsed < 10_000L)) return false
        record(track, state, position, now)
        return true
    }
}

/** Cheap accounting of the service's own WakeLock calls. Android's actual
 * kernel-held time must still be measured with batterystats / Perfetto. */
internal class PlaybackWakeAccounting {
    var acquisitions = 0L
        private set
    var renewals = 0L
        private set
    var releases = 0L
        private set
    var unobservedExpirations = 0L
        private set
    var totalHeldMs = 0L
        private set
    var longestHeldMs = 0L
        private set
    private var beganAt: Long? = null
    private val reasons = linkedMapOf<String, Long>()

    fun acquired(now: Long, reason: String) {
        if (beganAt == null) {
            beganAt = now
            acquisitions++
        } else {
            renewals++
        }
        reasons[reason] = (reasons[reason] ?: 0L) + 1L
    }

    fun released(now: Long, reason: String) {
        val start = beganAt ?: return
        val elapsed = (now - start).coerceAtLeast(0L)
        totalHeldMs += elapsed
        longestHeldMs = maxOf(longestHeldMs, elapsed)
        releases++
        beganAt = null
        reasons[reason] = (reasons[reason] ?: 0L) + 1L
    }

    fun noLongerHeld(reason: String) {
        if (beganAt == null) return
        // A timed Android WakeLock may have expired while the service was not
        // scheduled. Its exact end time is unknown; don't fabricate duration.
        beganAt = null
        unobservedExpirations++
        reasons[reason] = (reasons[reason] ?: 0L) + 1L
    }

    fun summary(): String = "acquire=$acquisitions renew=$renewals release=$releases " +
        "unobservedExpirations=$unobservedExpirations " +
        "observedHeldMs=$totalHeldMs observedLongestMs=$longestHeldMs reasons=$reasons"
}

/** OS integration for the Rust PCM engine. No WebView audio and no second decoder. */
class PlaybackService : Service() {
    companion object {
        private const val CHANNEL = "kiyora.playback"
        private const val NOTIFICATION = 48151
        // The detached paused service can be reclaimed before an already
        // queued native resume arrives. Keep its revocation with the Rust
        // registration, not with the Android Service instance. Weak keys
        // release closed registrations without retaining their Context.
        // Like NativePlayback, all accesses are on the main looper.
        private val focusStates = java.util.WeakHashMap<NativePlayback.Registration, PlaybackFocusState>()
    }
    private val main = Handler(Looper.getMainLooper())
    private lateinit var audio: AudioManager
    private lateinit var notifications: NotificationManager
    private lateinit var wake: PowerManager.WakeLock
    private var active: NativePlayback.Registration? = null
    internal var session: MediaSession? = null
        private set
    private var focusRequest: AudioFocusRequest? = null
    private var focusEpoch = Any()
    private var focus = PlaybackFocusState()
    private var artwork: Bitmap? = null
    private var artworkTrack: String? = null
    private val transportActions = PlaybackState.ACTION_PLAY or PlaybackState.ACTION_PAUSE or PlaybackState.ACTION_PLAY_PAUSE or PlaybackState.ACTION_STOP or PlaybackState.ACTION_SEEK_TO or PlaybackState.ACTION_SKIP_TO_NEXT or PlaybackState.ACTION_SKIP_TO_PREVIOUS
    private var foreground = false
    internal val isForeground: Boolean get() = foreground
    private var receiverRegistered = false
    private var lastPublishedState: String? = null
    private var wakeRenewedAt = 0L
    private val wakeAccounting = PlaybackWakeAccounting()
    private val transportPromotion = TransportPromotionDeadline()
    private val mediaPositionGate = MediaSessionPositionGate()
    private val pendingIntents = mutableListOf<PendingIntent>()
    private var watchdogScheduled = false
    private val watchdog = object : Runnable {
        override fun run() {
            watchdogScheduled = false
            val now = SystemClock.elapsedRealtime()
            val player = active
            if (player != null && NativePlayback.owns(player, this@PlaybackService) &&
                transportPromotion.expired(now) && focus.unconfirmedPromotion(foreground, player.ready != null)) {
                // No focus authorization arrived after a notification/media
                // button promoted us. Do not destroy the paused Rust queue;
                // a later explicit resume may still start a new promotion.
                focus.userPaused()
                when (player.state.optString("state")) {
                    "idle", "failed" -> { stopPlayback(); return }
                    else -> pausePlayback()
                }
            }
            // A paused session belongs to the Rust player. Android may
            // reclaim this service, but elapsed pause time must never erase
            // its queue, position or ability to resume.
            if (player != null && focus.allowed && now - player.lastUpdateMs > 30_000) {
                NativePlayback.control(player, "stop")
                releasePlaybackWake("stale_playback_registration")
                stopPlayback()
                return
            }
            scheduleWatchdog()
        }
    }

    private fun scheduleWatchdog() {
        val shouldRun = active != null && (focus.allowed ||
            transportPromotion.awaitingAuthorization(foreground, focus.allowed))
        if (shouldRun && !watchdogScheduled) {
            watchdogScheduled = true
            main.postDelayed(watchdog, 10_000L)
        } else if (!shouldRun && watchdogScheduled) {
            main.removeCallbacks(watchdog)
            watchdogScheduled = false
        }
    }
    private val noisy = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            val registration = active ?: return
            if (intent?.action == AudioManager.ACTION_AUDIO_BECOMING_NOISY && NativePlayback.owns(registration, this@PlaybackService) && (focus.allowed || focus.resumePending)) {
                focus.userPaused()
                NativePlayback.control(registration, "pause")
                pausePlayback()
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        audio = getSystemService(AudioManager::class.java)
        notifications = getSystemService(NotificationManager::class.java)
        wake = getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "kiyora:playback").apply { setReferenceCounted(false) }
        notifications.createNotificationChannel(NotificationChannel(CHANNEL, "Music playback", NotificationManager.IMPORTANCE_LOW))
        val filter = IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY)
        if (Build.VERSION.SDK_INT >= 33) registerReceiver(noisy, filter, Context.RECEIVER_NOT_EXPORTED)
        else registerReceiver(noisy, filter)
        receiverRegistered = true
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val owner = intent?.getStringExtra(NativePlayback.OWNER)
        try {
            if (intent?.action == NativePlayback.STOP && active?.owner == owner) cancelFocusResume()
            if (owner == null || !NativePlayback.started(this, owner, intent.action)) {
                stopSelfResult(startId)
            } else if (intent.action == NativePlayback.PAUSE || intent.action == NativePlayback.STOP) {
                // started() may attach a previously detached registration.
                // Only revoke the owner targeted by this notification, and
                // do so before returning to the main looper.
                active?.takeIf { it.owner == owner && NativePlayback.owns(it, this) }?.let {
                    focus.userPaused()
                    pausePlayback()
                }
            }
        } catch (error: Exception) {
            val player = active
            val preserve = (error is IllegalStateException || error is SecurityException) &&
                player != null && NativePlayback.owns(player, this) &&
                focus.preserveAfterRejectedPromotion(intent?.action, player.ready != null, player.state.optString("state"))
            if (preserve) {
                android.util.Log.w("KiyoraPlayback", "Paused foreground promotion rejected", error)
            } else {
                player?.let { NativePlayback.control(it, "stop") }
            }
            // Retiring a detached paused registration leaves Rust's queue and
            // position intact; a later foreground app resume can reattach.
            stopPlayback()
        }
        // Android must not recreate an empty service without its Rust player.
        return START_NOT_STICKY
    }

    internal fun attach(registration: NativePlayback.Registration) {
        if (active != null && active !== registration) {
            releaseFocus()
            releasePlaybackWake("registration_switch")
            lastPublishedState = null
            artwork = null
            artworkTrack = null
            session?.release()
            session = null
            pendingIntents.forEach { it.cancel() }
            pendingIntents.clear()
        }
        if (active !== registration) {
            transportPromotion.clear()
            focus = focusStates.getOrPut(registration) { PlaybackFocusState() }
            mediaPositionGate.invalidate()
        }
        active = registration
        if (session == null) {
            session = MediaSession(this, "kiyora").apply {
                setCallback(object : MediaSession.Callback() {
                    override fun onPlay() {
                        if (!NativePlayback.owns(registration, this@PlaybackService)) return
                        promoteAndControl(registration, "resume")
                    }
                    override fun onPause() {
                        if (!NativePlayback.owns(registration, this@PlaybackService)) return
                        focus.userPaused()
                        NativePlayback.control(registration, "pause")
                        pausePlayback()
                    }
                    override fun onSkipToNext() {
                        if (!NativePlayback.owns(registration, this@PlaybackService)) return
                        cancelFocusResume(); promoteAndControl(registration, "next")
                    }
                    override fun onSkipToPrevious() {
                        if (!NativePlayback.owns(registration, this@PlaybackService)) return
                        cancelFocusResume(); promoteAndControl(registration, "previous")
                    }
                    override fun onStop() {
                        if (!NativePlayback.owns(registration, this@PlaybackService)) return
                        focus.userPaused()
                        NativePlayback.control(registration, "stop")
                        pausePlayback()
                    }
                    override fun onSeekTo(pos: Long) {
                        if (pos >= 0 && NativePlayback.owns(registration, this@PlaybackService)) {
                            mediaPositionGate.invalidate()
                            NativePlayback.control(registration, "seek", pos)
                        }
                    }
                }, main)
                setPlaybackToLocal(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
                isActive = true
            }
        }
        val trackId = registration.metadata.optString("track_id")
        if (trackId != artworkTrack) { artwork = null; artworkTrack = trackId }
        publishMetadata()
        updatePlayback(publishNotification = false)
        scheduleWatchdog()
    }

    private fun publishMetadata() {
        val metadata = active?.metadata ?: return
        val builder = MediaMetadata.Builder()
            .putString(MediaMetadata.METADATA_KEY_TITLE, metadata.optString("title"))
            .putString(MediaMetadata.METADATA_KEY_ARTIST, metadata.optString("performer"))
            .putLong(MediaMetadata.METADATA_KEY_DURATION, metadata.optLong("duration_ms", 0))
        artwork?.let { builder.putBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART, it) }
        session?.setMetadata(builder.build())
    }

    /** Change the title/artwork of a continuous PCM boundary in place.
     * This is only called on main after a fenced Rust transition. It does not
     * promote a detached service, request audio focus, or reattach the player.
     */
    internal fun handoffMetadata(registration: NativePlayback.Registration, metadata: org.json.JSONObject): Boolean {
        if (!focus.permitsMetadataHandoff(
                foreground = foreground,
                registrationCurrent = active === registration && NativePlayback.owns(registration, this),
                sessionActive = session?.isActive == true,
            ) || registration.state.optString("state") != "playing") return false

        val previousMetadata = registration.metadata
        val previousState = registration.state
        val previousArtwork = artwork
        val previousArtworkTrack = artworkTrack
        registration.metadata = metadata
        registration.state = org.json.JSONObject()
            .put("state", "playing")
            .put("position_ms", 0L)
        registration.lastUpdateMs = SystemClock.elapsedRealtime()
        artwork = null
        artworkTrack = metadata.optString("track_id")
        return try {
            publishMetadata()
            updatePlayback(publishNotification = false)
            // Already foreground and focus-authorized. Update only the
            // visible title and controls on the current notification.
            notifications.notify(NOTIFICATION, notification())
            true
        } catch (error: Exception) {
            registration.metadata = previousMetadata
            registration.state = previousState
            artwork = previousArtwork
            artworkTrack = previousArtworkTrack
            try { publishMetadata() } catch (_: Exception) {}
            android.util.Log.w("KiyoraPlayback", "Seamless metadata update rejected", error)
            false
        }
    }

    internal fun setArtwork(trackId: String, bytes: ByteArray) {
        val registration = active ?: return
        if (!NativePlayback.owns(registration, this) || registration.metadata.optString("track_id") != trackId) return
        require(bytes.size <= 256 * 1024)
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        require(bounds.outWidth in 1..256 && bounds.outHeight in 1..256)
        artwork = BitmapFactory.decodeByteArray(bytes, 0, bytes.size) ?: return
        artworkTrack = trackId
        publishMetadata()
        KiyoraWidgetProvider.publish(this, active, artwork.takeIf { artworkTrack == active?.metadata?.optString("track_id") }, focus.allowed && active?.state?.optString("state") == "playing")
        if (foreground) promote() else notifications.notify(NOTIFICATION, notification())
    }

    internal fun promote() {
        val notification = notification()
        if (Build.VERSION.SDK_INT >= 29) startForeground(NOTIFICATION, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
        else startForeground(NOTIFICATION, notification)
        foreground = true
    }

    internal fun promoteForTransport() {
        promote()
        if (!focus.allowed) transportPromotion.arm(SystemClock.elapsedRealtime())
        scheduleWatchdog()
    }

    private fun promoteAndControl(registration: NativePlayback.Registration, action: String, automaticResume: Boolean = false) {
        try {
            promoteForTransport()
            NativePlayback.control(registration, action)
        } catch (error: IllegalStateException) {
            // Android can reject a background foreground-service promotion.
            // Keep a paused registration resumable from the foreground app.
            android.util.Log.w("KiyoraPlayback", "Foreground promotion rejected", error)
            if (automaticResume) focus.resumeNotSent()
            cancelFocusResume()
        } catch (error: SecurityException) {
            android.util.Log.w("KiyoraPlayback", "Foreground promotion not permitted", error)
            if (automaticResume) focus.resumeNotSent()
            cancelFocusResume()
        }
    }

    internal fun acquirePlaybackFocus(): Boolean {
        // A startForegroundService launch must be acknowledged even when
        // the queued resume is rejected; completeBegin will pause/detach it.
        try {
            promote()
        } catch (error: IllegalStateException) {
            android.util.Log.w("KiyoraPlayback", "Playback foreground promotion rejected", error)
            // completeBegin catches failures and pauses, but a newly started
            // foreground service that cannot promote must also stop itself
            // before Android's startForeground deadline. Do not stop Rust's
            // paused registration just because background launch was denied.
            if (!foreground) stopPlayback()
            return false
        } catch (error: SecurityException) {
            android.util.Log.w("KiyoraPlayback", "Playback foreground promotion not permitted", error)
            if (!foreground) stopPlayback()
            return false
        }
        if (!focus.mayAcquire()) {
            if (focus.dispatchPendingResume()) {
                // Focus returned before the stale resume reached Rust.
                // Append a new resume behind the already queued newer pause.
                active?.let { promoteAndControl(it, "resume", automaticResume = true) }
            }
            return false
        }
        if (!focus.granted) {
            // Explicit playback while focus is still interrupted supersedes the
            // previous request. Do not leave an abandoned listener in the stack.
            releaseFocus()
            val registration = checkNotNull(active)
            val epoch = Any().also { focusEpoch = it }
            val attributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build()
            val listener = AudioManager.OnAudioFocusChangeListener { change ->
                // Binder may deliver an old request's callback after stop/resume
                // or a profile change. It must never pause the replacement.
                if (active === registration && focusEpoch === epoch && NativePlayback.owns(registration, this)) {
                    when (change) {
                        AudioManager.AUDIOFOCUS_GAIN -> {
                            if (focus.gained()) {
                                // The queued pause may still be reaching Rust.
                                // Clear this flag only once resume acquires focus.
                                promoteAndControl(registration, "resume", automaticResume = true)
                            } else if (focus.resumePending && focus.unconfirmedPromotion(foreground, registration.ready != null)) {
                                // A second transient loss may have invalidated
                                // an already queued resume. Start its deadline
                                // only once the OS returns focus again.
                                transportPromotion.arm(SystemClock.elapsedRealtime())
                                scheduleWatchdog()
                            }
                        }
                        AudioManager.AUDIOFOCUS_LOSS,
                        AudioManager.AUDIOFOCUS_LOSS_TRANSIENT,
                        AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                            focus.lost(change != AudioManager.AUDIOFOCUS_LOSS)
                            if (focus.resumePending) transportPromotion.clear()
                            NativePlayback.control(registration, "pause")
                            pausePlayback()
                        }
                    }
                }
            }
            val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(attributes).setAcceptsDelayedFocusGain(false)
                .setWillPauseWhenDucked(true).setOnAudioFocusChangeListener(listener, main)
                .build().also { focusRequest = it }
            val result = audio.requestAudioFocus(request)
            focus.acquired(result == AudioManager.AUDIOFOCUS_REQUEST_GRANTED)
        }
        if (focus.granted) {
            focus.acquired(true)
            transportPromotion.clear()
            lastPublishedState = null
            renewWakeLock()
            session?.isActive = true
        }
        scheduleWatchdog()
        return focus.allowed
    }

    internal fun updatePlayback(publishNotification: Boolean = true) {
        val state = active?.state ?: return
        val reportedKind = state.optString("state", "idle")
        val kind = focus.publishedKind(reportedKind)
        val code = when (kind) {
            "playing" -> PlaybackState.STATE_PLAYING
            "buffering" -> PlaybackState.STATE_BUFFERING
            "paused" -> PlaybackState.STATE_PAUSED
            "failed" -> PlaybackState.STATE_ERROR
            else -> PlaybackState.STATE_STOPPED
        }
        val position = state.optLong("position_ms", 0)
        val now = SystemClock.elapsedRealtime()
        session?.let { currentSession ->
            if (mediaPositionGate.shouldPublish(active?.metadata?.optString("track_id"), kind, position, now)) {
                currentSession.setPlaybackState(PlaybackState.Builder()
                    .setActions(transportActions)
                    .setState(code, position, if (kind == "playing") 1f else 0f, now).build())
            }
        }
        KiyoraWidgetProvider.publish(this, active, artwork.takeIf { artworkTrack == active?.metadata?.optString("track_id") }, kind == "playing")
        // Attaching for a notification command must not repeat pause/stop side
        // effects before that command has even reached the Rust player.
        if (!publishNotification) return
        // Ignore late playing/buffering updates while focus is suspended.
        // They may have been queued before the Rust pause command arrived.
        if (kind != reportedKind) return
        val previousKind = lastPublishedState
        val stateChanged = previousKind != kind
        lastPublishedState = kind
        when (kind) {
            "playing", "buffering" -> {
                renewWakeLock()
                // MediaSession already receives the new playback position above.
                // Reposting an identical foreground notification every second
                // forces ActivityManager/NotificationManager work on the main
                // thread while the user is scrolling through the library.
                // prepare(), resume(), focus regain and artwork changes publish
                // a fresh notification when its visible content changes.
                if (!foreground || (stateChanged && previousKind !in listOf("playing", "buffering"))) promote()
            }
            "paused" -> if (stateChanged && !transportPromotion.awaitingAuthorization(foreground, focus.allowed)) pausePlayback()
            "idle", "failed" -> if (stateChanged) stopPlayback()
        }
        scheduleWatchdog()
    }

    internal fun pausePlayback() {
        // A rejected Rust control can synchronously retire this service.
        // Never recreate its notification or change the retired registration.
        val registration = active ?: return
        if (!NativePlayback.owns(registration, this)) return
        lastPublishedState = "paused"
        focus.paused()
        if (!focus.resumePending) {
            transportPromotion.clear()
            releaseFocus()
        }
        releasePlaybackWake("pause")
        active?.state?.put("state", "paused")
        session?.setPlaybackState(PlaybackState.Builder()
            .setActions(transportActions)
            .setState(PlaybackState.STATE_PAUSED, active?.state?.optLong("position_ms", 0) ?: 0, 0f, SystemClock.elapsedRealtime()).build())
        mediaPositionGate.record(active?.metadata?.optString("track_id"), "paused",
            active?.state?.optLong("position_ms", 0) ?: 0, SystemClock.elapsedRealtime())
        KiyoraWidgetProvider.publish(this, active, artwork.takeIf { artworkTrack == active?.metadata?.optString("track_id") }, false)
        if (foreground) {
            // startForeground posts through ActivityManager asynchronously.
            // Publish the paused content through the same ordered path before
            // detaching; a direct notify() could be overwritten by an older
            // in-flight foreground notification carrying a Pause action.
            try {
                promote()
            } catch (error: IllegalStateException) {
                android.util.Log.w("KiyoraPlayback", "Paused foreground update rejected", error)
                releaseFocus()
            } catch (error: SecurityException) {
                android.util.Log.w("KiyoraPlayback", "Paused foreground update not permitted", error)
                releaseFocus()
            }
            // Retain foreground eligibility during transient focus loss. On
            // Android 15 the focus-gain callback may arrive in the background.
            if (!focus.resumePending) {
                stopForeground(STOP_FOREGROUND_DETACH)
                foreground = false
            }
        } else if (session != null) {
            notifications.notify(NOTIFICATION, notification())
        }
        scheduleWatchdog()
    }

    internal fun stopPlayback() {
        transportPromotion.clear()
        lastPublishedState = "idle"
        mediaPositionGate.invalidate()
        KiyoraWidgetProvider.clear(this)
        NativePlayback.retiring(this)
        releaseFocus()
        releasePlaybackWake("stop")
        session?.isActive = false
        stopForeground(STOP_FOREGROUND_REMOVE)
        foreground = false
        notifications.cancel(NOTIFICATION)
        pendingIntents.forEach { it.cancel() }
        pendingIntents.clear()
        scheduleWatchdog()
        stopSelf()
    }

    internal fun cancelFocusResume() {
        val interrupted = focus.resumePending
        focus.cancelResume()
        if (interrupted && !focus.allowed) pausePlayback()
    }

    private fun releaseFocus() {
        focusEpoch = Any()
        focusRequest?.let { audio.abandonAudioFocusRequest(it) }
        focusRequest = null
        focus.released()
    }

    private fun releasePlaybackWake(reason: String) {
        if (!wake.isHeld) {
            wakeAccounting.noLongerHeld("lock_no_longer_held:$reason")
            return
        }
        wake.release()
        wakeAccounting.released(SystemClock.elapsedRealtime(), reason)
    }

    private fun renewWakeLock() {
        // Rust reports state once per second; the timeout bounds a dead bridge.
        // Refresh before expiration so a locked device cannot suspend the
        // engine between the timeout and the next state update.
        val now = SystemClock.elapsedRealtime()
        val alreadyHeld = wake.isHeld
        if (!alreadyHeld || now - wakeRenewedAt >= 60_000L) {
            if (!alreadyHeld) wakeAccounting.noLongerHeld("lock_expired_before_renewal")
            wake.acquire(10 * 60 * 1000L)
            wakeRenewedAt = now
            wakeAccounting.acquired(now, if (alreadyHeld) "playback_renewal" else "active_playback")
        }
    }

    private fun action(name: String): PendingIntent {
        val owner = checkNotNull(active).owner
        val intent = Intent(this, PlaybackService::class.java).setAction(name)
            .setData(android.net.Uri.parse("kiyora://media/$owner/$name"))
            .putExtra(NativePlayback.OWNER, owner)
        val flags = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        val pending = if (name in listOf(NativePlayback.RESUME, NativePlayback.NEXT, NativePlayback.PREVIOUS)) PendingIntent.getForegroundService(this, 0, intent, flags)
        else PendingIntent.getService(this, 0, intent, flags)
        if (!pendingIntents.contains(pending)) pendingIntents.add(pending)
        return pending
    }

    @Suppress("DEPRECATION")
    private fun notification(): Notification {
        val registration = checkNotNull(active)
        val playing = focus.publishedKind(registration.state.optString("state")) in listOf("playing", "buffering")
        val builder = Notification.Builder(this, CHANNEL)
        if (Build.VERSION.SDK_INT >= 31) builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        builder.setSmallIcon(android.R.drawable.ic_media_play)
            .setContentTitle(registration.metadata.optString("title", "kiyora"))
            .setContentText(registration.metadata.optString("performer"))
            .setCategory(Notification.CATEGORY_TRANSPORT).setOnlyAlertOnce(true)
            .setVisibility(Notification.VISIBILITY_PUBLIC).setOngoing(playing)
            .setDeleteIntent(action(NativePlayback.STOP))
            .addAction(if (playing) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play,
                if (playing) "Pause" else "Play", action(if (playing) NativePlayback.PAUSE else NativePlayback.RESUME))
            .addAction(android.R.drawable.ic_media_previous, "Previous", action(NativePlayback.PREVIOUS))
            .addAction(android.R.drawable.ic_media_next, "Next", action(NativePlayback.NEXT))
            .addAction(android.R.drawable.ic_menu_close_clear_cancel, "Stop", action(NativePlayback.STOP))
        artwork?.let { builder.setLargeIcon(it) }
        session?.let { builder.setStyle(Notification.MediaStyle().setMediaSession(it.sessionToken).setShowActionsInCompactView(1, 0, 2)) }
        packageManager.getLaunchIntentForPackage(packageName)?.let { launch ->
            builder.setContentIntent(PendingIntent.getActivity(this, 1, launch, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))
        }
        return builder.build()
    }

    override fun onDestroy() {
        transportPromotion.clear()
        // Reclaiming a detached, paused service must not stop the live Rust
        // registration. A later resume will start and attach a new service.
        active?.let { player ->
            if (focus.preservePausedRegistration(foreground, player.ready != null, lastPublishedState) &&
                NativePlayback.owns(player, this)) {
                player.state.put("state", "paused")
                NativePlayback.retiring(this)
            }
        }
        main.removeCallbacks(watchdog)
        watchdogScheduled = false
        releaseFocus()
        releasePlaybackWake("service_destroyed")
        if ((applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) != 0) {
            android.util.Log.d("KiyoraWakeLock", wakeAccounting.summary())
        }
        if (receiverRegistered) unregisterReceiver(noisy)
        session?.release()
        session = null
        artwork = null
        pendingIntents.forEach { it.cancel() }
        pendingIntents.clear()
        notifications.cancel(NOTIFICATION)
        NativePlayback.destroyed(this)
        active = null
        super.onDestroy()
    }
}
