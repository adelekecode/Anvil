package dev.anvil.anvil

import android.content.Intent
import dev.anvil.AnvilAlerts
import dev.anvil.AnvilPlatform
import dev.anvil.ChatMedia
import dev.anvil.PermissionQueue
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {

    private val permissionQueue = PermissionQueue(this)
    private var anvilPlatform: AnvilPlatform? = null
    private var alerts: AnvilAlerts? = null
    private var chatMedia: ChatMedia? = null
    private var channel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        alerts = AnvilAlerts(this, permissionQueue).apply {
            connect(flutterEngine.dartExecutor.binaryMessenger)
        }
        chatMedia = ChatMedia(this, permissionQueue).apply {
            connect(flutterEngine.dartExecutor.binaryMessenger)
        }
        val platform = AnvilPlatform(this, permissionQueue)
        anvilPlatform = platform
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "attach" -> {
                        val session = call.argument<Number>("session")?.toLong()
                        if (session == null || session == 0L) {
                            result.error("invalid_session", "Missing native session pointer", null)
                        } else {
                            if (platform.attach(session)) {
                                result.success(null)
                            } else {
                                result.error("attach_failed", "Native platform attachment failed", null)
                            }
                        }
                    }
                    "detach" -> {
                        platform.detach()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        channel?.setMethodCallHandler(null)
        channel = null
        alerts?.disconnect()
        alerts = null
        chatMedia?.disconnect()
        chatMedia = null
        anvilPlatform?.detach()
        anvilPlatform = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onStart() {
        super.onStart()
        anvilPlatform?.onForeground()
        alerts?.onStart()
    }

    override fun onResume() {
        super.onResume()
        alerts?.onResume()
    }

    override fun onStop() {
        anvilPlatform?.onBackground()
        alerts?.onStop()
        super.onStop()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        alerts?.onIntent(intent)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        permissionQueue.onResult(requestCode)
        anvilPlatform?.onRequestPermissionsResult(requestCode, grantResults)
        chatMedia?.onRequestPermissionsResult(requestCode, grantResults)
    }

    private companion object {
        const val CHANNEL = "dev.anvil/platform"
    }
}
