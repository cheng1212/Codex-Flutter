package com.codexflutter.app

import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val browserChannel = "codex_flutter/browser"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, browserChannel)
            .setMethodCallHandler { call, result ->
                if (call.method != "openUrl") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val raw = call.argument<String>("url")?.trim().orEmpty()
                val uri = try {
                    Uri.parse(raw)
                } catch (_: Exception) {
                    null
                }
                if (raw.isEmpty() || uri == null || uri.scheme.isNullOrEmpty()) {
                    result.error("bad_url", "invalid url", null)
                    return@setMethodCallHandler
                }
                val view = Intent(Intent.ACTION_VIEW, uri).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                // 优先 Chrome:显式指定包名;未安装(ActivityNotFoundException)再回退默认浏览器/选择器
                try {
                    startActivity(Intent(view).setPackage("com.android.chrome"))
                    result.success(true)
                    return@setMethodCallHandler
                } catch (_: ActivityNotFoundException) {
                    // Chrome 没装,走下面的默认浏览器
                }
                try {
                    startActivity(view)
                    result.success(true)
                } catch (e: ActivityNotFoundException) {
                    result.error("no_browser", e.message, null)
                }
            }
    }
}
