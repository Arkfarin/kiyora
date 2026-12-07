package io.github.arkfarin.kiyora

import android.content.ActivityNotFoundException
import android.content.Intent
import android.os.Bundle
import android.net.Uri
import io.github.arkfarin.kiyora.nativebridge.KiyoraWidgetProvider
import java.util.UUID
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var hostChannel: MethodChannel? = null
    private var pendingWidgetFavorite: Map<String, String>? = null

    private fun receiveWidgetFavorite(intent: Intent?) {
        val id = intent?.getStringExtra(KiyoraWidgetProvider.EXTRA_FAVORITE_TRACK) ?: return
        if (runCatching { UUID.fromString(id).toString() == id }.getOrDefault(false)) {
            val request = mapOf("trackId" to id, "token" to UUID.randomUUID().toString())
            pendingWidgetFavorite = request
            // Flutter may be restoring its local profile; a second consume call
            // on initialization recovers events delivered before Dart was ready.
            hostChannel?.invokeMethod("widgetFavorite", request)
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
                    "consumeWidgetFavorite" -> {
                        val pending = pendingWidgetFavorite
                        pendingWidgetFavorite = null
                        result.success(pending)
                    }
                    "widgetFavoriteState" -> {
                        val values = call.arguments as? Map<*, *>
                        val id = values?.get("trackId") as? String
                        val liked = values?.get("liked") as? Boolean
                        if (id == null || liked == null || !runCatching { UUID.fromString(id).toString() == id }.getOrDefault(false)) {
                            result.error("INVALID_TRACK", "Missing valid track and favorite state", null)
                        } else {
                            KiyoraWidgetProvider.favoriteChanged(applicationContext, id, liked)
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
