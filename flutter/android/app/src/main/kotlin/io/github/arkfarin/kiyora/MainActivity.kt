package io.github.arkfarin.kiyora

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.os.Bundle
import android.net.Uri
import io.github.arkfarin.kiyora.nativebridge.KiyoraWidgetProvider
import java.util.UUID
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var hostChannel: MethodChannel? = null
    private fun receiveWidgetFavorite(intent: Intent?) {
        val token = intent?.getStringExtra(KiyoraWidgetProvider.EXTRA_FAVORITE_NONCE) ?: return
        intent.removeExtra(KiyoraWidgetProvider.EXTRA_FAVORITE_NONCE)
        if (KiyoraWidgetProvider.acceptFavoriteNonce(token)) {
            // The capability is consumed once and queued in process. A callback
            // is only a wakeup; Flutter pulls the authorized requests in order.
            hostChannel?.invokeMethod("widgetFavoriteAvailable", null)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        receiveWidgetFavorite(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        receiveWidgetFavorite(intent)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        hostChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "io.github.arkfarin.kiyora/host").also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "preferencesDirectory" -> result.success(applicationContext.filesDir.absolutePath)
                    "musicDataNetworkAllowed" -> {
                        val allowMobileData = call.arguments as? Boolean ?: false
                        try {
                            val manager = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
                            result.success(allowMobileData ||
                                (manager.activeNetwork != null && !manager.isActiveNetworkMetered))
                        } catch (_: SecurityException) {
                            result.success(false)
                        }
                    }
                    "consumeWidgetFavorite" -> result.success(KiyoraWidgetProvider.drainFavoriteRequests())
                    "widgetFavoriteTarget", "widgetFavoriteCurrent", "widgetFavoriteState" -> {
                        val values = call.arguments as? Map<*, *>
                        val id = values?.get("trackId") as? String
                        val profile = values?.get("profileId") as? String
                        val session = values?.get("sessionId") as? String
                        val owner = values?.get("owner") as? String
                        val liked = values?.get("liked") as? Boolean
                        fun valid(value: String?) = value != null && runCatching { UUID.fromString(value).toString() == value }.getOrDefault(false)
                        if (id == null || profile == null || session == null || !valid(id) || !valid(profile) || !valid(session)) {
                            result.error("INVALID_TRACK", "Missing valid widget target", null)
                        } else if (call.method == "widgetFavoriteTarget") {
                            result.success(KiyoraWidgetProvider.bindFavoriteTarget(id, profile, session))
                        } else if (owner == null || !valid(owner)) {
                            result.error("INVALID_OWNER", "Missing valid widget owner", null)
                        } else if (call.method == "widgetFavoriteCurrent") {
                            result.success(KiyoraWidgetProvider.matchesFavoriteTarget(owner, id, profile, session))
                        } else if (liked == null) {
                            result.error("INVALID_STATE", "Missing favorite state", null)
                        } else {
                            KiyoraWidgetProvider.favoriteChanged(applicationContext, owner, id, profile, session, liked)
                            result.success(null)
                        }
                    }
                    "openProjectPage" -> {
                        try {
                            startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("https://github.com/Arkfarin/kiyora")))
                            result.success(null)
                        } catch (_: ActivityNotFoundException) {
                            result.error("NO_BROWSER", "No browser available", null)
                        } catch (_: SecurityException) {
                            result.error("NO_BROWSER", "Browser cannot be opened", null)
                        }
                    }
                    "openExternalUrl" -> {
                        val target = call.arguments as? String
                        val uri = target?.let { Uri.parse(it) }
                        val path = uri?.path ?: ""
                        if (uri?.scheme != "https" || uri.host != "github.com" ||
                            uri.userInfo != null || uri.port != -1 ||
                            (path != "/Arkfarin/kiyora/releases" &&
                             !path.startsWith("/Arkfarin/kiyora/releases/")) ||
                            uri.query != null || uri.fragment != null) {
                            result.error("INVALID_URL", "Only Kiyora GitHub releases may be opened", null)
                        } else {
                            try {
                                startActivity(Intent(Intent.ACTION_VIEW, uri))
                                result.success(null)
                            } catch (_: ActivityNotFoundException) {
                                result.error("NO_BROWSER", "No browser available", null)
                            } catch (_: SecurityException) {
                                result.error("NO_BROWSER", "Browser cannot be opened", null)
                            }
                        }
                    }
                    "openMusicDataUrl" -> {
                        val target = call.arguments as? String
                        if (!MusicDataLinkPolicy.allowed(target)) {
                            result.error("INVALID_URL", "Only trusted public music metadata links may be opened", null)
                        } else {
                            try {
                                startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(target)))
                                result.success(null)
                            } catch (_: ActivityNotFoundException) {
                                result.error("NO_BROWSER", "No browser available", null)
                            } catch (_: SecurityException) {
                                result.error("NO_BROWSER", "Browser cannot be opened", null)
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        hostChannel?.setMethodCallHandler(null)
        hostChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
