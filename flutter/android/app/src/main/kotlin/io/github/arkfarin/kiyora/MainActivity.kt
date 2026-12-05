package io.github.arkfarin.kiyora

import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var hostChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        hostChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "io.github.arkfarin.kiyora/host").also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "preferencesDirectory" -> result.success(applicationContext.filesDir.absolutePath)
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
