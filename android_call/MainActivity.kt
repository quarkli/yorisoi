package io.github.quarkli.yorisoi

import android.Manifest
import android.app.Activity
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var callBackground: CallBackground? = null
    private var updateChannel: MethodChannel? = null
    private var portalChannel: MethodChannel? = null
    private val incomingCallWake by lazy { IncomingCallWake.get(this) }
    private var incomingCallChannel: MethodChannel? = null

    override fun provideFlutterEngine(context: Context): FlutterEngine? =
        CompanionStandbyService.retainedEngine

    override fun shouldDestroyEngineWithHost(): Boolean =
        CompanionStandbyService.retainedEngine !== flutterEngine

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        intent?.let(incomingCallWake::acceptIntent)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        CompanionStandbyService.attachedEngine = flutterEngine
        incomingCallWake.attach(this)
        callBackground = CallBackground(flutterEngine.dartExecutor.binaryMessenger)
        portalChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "yorisoi/portal").apply {
            setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "resumeStandby" -> {
                            if (CompanionStandbyService.enabled(this@MainActivity)) {
                                CompanionStandbyService.start(this@MainActivity, flutterEngine)
                            }
                            result.success(standbyStatus())
                        }
                        "setStandby" -> {
                            CompanionStandbyService.setEnabled(
                                this@MainActivity, flutterEngine, call.arguments == true,
                            )
                            result.success(standbyStatus())
                        }
                        "setAutoWake" -> {
                            incomingCallWake.setAutoWakeEnabled(call.arguments == true)
                            result.success(standbyStatus())
                        }
                        "standbyPowerSettings" -> {
                            startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                            result.success(null)
                        }
                        "apps" -> result.success(portalApps())
                        "launch" -> {
                            val packageToOpen = call.arguments as? String
                            val intent = packageToOpen?.takeUnless { it == packageName }
                                ?.let(packageManager::getLaunchIntentForPackage)
                            intent?.let { startActivity(it) }
                            result.success(intent != null)
                        }
                        "homeSettings" -> {
                            setHomeEntryEnabled(true)
                            startActivity(Intent(Settings.ACTION_HOME_SETTINGS))
                            result.success(null)
                        }
                        "disableHome" -> {
                            @Suppress("DEPRECATION")
                            val defaultHome = packageManager.resolveActivity(
                                Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME),
                                PackageManager.MATCH_DEFAULT_ONLY,
                            )
                            val canDisable = defaultHome?.activityInfo?.packageName != packageName
                            if (canDisable) setHomeEntryEnabled(false)
                            result.success(canDisable)
                        }
                        else -> result.notImplemented()
                    }
                } catch (_: Exception) {
                    result.error("portal", "Unable to complete the Android home operation", null)
                }
            }
        }
        configureIncomingCalls(flutterEngine, this)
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

    private fun configureIncomingCalls(engine: FlutterEngine, activity: Activity?) {
        val wake = incomingCallWake
        incomingCallChannel = MethodChannel(engine.dartExecutor.binaryMessenger, "yorisoi/incoming-call").apply {
            setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "notify" -> result.success(wake.notifyIncoming((call.arguments as? Number)?.toLong() ?: 0L))
                        "dismissNotification" -> {
                            wake.dismissNotification()
                            result.success(null)
                        }
                        "end" -> {
                            wake.end()
                            result.success(null)
                        }
                        "permissions" -> {
                            if (activity == null) result.notImplemented()
                            else {
                                wake.configurePermissions(activity)
                                result.success(null)
                            }
                        }
                        else -> result.notImplemented()
                    }
                } catch (_: Exception) {
                    result.error("incoming_call", "Unable to show the incoming call", null)
                }
            }
        }
    }

    private fun standbyStatus(): Map<String, Boolean> = mapOf(
        "enabled" to CompanionStandbyService.enabled(this),
        "autoWake" to incomingCallWake.autoWakeEnabled(),
        "batteryExempt" to (getSystemService(PowerManager::class.java)?.isIgnoringBatteryOptimizations(packageName) == true),
    )

    @Suppress("DEPRECATION")
    private fun portalApps(): List<Map<String, String>> {
        val launcherIntent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        return packageManager.queryIntentActivities(launcherIntent, 0)
            .filter { it.activityInfo.packageName != packageName }
            .distinctBy { it.activityInfo.packageName }
            .map { app ->
                val name = app.activityInfo.packageName
                val label = app.loadLabel(packageManager).toString().ifBlank { name }
                mapOf("packageName" to name, "label" to label)
            }
            .sortedWith(compareBy(String.CASE_INSENSITIVE_ORDER) { it.getValue("label") })
    }

    private fun setHomeEntryEnabled(enabled: Boolean) {
        val state = if (enabled) PackageManager.COMPONENT_ENABLED_STATE_ENABLED
            else PackageManager.COMPONENT_ENABLED_STATE_DISABLED
        packageManager.setComponentEnabledSetting(
            ComponentName(packageName, "$packageName.PortalHome"),
            state,
            PackageManager.DONT_KILL_APP,
        )
    }

    override fun onNewIntent(intent: Intent) {
        incomingCallWake.acceptIntent(intent)
        super.onNewIntent(intent)
        if (intent.action == Intent.ACTION_MAIN && intent.hasCategory(Intent.CATEGORY_HOME)) {
            portalChannel?.invokeMethod("home", null)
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
        val retained = CompanionStandbyService.retainedEngine === flutterEngine
        if (CompanionStandbyService.attachedEngine === flutterEngine) {
            CompanionStandbyService.attachedEngine = null
        }
        incomingCallWake.detach(this)
        if (retained) configureIncomingCalls(flutterEngine, null)
        else {
            incomingCallChannel?.setMethodCallHandler(null)
            incomingCallWake.end()
        }
        incomingCallChannel = null
        portalChannel?.setMethodCallHandler(null)
        portalChannel = null
        if (retained) {
            updateChannel?.setMethodCallHandler { call, result ->
                if (call.method == "callActive") {
                    AppUpdates.callActive = call.argument<Boolean>("value") == true
                    result.success(null)
                } else result.notImplemented()
            }
        } else {
            updateChannel?.setMethodCallHandler(null)
            AppUpdates.callActive = false
        }
        updateChannel = null
        callBackground?.close()
        callBackground = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
