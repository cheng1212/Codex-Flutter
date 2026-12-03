package com.codexflutter.app

import android.content.ActivityNotFoundException
import android.net.Uri
import androidx.browser.customtabs.CustomTabsIntent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.net.URI
import java.net.URISyntaxException

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.codexflutter.app/zcode_remote"
        ).setMethodCallHandler { call, result ->
            if (call.method != "open") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val raw = call.arguments as? String
            if (raw == null || !isOfficialZCodeUrl(raw)) {
                result.error("invalid_zcode_link", "Invalid official ZCode Remote URL", null)
                return@setMethodCallHandler
            }
            try {
                CustomTabsIntent.Builder()
                    .setShowTitle(true)
                    .build()
                    .launchUrl(this, Uri.parse(raw))
                result.success(null)
            } catch (_: ActivityNotFoundException) {
                result.error("no_browser", "No browser is available", null)
            } catch (_: SecurityException) {
                result.error("browser_unavailable", "Browser could not be opened", null)
            }
        }
    }

    private fun isOfficialZCodeUrl(raw: String): Boolean {
        if (raw.isEmpty() || raw.length > 4096) return false
        val uri = try {
            URI(raw)
        } catch (_: URISyntaxException) {
            return false
        }
        val host = uri.rawAuthority
        return uri.scheme == "https" &&
            (host.equals("zcode.z.ai", ignoreCase = true) ||
                host.equals("zcode.z.ai:443", ignoreCase = true)) &&
            uri.rawPath == "/remote/v4" &&
            uri.rawQuery != null &&
            uri.rawFragment == null
    }
}
