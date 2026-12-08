package io.github.quarkli.yorisoi

import android.Manifest
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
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

    private val idleHandler = Handler(Looper.getMainLooper())
    private var onCompanionHome = false
    private var activityResumed = false
    private val allowIdleHomeUpdate = Runnable {
        if (onCompanionHome && activityResumed && hasWindowFocus() && isDefaultHome()) {
            AppUpdates.idleHomeAllowsInstall = true
            AppUpdates.considerIdleUpdate(this)
        }
    }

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
                        "wakeReadiness" -> result.success(standbyStatus())
                        "relayOnline" -> {
                            CompanionStandbyService.setRelayStatus(applicationContext, call.arguments == true)
                            result.success(null)
                        }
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
                            val canDisable = !isDefaultHome()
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
        incomingCallWake.bind(flutterEngine)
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
                        "companionHome" -> {
                            val eligible = call.arguments == true
                            if (eligible != onCompanionHome) {
                                onCompanionHome = eligible
                                resetIdleHomeTimer()
                            }
                            result.success(null)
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

    private fun standbyStatus(): Map<String, Boolean> = mapOf(
        "enabled" to CompanionStandbyService.enabled(this),
        "autoWake" to incomingCallWake.autoWakeEnabled(),
        "notificationsAllowed" to incomingCallWake.notificationsAllowed(),
        "fullScreenAllowed" to incomingCallWake.fullScreenAllowed(),
        "channelAllowsFullScreen" to incomingCallWake.channelAllowsFullScreen(),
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

    @Suppress("DEPRECATION")
    private fun isDefaultHome(): Boolean {
        val intent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME)
        val resolved = packageManager.resolveActivity(intent, PackageManager.MATCH_DEFAULT_ONLY)
        return resolved?.activityInfo?.packageName == packageName
    }

    private fun resetIdleHomeTimer() {
        AppUpdates.idleHomeAllowsInstall = false
        idleHandler.removeCallbacks(allowIdleHomeUpdate)
        if (onCompanionHome && activityResumed && hasWindowFocus()) {
            idleHandler.postDelayed(allowIdleHomeUpdate, 5 * 60 * 1000L)
        }
    }

    override fun onResume() {
        super.onResume()
        activityResumed = true
        resetIdleHomeTimer()
    }

    override fun onPause() {
        activityResumed = false
        resetIdleHomeTimer()
        super.onPause()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) incomingCallWake.onWindowFocused()
        resetIdleHomeTimer()
    }

    override fun onUserInteraction() {
        super.onUserInteraction()
        resetIdleHomeTimer()
    }

    override fun onStart() {
        AppUpdates.appVisible = true
        super.onStart()
        AppUpdates.schedule(this)
        AppUpdates.checkIfDue(this)
    }

    override fun onStop() {
        AppUpdates.appVisible = false
        super.onStop()
        AppUpdates.considerIdleUpdate(this)
    }

    private fun allowUpdateNotifications() {
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 4131)
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        onCompanionHome = false
        resetIdleHomeTimer()
        val retained = CompanionStandbyService.retainedEngine === flutterEngine
        if (CompanionStandbyService.attachedEngine === flutterEngine) {
            CompanionStandbyService.attachedEngine = null
        }
        incomingCallWake.detach(this)
        if (retained) CompanionStandbyService.bindBackgroundChannels(applicationContext, flutterEngine)
        else {
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "yorisoi/incoming-call")
                .setMethodCallHandler(null)
            incomingCallWake.end()
            portalChannel?.setMethodCallHandler(null)
        }
        portalChannel = null
        if (!retained) {
            updateChannel?.setMethodCallHandler(null)
            AppUpdates.callActive = false
        }
        updateChannel = null
        callBackground?.close()
        callBackground = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
