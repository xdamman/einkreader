package com.xdamman.einkreader

import android.content.Intent
import android.view.KeyEvent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    // Delivers text shared to the app ("Share → einkreader") to Dart. A cold
    // start is pulled by Dart via getInitialSharedText; a share into the
    // already-running app (onNewIntent, launchMode=singleTop) is pushed.
    private var channel: MethodChannel? = null

    // While a paged article asks for them, volume up/down turn pages instead
    // of changing the volume.
    private var pageKeysEnabled = false
    private var keyChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        channel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, "einkreader/share"
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "getInitialSharedText" -> {
                        result.success(sharedTextFrom(intent))
                        // Consume it so recents relaunches don't re-share.
                        intent?.removeExtra(Intent.EXTRA_TEXT)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        keyChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, "einkreader/keys"
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "setEnabled" -> {
                        pageKeysEnabled = call.arguments as? Boolean ?: false
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    // Volume keys do not reliably reach Flutter on Android (flutter#71144).
    // While a paged article asks for them, consume them here and hand them to
    // Dart; otherwise let the system control the volume as usual.
    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        val volume = event.keyCode == KeyEvent.KEYCODE_VOLUME_DOWN ||
            event.keyCode == KeyEvent.KEYCODE_VOLUME_UP
        if (pageKeysEnabled && volume) {
            if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) {
                keyChannel?.invokeMethod(
                    "page",
                    if (event.keyCode == KeyEvent.KEYCODE_VOLUME_DOWN) "next" else "prev"
                )
            }
            return true
        }
        return super.dispatchKeyEvent(event)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        val text = sharedTextFrom(intent) ?: return
        channel?.invokeMethod("sharedText", text)
    }

    private fun sharedTextFrom(intent: Intent?): String? {
        if (intent?.action != Intent.ACTION_SEND) return null
        if (intent.type?.startsWith("text/") != true) return null
        return intent.getStringExtra(Intent.EXTRA_TEXT)
    }
}
