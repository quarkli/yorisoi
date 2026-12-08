package io.github.quarkli.yorisoi

import android.Manifest
import android.app.Activity
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.net.Uri
import android.os.Build
import android.os.BatteryManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.provider.MediaStore
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private var callBackground: CallBackground? = null
    private var updateChannel: MethodChannel? = null
    private var portalChannel: MethodChannel? = null
    private val incomingCallWake by lazy { IncomingCallWake.get(this) }

    private val slideshowPreferences by lazy {
        getSharedPreferences("companion_slideshow", Context.MODE_PRIVATE)
    }
    private var photoPickResult: MethodChannel.Result? = null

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
                        "slideshowSettings" -> result.success(slideshowSettings())
                        "setSlideshowSettings" -> {
                            saveSlideshowSettings(call.arguments as Map<*, *>)
                            result.success(slideshowSettings())
                        }
                        "slideshowDocked" -> result.success(isSlideshowDocked())
                        "pickSlideshowPhotos" -> pickSlideshowPhotos(result)
                        "clearSlideshowPhotos" -> {
                            check(photoPickResult == null)
                            val previous = slideshowPreferences.getString("photos", null)
                            check(slideshowPreferences.edit().remove("photos").commit())
                            previous?.let { File(slideshowDirectory(), it).deleteRecursively() }
                            result.success(slideshowSettings())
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

    private fun slideshowDirectory() = File(filesDir, "slideshow")

    private fun slideshowSettings(): Map<String, Any> {
        val photos = slideshowPreferences.getString("photos", null)
            ?.let { File(slideshowDirectory(), it).listFiles().orEmpty() }.orEmpty()
        return mapOf(
            "enabled" to slideshowPreferences.getBoolean("enabled", false),
            "start" to slideshowPreferences.getInt("start", 9 * 60),
            "end" to slideshowPreferences.getInt("end", 22 * 60),
            "effect" to (slideshowPreferences.getString("effect", "fade") ?: "fade"),
            "seconds" to slideshowPreferences.getInt("seconds", 10),
            "photos" to photos.filter { it.extension == "jpg" }.sortedBy { it.name }
                .map { it.absolutePath },
            "docked" to isSlideshowDocked(),
        )
    }

    private fun saveSlideshowSettings(settings: Map<*, *>) {
        val start = (settings["start"] as Number).toInt()
        val end = (settings["end"] as Number).toInt()
        val seconds = (settings["seconds"] as Number).toInt()
        val effect = settings["effect"] as String
        require(start in 0..1439 && end in 0..1439 && seconds in 3..120)
        require(effect in setOf("fade", "slide", "zoom", "cut"))
        slideshowPreferences.edit()
            .putBoolean("enabled", settings["enabled"] == true)
            .putInt("start", start).putInt("end", end)
            .putInt("seconds", seconds).putString("effect", effect).apply()
    }

    @Suppress("DEPRECATION")
    private fun isSlideshowDocked(): Boolean {
        val dockEvent = registerReceiver(null, IntentFilter(Intent.ACTION_DOCK_EVENT))
        val state = dockEvent?.getIntExtra(Intent.EXTRA_DOCK_STATE, Intent.EXTRA_DOCK_STATE_UNDOCKED)
        if (state != null && state != Intent.EXTRA_DOCK_STATE_UNDOCKED) return true
        val battery = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val plugged = battery?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0
        return (plugged and DOCK_POWER_SOURCE) != 0
    }

    @Suppress("DEPRECATION")
    private fun pickSlideshowPhotos(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 28) {
            result.error("slideshow", "Photo import requires Android 9 or later", null)
            return
        }
        check(photoPickResult == null)
        photoPickResult = result
        try {
            val picker = if (Build.VERSION.SDK_INT >= 33) {
                Intent(MediaStore.ACTION_PICK_IMAGES).setType("image/*").putExtra(
                    MediaStore.EXTRA_PICK_IMAGES_MAX, minOf(60, MediaStore.getPickImagesMaxLimit()),
                )
            } else {
                Intent(Intent.ACTION_OPEN_DOCUMENT).setType("image/*")
                    .addCategory(Intent.CATEGORY_OPENABLE).putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            }
            startActivityForResult(picker, SLIDESHOW_PHOTOS_REQUEST)
        } catch (error: Exception) {
            photoPickResult = null
            throw error
        }
    }

    @Deprecated("Receives results from the system photo picker")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != SLIDESHOW_PHOTOS_REQUEST) return
        val result = photoPickResult ?: return
        if (resultCode != Activity.RESULT_OK || data == null) {
            photoPickResult = null
            result.success(null)
            return
        }
        val clip = data.clipData
        val photos = if (clip == null) listOfNotNull(data.data)
            else (0 until minOf(clip.itemCount, 60)).mapNotNull { clip.getItemAt(it).uri }.distinct()
        slideshowImports.execute {
            val imported = runCatching { importSlideshowPhotos(photos) }
            runOnUiThread {
                photoPickResult = null
                imported.fold(
                    onSuccess = { result.success(it) },
                    onFailure = { result.error("slideshow", "Unable to import photos", null) },
                )
            }
        }
    }

    private fun importSlideshowPhotos(photos: List<Uri>): Map<String, Any> {
        val root = slideshowDirectory().apply { mkdirs() }
        val batch = File.createTempFile("photos-", "", root)
        check(batch.delete() && batch.mkdir())
        var saved = 0
        try {
            for (uri in photos) {
                val target = File(batch, "$saved.jpg")
                val imported = runCatching {
                    val source = ImageDecoder.createSource(contentResolver, uri)
                    val bitmap = ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
                        val (width, height) = info.size.let { it.width to it.height }
                        val scale = minOf(1.0, 1800.0 / maxOf(width, height))
                        decoder.setTargetSize(maxOf(1, (width * scale).toInt()), maxOf(1, (height * scale).toInt()))
                        decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                    }
                    try {
                        target.outputStream().use { check(bitmap.compress(Bitmap.CompressFormat.JPEG, 85, it)) }
                    } finally {
                        bitmap.recycle()
                    }
                }
                if (imported.isSuccess) saved++ else target.delete()
            }
            check(saved > 0)
            val previous = slideshowPreferences.getString("photos", null)
            check(slideshowPreferences.edit().putString("photos", batch.name).commit())
            previous?.let { File(root, it).deleteRecursively() }
            return mapOf("saved" to saved, "selected" to photos.size)
        } finally {
            if (slideshowPreferences.getString("photos", null) != batch.name) batch.deleteRecursively()
        }
    }

    private companion object {
        const val SLIDESHOW_PHOTOS_REQUEST = 4133
        const val DOCK_POWER_SOURCE = 8 // BatteryManager.BATTERY_PLUGGED_DOCK
        val slideshowImports = Executors.newSingleThreadExecutor()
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
