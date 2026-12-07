package io.github.arkfarin.kiyora.nativebridge

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.net.Uri
import android.widget.RemoteViews
import io.github.arkfarin.kiyora.MainActivity
import io.github.arkfarin.kiyora.R

/** Home-screen controls for the same native MediaSession and Rust PCM engine.
 * UI widgets never open a second decoder, Flutter engine or profile storage.
 */
class KiyoraWidgetProvider : AppWidgetProvider() {
    companion object {
        const val EXTRA_FAVORITE_TRACK = "kiyora.widget.favoriteTrack"
        const val ACTION_TOGGLE = "kiyora.widget.toggle"
        const val ACTION_NEXT = "kiyora.widget.next"
        const val ACTION_PREVIOUS = "kiyora.widget.previous"
        const val ACTION_FAVORITE = "kiyora.widget.favorite"

        private data class Snapshot(
            val trackId: String,
            val title: String,
            val artist: String,
            val playing: Boolean,
        )

        private var current: Snapshot? = null
        private var currentArtwork: Bitmap? = null
        private var artworkSource: Bitmap? = null
        private var favoriteTrack: String? = null
        private var favorite: Boolean = false

        private fun manager(context: Context) = AppWidgetManager.getInstance(context)
        private fun component(context: Context) = ComponentName(context, KiyoraWidgetProvider::class.java)

        /** Called only on main, after profile/owner-fenced native metadata updates. */
        internal fun publish(context: Context, registration: NativePlayback.Registration?, artwork: Bitmap?, playing: Boolean) {
            val metadata = registration?.metadata
            val track = metadata?.optString("track_id")?.takeIf { it.isNotEmpty() }
            val next = if (track == null) null else Snapshot(
                trackId = track,
                title = metadata.optString("title", "Без названия").take(256),
                artist = metadata.optString("performer", "").take(256),
                playing = playing,
            )
            if (next == current && artworkSource === artwork) return
            current = next
            if (artworkSource !== artwork) {
                artworkSource = artwork
                // RemoteViews lives in the launcher's process. Keep its bitmap
                // below binder and AppWidget memory budgets even for huge covers.
                currentArtwork = artwork?.let { source ->
                    val factor = minOf(1.0, 128.0 / maxOf(source.width, source.height))
                    if (factor >= 1.0) source else Bitmap.createScaledBitmap(
                        source,
                        maxOf(1, (source.width * factor).toInt()),
                        maxOf(1, (source.height * factor).toInt()),
                        true,
                    )
                }
            }
            if (track != favoriteTrack) {
                favoriteTrack = null
                favorite = false
            }
            safelyRender(context)
        }

        /** Flutter's existing optimistic favorite cache is the source of truth. */
        internal fun favoriteChanged(context: Context, trackId: String, liked: Boolean) {
            if (trackId.isBlank() || trackId != current?.trackId) return
            if (favoriteTrack == trackId && favorite == liked) return
            favoriteTrack = trackId
            favorite = liked
            safelyRender(context)
        }

        internal fun clear(context: Context) {
            current = null
            artworkSource = null
            currentArtwork = null
            favoriteTrack = null
            favorite = false
            safelyRender(context)
        }

        private fun action(context: Context, command: String): PendingIntent {
            val intent = Intent(context, KiyoraWidgetProvider::class.java)
                .setAction(command)
                .setData(Uri.parse("kiyora://widget/${command.substringAfterLast('.')}"))
            return PendingIntent.getBroadcast(
                context,
                command.hashCode(),
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }

        private fun render(context: Context) {
            val ids = manager(context).getAppWidgetIds(component(context))
            if (ids.isEmpty()) return
            val snapshot = current
            val views = RemoteViews(context.packageName, R.layout.kiyora_app_widget)
            views.setTextViewText(R.id.kiyora_widget_title, snapshot?.title ?: "KIYORA")
            views.setTextViewText(R.id.kiyora_widget_artist, snapshot?.artist ?: "Нет воспроизведения")
            if (currentArtwork == null || snapshot == null) {
                views.setImageViewResource(R.id.kiyora_widget_artwork, R.mipmap.ic_launcher)
            } else {
                views.setImageViewBitmap(R.id.kiyora_widget_artwork, currentArtwork)
            }
            views.setImageViewResource(
                R.id.kiyora_widget_toggle,
                if (snapshot?.playing == true) R.drawable.kiyora_widget_pause else R.drawable.kiyora_widget_play,
            )
            views.setImageViewResource(
                R.id.kiyora_widget_favorite,
                if (favoriteTrack == snapshot?.trackId && favorite) R.drawable.kiyora_widget_favorite_on else R.drawable.kiyora_widget_favorite_off,
            )
            views.setOnClickPendingIntent(R.id.kiyora_widget_previous, action(context, ACTION_PREVIOUS))
            views.setOnClickPendingIntent(R.id.kiyora_widget_toggle, action(context, ACTION_TOGGLE))
            views.setOnClickPendingIntent(R.id.kiyora_widget_next, action(context, ACTION_NEXT))
            views.setOnClickPendingIntent(R.id.kiyora_widget_favorite, action(context, ACTION_FAVORITE))
            manager(context).updateAppWidget(ids, views)
        }

        private fun safelyRender(context: Context) {
            try {
                render(context)
            } catch (failure: RuntimeException) {
                android.util.Log.w("KiyoraWidget", "Widget update rejected by launcher", failure)
            }
        }

        private fun openPlayer(context: Context, favoriteTrack: String? = null) {
            val intent = Intent(context, MainActivity::class.java).addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            )
            if (favoriteTrack != null) intent.putExtra(EXTRA_FAVORITE_TRACK, favoriteTrack)
            context.startActivity(intent)
        }
    }

    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        super.onUpdate(context, manager, ids)
        safelyRender(context)
    }

    override fun onReceive(context: Context, intent: Intent) {
        super.onReceive(context, intent)
        when (intent.action) {
            ACTION_TOGGLE, ACTION_NEXT, ACTION_PREVIOUS -> {
                if (!NativePlayback.dispatchWidgetTransport(intent.action!!)) {
                    openPlayer(context)
                }
            }
            ACTION_FAVORITE -> {
                val id = current?.trackId
                openPlayer(context, id)
            }
        }
    }
}
