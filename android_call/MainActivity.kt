package io.github.quarkli.yorisoi

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var callBackground: CallBackground? = null
    private var updateChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        callBackground = CallBackground(flutterEngine.dartExecutor.binaryMessenger)
        updateChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "yorisoi/update").apply {
            setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "status" -> result.success(AppUpdates.status(this@MainActivity))
                        "automatic" -> {
                            val enabled = call.argument<Boolean>("enabled") == true
                            AppUpdates.setAutomatic(this@MainActivity, enabled)
                            if (enabled) allowUpdateNotifications()
                            result.success(null)
                        }
                        "check" -> {
                            val stage = AppUpdates.status(this@MainActivity)["stage"]
                            if (stage == "idle" || stage == "current" || stage == "error" || stage == "rejected") {
                                AppUpdates.setStatus(this@MainActivity, "checking")
                            }
                            AppUpdates.enqueue(this@MainActivity, "check")
                            result.success(null)
                        }
                        "install" -> {
                            AppUpdates.enqueue(this@MainActivity, "install")
                            allowUpdateNotifications()
                            result.success(null)
                        }
                        "permission" -> {
                            if (Build.VERSION.SDK_INT >= 26 && !AppUpdates.canInstall(this@MainActivity)) {
                                startActivity(Intent(
                                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                    Uri.parse("package:$packageName"),
                                ))
                            }
                            result.success(null)
                        }
                        "confirm" -> {
                            val intent = AppUpdates.takeConfirmation()
                            if (intent != null && !AppUpdates.callActive) startActivity(intent)
                            result.success(intent != null)
                        }
                        "callActive" -> {
                            AppUpdates.callActive = call.argument<Boolean>("value") == true
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (_: Exception) {
                    result.error("update", "Unable to complete update operation", null)
                }
            }
        }
    }

    override fun onStart() {
        AppUpdates.appVisible = true
        super.onStart()
        AppUpdates.schedule(this)
    }

    override fun onStop() {
        AppUpdates.appVisible = false
        super.onStop()
        AppUpdates.retryWhenBackgrounded(this)
    }

    private fun allowUpdateNotifications() {
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 4131)
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        updateChannel?.setMethodCallHandler(null)
        updateChannel = null
        AppUpdates.callActive = false
        callBackground?.close()
        callBackground = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
