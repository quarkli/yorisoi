package io.github.quarkli.yorisoi

import android.Manifest
import android.app.Activity
import android.app.AlarmManager
import android.app.AlertDialog
import android.app.AppOpsManager
import android.app.NotificationManager
import android.app.PictureInPictureParams
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.content.pm.LauncherApps
import android.os.Process
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.Drawable
import android.icu.util.Calendar
import android.icu.util.ChineseCalendar
import android.graphics.ImageDecoder
import android.net.Uri
import android.media.AudioManager
import android.os.Build
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.os.Bundle
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.speech.ModelDownloadListener
import android.speech.RecognitionListener
import android.speech.RecognitionSupport
import android.speech.RecognitionSupportCallback
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import java.util.Locale
import android.provider.MediaStore
import android.util.Rational
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private var callBackground: CallBackground? = null
    private var updateChannel: MethodChannel? = null
    private var updateStatusPending = false
    private var portalChannel: MethodChannel? = null
    private var familyChannel: MethodChannel? = null
    private var callPipEnabled = false
    private var featurePermissionRequest: MethodChannel.Result? = null
    private var fingerprintRequest: CancellationSignal? = null
    private val incomingCallWake by lazy { IncomingCallWake.get(this) }

    private val slideshowPreferences by lazy {
        getSharedPreferences("companion_slideshow", Context.MODE_PRIVATE)
    }
    private var slideshowWake: SlideshowWake? = null
    private var photoPickResult: MethodChannel.Result? = null

    private val idleHandler = Handler(Looper.getMainLooper())
    private var onCompanionHome = false
    private var activityResumed = false
    private var launcherRecovery: AlertDialog? = null
    private var reportedLauncherReady = false
    private var offeredLauncherRecovery = false
    private var launcherRetryAt: Long? = null
    private val checkLauncherStartup = object : Runnable {
        override fun run() {
            if (!activityResumed || isFinishing || isDestroyed || !isDefaultHome()) return
            if (!CompanionGuardService.launcherHealthy() && !AppUpdates.callActive) {
                val now = android.os.SystemClock.elapsedRealtime()
                val retryAt = launcherRetryAt
                if (retryAt == null) {
                    launcherRetryAt = now
                    AppUpdates.recordRecovery(this@MainActivity, "launcher_reload_requested")
                    flutterEngine?.dartExecutor?.binaryMessenger?.let { messenger ->
                        MethodChannel(messenger, "yorisoi/launcher-recovery")
                            .invokeMethod("reload", null)
                    }
                } else if (!offeredLauncherRecovery && now - retryAt >= 20_000L) {
                    offeredLauncherRecovery = true
                    showLauncherRecovery()
                }
            }
            idleHandler.postDelayed(this, 5_000L)
        }
    }

    private fun showLauncherRecovery() {
        AppUpdates.recordRecovery(this, "launcher_recovery")
        launcherRecovery = AlertDialog.Builder(this)
            .setTitle("我在尚未就緒")
            .setMessage("我在暫時無法開啟。若畫面仍未恢復，請聯絡家人。")
            .setPositiveButton("關閉", null)
            .show()
    }
    private val allowIdleHomeUpdate = Runnable {
        if (onCompanionHome && activityResumed && hasWindowFocus() && isDefaultHome()) {
            AppUpdates.idleHomeAllowsInstall = true
            AppUpdates.considerIdleUpdate(this)
        }
    }

    override fun provideFlutterEngine(context: Context): FlutterEngine? =
        CompanionStandbyService.retainedEngine ?: FamilyPresenceService.retainedEngine

    override fun shouldDestroyEngineWithHost(): Boolean =
        CompanionStandbyService.retainedEngine !== flutterEngine &&
            FamilyPresenceService.retainedEngine !== flutterEngine

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        intent?.let(incomingCallWake::acceptIntent)
        slideshowWake = SlideshowWake(
            this, ::isDefaultHome,
            { docked ->
                portalChannel?.invokeMethod("slideshowDockChanged", docked)
            },
            { show, turnOn ->
                if (show || (!incomingCallWake.ownsWakeWindow() && !callHoldsWindow)) setSlideshowWindow(show, turnOn)
            },
        )
    }

    @Suppress("DEPRECATION")
    /** A call keeps the companion over the swipe lock that the slideshow was showing it over. */
    private var callHoldsWindow = false

    /**
     * An invite that arrives while the slideshow shows over the swipe lock would
     * otherwise let the lock screen return as the call starts: the slideshow lets go
     * of the window when the home page gives way to the call, the app pauses and
     * the call ends unanswered. Keep the window for the call and dismiss the swipe lock.
     */
    private fun holdWindowForCall(active: Boolean) {
        if (!active) {
            if (callHoldsWindow) {
                callHoldsWindow = false
                if (!incomingCallWake.ownsWakeWindow()) setSlideshowWindow(false, false)
            }
            return
        }
        if (callHoldsWindow || !isDefaultHome()) return
        val keyguard = getSystemService(android.app.KeyguardManager::class.java) ?: return
        if (!keyguard.isKeyguardLocked || keyguard.isDeviceSecure) return
        callHoldsWindow = true
        setSlideshowWindow(true, true)
        if (Build.VERSION.SDK_INT >= 26) keyguard.requestDismissKeyguard(this, null)
    }

    private fun setSlideshowWindow(show: Boolean, turnOn: Boolean) {
        if (Build.VERSION.SDK_INT >= 27) {
            setShowWhenLocked(show)
            setTurnScreenOn(turnOn)
        } else {
            val showFlag = android.view.WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED
            val turnFlag = android.view.WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
            if (show) window.addFlags(showFlag) else window.clearFlags(showFlag)
            if (turnOn) window.addFlags(turnFlag) else window.clearFlags(turnFlag)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "yorisoi/permissions")
            .setMethodCallHandler { call, result ->
                val names = call.arguments as? List<*> ?: emptyList<Any>()
                val missing = names.filterIsInstance<String>().filterNot(::featurePermissionAllowed)
                when (call.method) {
                    "missing" -> result.success(missing)
                    "open" -> openFeaturePermissions(missing, result)
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "yorisoi/reset")
            .setMethodCallHandler { call, result ->
                if (call.method != "clearAppData") {
                    result.notImplemented()
                } else if (AppUpdates.callActive) {
                    result.success(false)
                } else {
                    val cleared = runCatching {
                        getSystemService(android.app.ActivityManager::class.java)
                            ?.clearApplicationUserData() == true
                    }.getOrDefault(false)
                    result.success(cleared)
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "yorisoi/local_voice")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "check" -> checkLocalVoice(result)
                    "download" -> downloadLocalVoice(result)
                    "listen" -> listenLocally(call.argument<Boolean>("test") == true, result)
                    "speak" -> {
                        val text = call.argument<String>("text")
                        if (text.isNullOrBlank()) result.error("speech_output", null, null)
                        else speakLocally(text, call.argument<Boolean>("test") == true, result)
                    }
                    "stop" -> {
                        stopLocalVoice()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        CompanionStandbyService.attachedEngine = flutterEngine
        FamilyPresenceService.attachedEngine = flutterEngine
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "yorisoi/voice_organizer")
            .setMethodCallHandler { call, result ->
                try {
                    VoiceOrganizer.handle(this, call, result)
                } catch (_: RuntimeException) {
                    result.error("voice_organizer", "Unable to complete the requested action", null)
                }
            }
        incomingCallWake.attach(this)
        callBackground = CallBackground(flutterEngine.dartExecutor.binaryMessenger)
        portalChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "yorisoi/portal").apply {
            setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "wakeReadiness" -> result.success(standbyStatus())
                        "takeRecoveryNotice" -> result.success(UpdateRescue.takeNotice(applicationContext))
                        "relayOnline" -> {
                            CompanionStandbyService.reportRelay(applicationContext, call.arguments)
                            result.success(null)
                        }
                        "resumeStandby" -> {
                            FamilyPresenceService.disable(applicationContext)
                            CompanionStandbyService.resume(this@MainActivity, flutterEngine)
                            result.success(standbyStatus())
                        }
                        "leaveCompanionRole" -> {
                            CompanionStandbyService.leaveCompanionRole(this@MainActivity)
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
                        "setAutoReturn" -> {
                            incomingCallWake.setAutoReturnEnabled(call.arguments == true)
                            result.success(standbyStatus())
                        }
                        "standbyPowerSettings" -> {
                            startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                            result.success(null)
                        }
                        "assistDismissSwipe" -> {
                            val keyguard = getSystemService(android.app.KeyguardManager::class.java)
                            if (Build.VERSION.SDK_INT >= 26 && keyguard?.isKeyguardLocked == true &&
                                !keyguard.isDeviceSecure) {
                                keyguard.requestDismissKeyguard(this@MainActivity, null)
                            }
                            result.success(null)
                        }
                        "lunarDate" -> result.success(lunarDate())
                        "openWeatherSource" -> {
                            val source = Intent(Intent.ACTION_VIEW, Uri.parse(
                                "https://open-meteo.com/en/docs#licence",
                            ))
                            source.resolveActivity(packageManager)?.packageName?.let {
                                CompanionGuardService.allowPortalActivity(it)
                            }
                            startActivity(source)
                            result.success(null)
                        }
                        "launcherHealthy" -> {
                            if ((activityResumed || reportedLauncherReady) && isDefaultHome()) {
                                CompanionGuardService.reportLauncherHealthy()
                            }
                            if (activityResumed && isDefaultHome()) {
                                offeredLauncherRecovery = false
                                launcherRetryAt = null
                                launcherRecovery?.dismiss()
                                launcherRecovery = null
                                if (!reportedLauncherReady) {
                                    reportedLauncherReady = true
                                    AppUpdates.recordRecovery(this@MainActivity, "launcher_ready")
                                }
                            }
                            result.success(null)
                        }
                        "recoveryTrace" -> result.success(listOf(
                            AppUpdates.recoveryTrace(this@MainActivity),
                            CompanionRecoveryService.trace(this@MainActivity),
                        ).filter { it.isNotBlank() }.joinToString("\n\n"))
                        "diagnosticSnapshot" -> AppUpdates.readDiagnosticSnapshot(applicationContext,
                            call.argument<Number>("afterAnr")?.toLong(), result)
                        "slideshowSettings" -> result.success(slideshowSettings())
                        "setSlideshowSettings" -> {
                            saveSlideshowSettings(call.arguments as Map<*, *>)
                            slideshowWake?.settingsChanged()
                            result.success(slideshowSettings())
                        }
                        "slideshowReady" -> result.success(slideshowWake?.ready() == true)
                        "slideshowPlaying" -> {
                            slideshowWake?.setPlaying(call.arguments == true)
                            result.success(null)
                        }
                        "slideshowInteraction" -> {
                            slideshowWake?.interacted()
                            result.success(null)
                        }
                        "slideshowAlarmSettings" -> {
                            if (Build.VERSION.SDK_INT >= 31) {
                                startActivity(Intent(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM,
                                    Uri.parse("package:$packageName")))
                            }
                            result.success(null)
                        }
                        "pickSlideshowPhotos" -> pickSlideshowPhotos(result)
                        "clearSlideshowPhotos" -> {
                            check(photoPickResult == null)
                            val previous = slideshowPreferences.getString("photos", null)
                            check(slideshowPreferences.edit().remove("photos").commit())
                            previous?.let { File(slideshowDirectory(), it).deleteRecursively() }
                            slideshowWake?.settingsChanged()
                            result.success(slideshowSettings())
                        }
                        "apps" -> result.success(portalApps())
                        "launch" -> {
                            result.success(launchPortalApp(call.arguments as? String))
                        }
                        "careModeStatus" -> result.success(CompanionGuardService.status(this@MainActivity))
                        "careModeEnable" -> result.success(CompanionGuardService.enable(this@MainActivity))
                        "careModeWifiKeeper" -> {
                            WifiKeeper.setEnabled(this@MainActivity, call.arguments == true)
                            result.success(null)
                        }
                        "careModeWifiNow" -> CompanionGuardService.fixWifiNow(this@MainActivity) {
                            result.success(it)
                        }
                        "maintenanceStatus" -> result.success(
                            WifiKeeper.summary(this@MainActivity) + DailyRestart.summary(this@MainActivity) +
                                mapOf("wifiKeeper" to WifiKeeper.enabled(this@MainActivity),
                                    "stopApps" to CompanionGuardService.stopsApps(this@MainActivity))
                        )
                        "careModeStopApps" -> {
                            CompanionGuardService.setStopsApps(this@MainActivity, call.arguments == true)
                            result.success(null)
                        }
                        "careModeDailyRestart" -> {
                            DailyRestart.setEnabled(this@MainActivity, call.arguments == true)
                            result.success(null)
                        }
                        "careModeRestartNow" -> CompanionGuardService.restartNow(this@MainActivity) {
                            result.success(it)
                        }
                        "careModeMaintenance" -> {
                            CompanionGuardService.maintenance(call.arguments == true)
                            result.success(null)
                        }
                        "careModeAccessibility" -> {
                            startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                            result.success(null)
                        }
                        "careModeAppInfo" -> {
                            startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                                Uri.parse("package:$packageName")))
                            result.success(null)
                        }
                        "careModeExit" -> {
                            CompanionGuardService.exit(this@MainActivity)
                            if (call.arguments == true) startActivity(Intent(Settings.ACTION_HOME_SETTINGS))
                            result.success(null)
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
        familyChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, FamilyPresenceService.FAMILY_CHANNEL).apply {
            setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "callPip" -> {
                            setCallPip(call.arguments == true)
                            result.success(null)
                        }
                        "dismissCallPip" -> {
                            if (Build.VERSION.SDK_INT >= 26 &&
                                !callPipEnabled && isInPictureInPictureMode) finish()
                            result.success(null)
                        }
                        "callReleaseStage" -> {
                            (call.arguments as? String)?.let {
                                AppUpdates.recordFamilyCallStage(applicationContext, it)
                            }
                            result.success(null)
                        }
                        "familyPresence" -> {
                            if (CompanionStandbyService.enabled(applicationContext)) {
                                CompanionStandbyService.leaveCompanionRole(applicationContext)
                            }
                            FamilyPresenceService.attach(this@MainActivity, flutterEngine)
                            result.success(null)
                        }
                        "familyBatteryExempt" -> result.success(FamilyPresenceService.batteryExempt(this@MainActivity))
                        "familyPowerSettings" -> {
                            startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                            result.success(null)
                        }
                        "familyHelpNotification", "dismissFamilyHelpNotification" ->
                            FamilyPresenceService.handleHelpMethod(applicationContext, call, result)
                        "canScheduleSosReminder" -> {
                            result.success(Build.VERSION.SDK_INT < 31 ||
                                getSystemService(AlarmManager::class.java).canScheduleExactAlarms())
                        }
                        "allowSosReminder" -> {
                            if (Build.VERSION.SDK_INT >= 31) runCatching {
                                startActivity(Intent(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM,
                                    Uri.parse("package:$packageName")))
                            }
                            result.success(null)
                        }
                        "consumeFamilyHelpNotification" -> {
                            val current = intent
                            val id = if (current?.action == FamilySosAlert.OPEN_INBOX) {
                                current.getStringExtra(FamilySosAlert.ID).also { current.action = null }
                            } else null
                            result.success(id)
                        }
                        "applicationIcon" -> result.success(encodePortalIcon(applicationInfo.loadIcon(packageManager)))
                        "shareDeviceId" -> {
                            val id = call.arguments as? String
                            if (id.isNullOrBlank()) {
                                result.error("device-id", "Missing device ID", null)
                            } else {
                                val share = Intent(Intent.ACTION_SEND).setType("text/plain")
                                    .putExtra(Intent.EXTRA_TEXT, id)
                                startActivity(Intent.createChooser(share, "分享裝置 ID"))
                                result.success(null)
                            }
                        }
                        "fingerprintAvailable" -> result.success(biometricsAvailable())
                        "biometricsAvailable" -> result.success(biometricsAvailable())
                        "biometricSettings" -> {
                            val settings = if (Build.VERSION.SDK_INT >= 30) {
                                Intent(Settings.ACTION_BIOMETRIC_ENROLL)
                                    .putExtra(Settings.EXTRA_BIOMETRIC_AUTHENTICATORS_ALLOWED,
                                        BiometricManager.Authenticators.BIOMETRIC_STRONG)
                            } else Intent(Settings.ACTION_SECURITY_SETTINGS)
                            result.success(runCatching { startActivity(settings) }.recoverCatching {
                                startActivity(Intent(Settings.ACTION_SECURITY_SETTINGS))
                            }.isSuccess)
                        }
                        "authenticateApp" -> authenticateSettings(result, appUnlock = true)
                        "familyPrivateTask" -> {
                            val protect = call.arguments == true
                            if (Build.VERSION.SDK_INT >= 33) {
                                setRecentsScreenshotEnabled(!protect)
                            } else {
                                val secure = android.view.WindowManager.LayoutParams.FLAG_SECURE
                                if (protect) window.addFlags(secure) else window.clearFlags(secure)
                            }
                            result.success(null)
                        }
                        "authenticateSettings" -> authenticateSettings(result)
                        else -> result.notImplemented()
                    }
                } catch (_: Exception) {
                    result.error("family", "Unable to complete the family operation", null)
                }
            }
        }
        RemoteAssistService.bind(this, flutterEngine.dartExecutor.binaryMessenger)
        CompanionUsage.bind(this, flutterEngine.dartExecutor.binaryMessenger)
        VoicePrint.bind(this, flutterEngine.dartExecutor.binaryMessenger)
        incomingCallWake.bind(flutterEngine)
        updateChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "yorisoi/update").apply {
            setMethodCallHandler { call, result ->
                if (AppUpdates.callActive &&
                    (call.method == "install" || call.method == "confirm" || call.method == "permission")) {
                    result.error("call_active", "End the current call or remote assistance before installing", null)
                    return@setMethodCallHandler
                }
                try {
                    when (call.method) {
                        "status" -> readUpdateStatus(result)
                        "automatic" -> {
                            val enabled = call.argument<Boolean>("enabled") == true
                            AppUpdates.setAutomatic(this@MainActivity, enabled)
                            if (enabled) allowUpdateNotifications()
                            result.success(null)
                        }
                        "check" -> {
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
                            val intent = AppUpdates.pendingConfirmation()
                            if (intent != null) startActivity(intent)
                            result.success(intent != null)
                        }
                        "companionHome" -> {
                            val eligible = call.arguments == true
                            AppUpdates.onHome = eligible
                            if (eligible != onCompanionHome) {
                                onCompanionHome = eligible
                                applySystemBars()
                                slideshowWake?.setHome(eligible)
                                resetIdleHomeTimer()
                                if (eligible) AppUpdates.considerIdleUpdate(this@MainActivity)
                            }
                            result.success(null)
                        }
                        "callActive" -> {
                            AppUpdates.callActive = call.argument<Boolean>("value") == true
                            holdWindowForCall(AppUpdates.callActive)
                            applySystemBars()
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

    private fun readUpdateStatus(result: MethodChannel.Result) {
        if (updateStatusPending) {
            result.success(null)
            return
        }
        updateStatusPending = true
        val context = applicationContext
        updateStatusReads.execute {
            val status = runCatching { AppUpdates.status(context) }
            idleHandler.post {
                updateStatusPending = false
                status.fold(result::success) {
                    result.error("update", "Unable to read update status", null)
                }
            }
        }
    }

    private fun lunarDate(): Map<String, String> {
        val calendar = ChineseCalendar()
        val months = listOf("正", "二", "三", "四", "五", "六", "七", "八", "九", "十", "冬", "臘")
        val digits = listOf("一", "二", "三", "四", "五", "六", "七", "八", "九", "十")
        val day = calendar.get(Calendar.DAY_OF_MONTH)
        val dayLabel = when (day) {
            in 1..10 -> "初${digits[day - 1]}"
            in 11..19 -> "十${digits[day - 11]}"
            20 -> "二十"
            in 21..29 -> "廿${digits[day - 21]}"
            else -> "三十"
        }
        val leap = if (calendar.get(Calendar.IS_LEAP_MONTH) == 1) "閏" else ""
        val cycleYear = calendar.get(Calendar.YEAR) - 1
        val stem = "甲乙丙丁戊己庚辛壬癸"[cycleYear % 10]
        val branch = "子丑寅卯辰巳午未申酉戌亥"[cycleYear % 12]
        return mapOf(
            "year" to "$stem${branch}年",
            "monthDay" to "$leap${months[calendar.get(Calendar.MONTH)]}月$dayLabel",
        )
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
            "exactAlarmAllowed" to (slideshowWake?.exactAllowed() == true),
            "canAutoWake" to (slideshowWake != null && isDefaultHome() &&
                getSystemService(android.app.KeyguardManager::class.java)?.isDeviceSecure == false),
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

    private fun isSlideshowDocked(): Boolean = CompanionUsage.isDocked(this)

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
            // Pickers are system activities and can use a provider hidden by package visibility.
            val pickerPackage = picker.resolveActivity(packageManager)?.packageName
            val packages = listOfNotNull(
                pickerPackage,
                "com.android.providers.media.module", "com.google.android.providers.media.module",
                "com.android.photopicker", "com.google.android.photopicker",
                "com.android.documentsui", "com.google.android.documentsui",
            )
            CompanionGuardService.allowPortalActivity(*packages.toTypedArray())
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
                    onSuccess = {
                        slideshowWake?.settingsChanged()
                        result.success(it)
                    },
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
        const val CHATGPT_PACKAGE = "com.openai.chatgpt"
        const val CHATGPT_VOICE_SHORTCUT = "builtin:chatgpt-voice"
        val slideshowImports = Executors.newSingleThreadExecutor()
        val updateStatusReads = Executors.newSingleThreadExecutor()
    }

    private fun standbyStatus(): Map<String, Boolean> = mapOf(
        "enabled" to CompanionStandbyService.enabled(this),
        "autoWake" to incomingCallWake.autoWakeEnabled(),
        "autoReturn" to incomingCallWake.autoReturnEnabled(),
        "autoReturnAvailable" to CompanionGuardService.canReturnHome(this),
        "notificationsAllowed" to incomingCallWake.notificationsAllowed(),
        "fullScreenAllowed" to incomingCallWake.fullScreenAllowed(),
        "channelAllowsFullScreen" to incomingCallWake.channelAllowsFullScreen(),
        "batteryExempt" to (getSystemService(PowerManager::class.java)?.isIgnoringBatteryOptimizations(packageName) == true),
    )

    private fun canUsePip(): Boolean {
        if (Build.VERSION.SDK_INT < 26 || !packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)) {
            return false
        }
        val ops = getSystemService(AppOpsManager::class.java) ?: return false
        @Suppress("DEPRECATION")
        return ops.checkOpNoThrow(AppOpsManager.OPSTR_PICTURE_IN_PICTURE, applicationInfo.uid, packageName) ==
            AppOpsManager.MODE_ALLOWED
    }

    private fun pipParams(autoEnter: Boolean): PictureInPictureParams {
        val params = PictureInPictureParams.Builder().setAspectRatio(Rational(16, 9))
        if (Build.VERSION.SDK_INT >= 31) params.setAutoEnterEnabled(autoEnter)
        return params.build()
    }

    private fun setCallPip(enabled: Boolean) {
        callPipEnabled = enabled && canUsePip()
        if (Build.VERSION.SDK_INT >= 26 && packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)) {
            setPictureInPictureParams(pipParams(callPipEnabled))
        }
    }

    /**
     * Keeps a family video call on screen as a small window when the user leaves.
     * Android 12's automatic entry only follows the swipe home; switching straight
     * to another app (a sideways swipe on the gesture bar) needs an explicit request.
     */
    private fun enterCallPip() {
        if (Build.VERSION.SDK_INT < 26 || !callPipEnabled || isInPictureInPictureMode ||
            isFinishing || isChangingConfigurations || !canUsePip()) return
        runCatching { enterPictureInPictureMode(pipParams(Build.VERSION.SDK_INT >= 31)) }
            .onFailure { android.util.Log.w("YorisoiCall", "Android did not open the call window", it) }
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        enterCallPip()
    }

    /**
     * Hides the status bar, navigation bar and tablet taskbar on the companion
     * home, so a stray touch at the bottom edge does not open the taskbar's apps.
     * A deliberate swipe from the edge still shows them for a few seconds.
     * Settings, calls and every other screen keep the system bars.
     */
    private fun applySystemBars() {
        if (Build.VERSION.SDK_INT < 30) return
        val controller = window.insetsController ?: return
        val hide = onCompanionHome && isDefaultHome() && !AppUpdates.callActive &&
            !isInPictureInPictureMode
        if (hide) {
            controller.systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            controller.hide(WindowInsets.Type.systemBars())
        } else {
            controller.show(WindowInsets.Type.systemBars())
        }
    }

    override fun onPictureInPictureModeChanged(inPictureInPicture: Boolean, configuration: Configuration) {
        super.onPictureInPictureModeChanged(inPictureInPicture, configuration)
        applySystemBars()
        familyChannel?.invokeMethod("pipChanged", inPictureInPicture)
    }

    @Suppress("DEPRECATION")
    private fun biometricsAvailable(): Boolean {
        if (Build.VERSION.SDK_INT < 30) return false
        val biometrics = getSystemService(BiometricManager::class.java) ?: return false
        return biometrics.canAuthenticate(BiometricManager.Authenticators.BIOMETRIC_STRONG) ==
            BiometricManager.BIOMETRIC_SUCCESS
    }

    private fun authenticateSettings(result: MethodChannel.Result, appUnlock: Boolean = false) {
        if (Build.VERSION.SDK_INT < 30 || !biometricsAvailable()) {
            result.success("password")
            return
        }
        check(fingerprintRequest == null)
        val cancellation = CancellationSignal()
        fingerprintRequest = cancellation
        fun complete(value: String) {
            if (fingerprintRequest !== cancellation) return
            fingerprintRequest = null
            result.success(value)
        }
        try {
            BiometricPrompt.Builder(this)
                .setTitle(if (appUnlock) "解鎖我在" else "解鎖我在設定")
                .setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG)
                .setNegativeButton("使用應用保護 PIN", mainExecutor) { _, _ -> complete("password") }
                .build()
                .authenticate(cancellation, mainExecutor, object : BiometricPrompt.AuthenticationCallback() {
                    override fun onAuthenticationSucceeded(authentication: BiometricPrompt.AuthenticationResult) {
                        complete("unlocked")
                    }

                    override fun onAuthenticationError(errorCode: Int, message: CharSequence) {
                        val fallback = errorCode == BiometricPrompt.BIOMETRIC_ERROR_LOCKOUT ||
                            errorCode == BiometricPrompt.BIOMETRIC_ERROR_LOCKOUT_PERMANENT ||
                            errorCode == BiometricPrompt.BIOMETRIC_ERROR_HW_UNAVAILABLE
                        complete(if (fallback) "password" else "cancelled")
                    }
                })
        } catch (error: Exception) {
            fingerprintRequest = null
            throw error
        }
    }

    private fun braveHomeShortcuts(launcher: LauncherApps) =
        if (!launcher.hasShortcutHostPermission()) emptyList()
        else launcher.getShortcuts(
            LauncherApps.ShortcutQuery()
                .setPackage(BRAVE_PACKAGE)
                .setQueryFlags(LauncherApps.ShortcutQuery.FLAG_MATCH_PINNED),
            Process.myUserHandle(),
        ).orEmpty().filter { it.isEnabled && it.isPinned }

    private fun launchPortalApp(id: String?): Boolean {
        if (id == null || id == packageName) return false
        if (id == CHATGPT_VOICE_SHORTCUT) {
            CompanionGuardService.allowShortcutApp(CHATGPT_PACKAGE)
            UsageHistory.recordLaunch(this, CHATGPT_VOICE_SHORTCUT, CHATGPT_PACKAGE)
            return launchChatGptVoice()
        }
        if (id.startsWith(BRAVE_SHORTCUT_PREFIX)) {
            val launcher = getSystemService(LauncherApps::class.java) ?: return false
            val shortcut = braveHomeShortcuts(launcher)
                .firstOrNull { it.id == id.removePrefix(BRAVE_SHORTCUT_PREFIX) } ?: return false
            CompanionGuardService.allowShortcutApp(BRAVE_PACKAGE)
            UsageHistory.recordLaunch(this, id, BRAVE_PACKAGE)
            launcher.startShortcut(shortcut, null, null)
            return true
        }
        val intent = packageManager.getLaunchIntentForPackage(id) ?: return false
        CompanionGuardService.allowShortcutApp(id)
        UsageHistory.recordLaunch(this, id, id)
        startActivity(intent)
        return true
    }

    private fun launchChatGptVoice(): Boolean {
        // Try an in-place session only when ChatGPT is the active voice service.
        val voiceService = Settings.Secure.getString(contentResolver, "voice_interaction_service")
            ?.let(ComponentName::unflattenFromString)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M &&
            voiceService?.packageName == CHATGPT_PACKAGE &&
            isLocalVoiceInteractionSupported
        ) {
            val requested = runCatching { startLocalVoiceInteraction(Bundle()) }.isSuccess
            if (requested) return true
        }

        // First ask Android to invoke the configured assistant. On a tablet where
        // ChatGPT is the digital assistant this is the closest equivalent to
        // holding the power button.
        val assist = Intent(Intent.ACTION_ASSIST).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        val resolvedAssistant = packageManager.resolveActivity(assist, PackageManager.MATCH_DEFAULT_ONLY)
        if (resolvedAssistant?.activityInfo?.packageName == CHATGPT_PACKAGE) {
            startActivity(assist)
            return true
        }

        // Some ChatGPT builds expose Voice as a launcher shortcut instead.
        val launcher = getSystemService(LauncherApps::class.java)
        if (launcher != null && launcher.hasShortcutHostPermission()) {
            val flags = LauncherApps.ShortcutQuery.FLAG_MATCH_DYNAMIC or
                LauncherApps.ShortcutQuery.FLAG_MATCH_MANIFEST or
                LauncherApps.ShortcutQuery.FLAG_MATCH_PINNED
            val shortcuts = runCatching {
                launcher.getShortcuts(
                    LauncherApps.ShortcutQuery()
                        .setPackage(CHATGPT_PACKAGE)
                        .setQueryFlags(flags),
                    Process.myUserHandle(),
                ).orEmpty()
            }.getOrDefault(emptyList())
            val voice = shortcuts.firstOrNull { shortcut ->
                val text = listOfNotNull(shortcut.id, shortcut.shortLabel, shortcut.longLabel)
                    .joinToString(" ").lowercase()
                listOf("voice", "語音", "语音").any(text::contains)
            }
            if (voice != null) {
                launcher.startShortcut(voice, null, null)
                return true
            }
        }

        val app = packageManager.getLaunchIntentForPackage(CHATGPT_PACKAGE) ?: return false
        startActivity(app)
        return true
    }

    @Suppress("DEPRECATION")
    private fun portalApps(): List<Map<String, Any>> {
        val launcherIntent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        val installed = packageManager.queryIntentActivities(launcherIntent, 0)
            .filter { it.activityInfo.packageName != packageName }
            .distinctBy { it.activityInfo.packageName }
            .map { app ->
                buildMap<String, Any> {
                    put("packageName", app.activityInfo.packageName)
                    put("label", app.loadLabel(packageManager).toString())
                    runCatching { encodePortalIcon(app.loadIcon(packageManager)) }
                        .getOrNull()?.let { put("icon", it) }
                }
            }
        val launcher = getSystemService(LauncherApps::class.java)
        val pinned = if (launcher == null) emptyList() else runCatching {
            braveHomeShortcuts(launcher).map { shortcut ->
                buildMap<String, Any> {
                    put("packageName", BRAVE_SHORTCUT_PREFIX + shortcut.id)
                    put("label", (shortcut.shortLabel ?: shortcut.id).toString())
                    runCatching {
                        launcher.getShortcutIconDrawable(shortcut, resources.displayMetrics.densityDpi)
                            ?.let(::encodePortalIcon)
                    }.getOrNull()?.let { put("icon", it) }
                }
            }
        }.getOrDefault(emptyList())
        return (installed + pinned).sortedBy { it.getValue("label").toString().lowercase() }
    }

    private fun encodePortalIcon(drawable: Drawable): ByteArray {
        val bitmap = Bitmap.createBitmap(72, 72, Bitmap.Config.ARGB_8888)
        try {
            drawable.setBounds(0, 0, bitmap.width, bitmap.height)
            drawable.draw(Canvas(bitmap))
            return ByteArrayOutputStream().use { buffer ->
                check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, buffer))
                buffer.toByteArray()
            }
        } finally {
            bitmap.recycle()
        }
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
        if (intent.action == FamilySosAlert.OPEN_INBOX) {
            setIntent(intent)
            familyChannel?.invokeMethod("openFamilyHelp", null)
        }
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

    private var leftForAnotherApp = false

    /**
     * Back on the companion home, stop what another app left playing, such as a
     * browser that keeps YouTube going in the background. Taking audio focus makes
     * media players pause; it is released again at once.
     */
    private fun pauseOtherMedia() {
        val audio = getSystemService(AudioManager::class.java) ?: return
        runCatching {
            if (Build.VERSION.SDK_INT >= 26) {
                val request = android.media.AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                    .setAudioAttributes(android.media.AudioAttributes.Builder()
                        .setUsage(android.media.AudioAttributes.USAGE_MEDIA)
                        .setContentType(android.media.AudioAttributes.CONTENT_TYPE_MUSIC)
                        .build())
                    .setOnAudioFocusChangeListener { }
                    .build()
                if (audio.requestAudioFocus(request) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
                    idleHandler.postDelayed({ audio.abandonAudioFocusRequest(request) }, 800L)
                }
            } else {
                val listener = AudioManager.OnAudioFocusChangeListener { }
                @Suppress("DEPRECATION")
                if (audio.requestAudioFocus(listener, AudioManager.STREAM_MUSIC, AudioManager.AUDIOFOCUS_GAIN) ==
                    AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
                    @Suppress("DEPRECATION")
                    idleHandler.postDelayed({ audio.abandonAudioFocus(listener) }, 800L)
                }
            }
        }.onFailure { android.util.Log.w("YorisoiHome", "Could not pause other media", it) }
    }

    override fun onResume() {
        super.onResume()
        activityResumed = true
        offeredLauncherRecovery = false
        launcherRetryAt = null
        val companionHome = isDefaultHome()
        CompanionStandbyService.launcherResumed = companionHome
        if (companionHome && leftForAnotherApp && !AppUpdates.callActive) pauseOtherMedia()
        leftForAnotherApp = false
        if (companionHome) {
            idleHandler.postDelayed(checkLauncherStartup, 20_000L)
            if (CompanionStandbyService.enabled(this)) {
                CompanionRecoveryService.start(this)
                flutterEngine?.let { engine ->
                    runCatching { CompanionStandbyService.start(this, engine) }
                }
            }
        }
        slideshowWake?.resumed()
        resetIdleHomeTimer()
        applySystemBars()
    }

    override fun onPause() {
        activityResumed = false
        CompanionStandbyService.launcherResumed = false
        idleHandler.removeCallbacks(checkLauncherStartup)
        launcherRecovery?.dismiss()
        launcherRecovery = null
        resetIdleHomeTimer()
        enterCallPip()
        super.onPause()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            // Dialogs and other windows can bring the bars back: hide them again.
            applySystemBars()
            CompanionGuardService.companionWindowFocused()
            incomingCallWake.onWindowFocused()
        }
        resetIdleHomeTimer()
    }

    override fun onUserInteraction() {
        super.onUserInteraction()
        slideshowWake?.interacted()
        UserPresence.touched()
        resetIdleHomeTimer()
    }

    override fun onStart() {
        AppUpdates.appVisible = true
        super.onStart()
        AppUpdates.schedule(this)
        AppUpdates.checkIfDue(this)
    }

    private val localVoicePreferences by lazy {
        getSharedPreferences("local_voice", Context.MODE_PRIVATE)
    }
    private var localRecognizer: SpeechRecognizer? = null
    private var localVoicePending: MethodChannel.Result? = null
    private var localRecognitionTimeout: Runnable? = null
    private var localSpeech: TextToSpeech? = null
    private var localSpeechPending: MethodChannel.Result? = null
    private var localVoiceDownload: SpeechRecognizer? = null
    private var localDownloadState: String? = null
    private var localDownloadTimeout: Runnable? = null
    private var localVoiceGeneration = 0

    private fun localVoiceVerified() = localVoicePreferences.getBoolean("verified_zh_tw", false)

    private fun setLocalVoiceVerified(verified: Boolean) {
        localVoicePreferences.edit().putBoolean("verified_zh_tw", verified).apply()
    }

    private fun localRecognitionIntent() = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
        putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
        putExtra(RecognizerIntent.EXTRA_LANGUAGE, "zh-TW")
        putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
    }

    private fun hasLocalRecognition() = Build.VERSION.SDK_INT >= 31 &&
        runCatching { SpeechRecognizer.isOnDeviceRecognitionAvailable(this) }.getOrDefault(false)

    private fun hasLocalMicPermission() =
        checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

    private fun checkLocalVoice(result: MethodChannel.Result) {
        if (!hasLocalRecognition()) {
            result.success("unavailable")
            return
        }
        val testState = if (localVoiceVerified() && hasLocalMicPermission()) "ready" else "test"
        if (Build.VERSION.SDK_INT < 33) {
            result.success(testState)
            return
        }
        val recognizer = runCatching { SpeechRecognizer.createOnDeviceSpeechRecognizer(this) }.getOrNull()
        if (recognizer == null) {
            result.success("unavailable")
            return
        }
        var finished = false
        fun finish(state: String) {
            if (finished) return
            finished = true
            runCatching { recognizer.destroy() }
            result.success(state)
        }
        fun allowsTaiwan(tags: List<String>) = tags.any { tag ->
            val locale = Locale.forLanguageTag(tag.replace('_', '-'))
            locale.language == "zh" &&
                (locale.country == "TW" || (locale.country.isEmpty() && locale.script == "Hant"))
        }
        val timeout = Runnable { finish(localDownloadState ?: testState) }
        idleHandler.postDelayed(timeout, 4_000L)
        try {
            recognizer.checkRecognitionSupport(localRecognitionIntent(), mainExecutor,
                object : RecognitionSupportCallback {
                    override fun onSupportResult(support: RecognitionSupport) {
                        if (finished) return
                        idleHandler.removeCallbacks(timeout)
                        val state = when {
                            allowsTaiwan(support.installedOnDeviceLanguages) -> testState
                            localDownloadState == "downloading" -> "downloading"
                            allowsTaiwan(support.pendingOnDeviceLanguages) -> "downloading"
                            localDownloadState == "download_failed" -> "download_failed"
                            allowsTaiwan(support.supportedOnDeviceLanguages) -> "needs_download"
                            else -> testState
                        }
                        if (state == "needs_download") setLocalVoiceVerified(false)
                        if (state == testState && allowsTaiwan(support.installedOnDeviceLanguages)) {
                            finishLocalDownload(null)
                        }
                        finish(state)
                    }
                    override fun onError(error: Int) {
                        idleHandler.removeCallbacks(timeout)
                        finish(localDownloadState ?: testState)
                    }
                })
        } catch (_: RuntimeException) {
            idleHandler.removeCallbacks(timeout)
            finish(localDownloadState ?: testState)
        }
    }

    private fun downloadLocalVoice(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 33 || !hasLocalRecognition()) {
            result.error("download_unavailable", null, null)
            return
        }
        if (localVoiceDownload != null) {
            result.success(null)
            return
        }
        try {
            val recognizer = SpeechRecognizer.createOnDeviceSpeechRecognizer(this)
            localVoiceDownload = recognizer
            localDownloadState = "downloading"
            val timeout = Runnable {
                if (localVoiceDownload === recognizer) finishLocalDownload("download_failed")
            }
            localDownloadTimeout = timeout
            idleHandler.postDelayed(timeout, 90_000L)
            if (Build.VERSION.SDK_INT >= 34) {
                recognizer.triggerModelDownload(localRecognitionIntent(), mainExecutor,
                    object : ModelDownloadListener {
                        override fun onProgress(completedPercent: Int) = Unit
                        override fun onSuccess() {
                            if (localVoiceDownload === recognizer) finishLocalDownload(null)
                        }
                        override fun onScheduled() {
                            // The next support check reports whether Android still has it queued.
                            if (localVoiceDownload === recognizer) finishLocalDownload(null)
                        }
                        override fun onError(error: Int) {
                            if (localVoiceDownload === recognizer) finishLocalDownload("download_failed")
                        }
                    })
            } else {
                recognizer.triggerModelDownload(localRecognitionIntent())
            }
            result.success(null)
        } catch (_: RuntimeException) {
            finishLocalDownload("download_failed")
            result.error("download_failed", null, null)
        }
    }

    private fun finishLocalDownload(state: String?) {
        val recognizer = localVoiceDownload
        localVoiceDownload = null
        localDownloadState = state
        localDownloadTimeout?.let { idleHandler.removeCallbacks(it) }
        localDownloadTimeout = null
        runCatching { recognizer?.destroy() }
    }

    private fun listenLocally(test: Boolean, result: MethodChannel.Result) {
        if (!test && (!localVoiceVerified() || !hasLocalMicPermission())) {
            result.error("not_ready", null, null)
            return
        }
        if (!hasLocalRecognition()) {
            result.error("unavailable", null, null)
            return
        }
        stopLocalVoice()
        localVoicePending = result
        if (!hasLocalMicPermission()) {
            requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 4132)
        } else {
            startLocalRecognition()
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>,
                                            grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == FEATURE_PERMISSION_REQUEST) {
            val pending = featurePermissionRequest
            featurePermissionRequest = null
            pending?.success(true)
            return
        }
        if (requestCode != 4132 || localVoicePending == null) return
        if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) startLocalRecognition()
        else finishLocalRecognition(null, "permission")
    }

    private fun startLocalRecognition() {
        if (Build.VERSION.SDK_INT < 31) return
        try {
            val recognizer = SpeechRecognizer.createOnDeviceSpeechRecognizer(this)
            localRecognizer = recognizer
            recognizer.setRecognitionListener(object : RecognitionListener {
                override fun onReadyForSpeech(params: Bundle?) = Unit
                override fun onBeginningOfSpeech() = Unit
                override fun onRmsChanged(rmsdB: Float) = Unit
                override fun onBufferReceived(buffer: ByteArray?) = Unit
                override fun onEndOfSpeech() = Unit
                override fun onPartialResults(partialResults: Bundle?) = Unit
                override fun onEvent(eventType: Int, params: Bundle?) = Unit
                override fun onError(error: Int) {
                    if (localRecognizer !== recognizer) return
                    val reason = when (error) {
                        SpeechRecognizer.ERROR_NO_MATCH, SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> null
                        SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> "permission"
                        SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED -> "language_unsupported"
                        SpeechRecognizer.ERROR_LANGUAGE_UNAVAILABLE -> "language_unavailable"
                        SpeechRecognizer.ERROR_RECOGNIZER_BUSY -> "busy"
                        SpeechRecognizer.ERROR_SERVER_DISCONNECTED -> "unavailable"
                        else -> "recognition"
                    }
                    if (reason == "language_unavailable" || reason == "language_unsupported" ||
                        reason == "permission") setLocalVoiceVerified(false)
                    finishLocalRecognition(null, reason)
                }
                override fun onResults(results: Bundle?) {
                    if (localRecognizer === recognizer) finishLocalRecognition(
                        results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()
                    )
                }
            })
            val timeout = Runnable {
                if (localRecognizer === recognizer) finishLocalRecognition(null)
            }
            localRecognitionTimeout = timeout
            idleHandler.postDelayed(timeout, 20_000L)
            recognizer.startListening(localRecognitionIntent())
        } catch (_: RuntimeException) {
            finishLocalRecognition(null, "unavailable")
        }
    }

    private fun finishLocalRecognition(text: String?, error: String? = null) {
        val pending = localVoicePending
        localVoicePending = null
        localRecognitionTimeout?.let { idleHandler.removeCallbacks(it) }
        localRecognitionTimeout = null
        val recognizer = localRecognizer
        localRecognizer = null
        runCatching { recognizer?.destroy() }
        if (error == null) pending?.success(text) else pending?.error(error, null, null)
    }

    private fun speakLocally(text: String, test: Boolean, result: MethodChannel.Result) {
        finishLocalSpeech("cancelled")
        val generation = localVoiceGeneration
        localSpeechPending = result
        // Post the callback so the new engine has been assigned even on synchronous init failure.
        localSpeech = TextToSpeech(this) { status ->
            idleHandler.post {
                if (generation != localVoiceGeneration) return@post
                val engine = localSpeech
                val voice = if (status == TextToSpeech.SUCCESS) engine?.voices?.filter {
                    it.locale.language == Locale.TAIWAN.language && !it.isNetworkConnectionRequired
                }?.minByOrNull { if (it.locale.country == "TW") 0 else 1 } else null
                if (engine == null || voice == null || engine.setVoice(voice) != TextToSpeech.SUCCESS) {
                    finishLocalSpeech("speech_output")
                    return@post
                }
                engine.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                    override fun onStart(utteranceId: String?) = Unit
                    override fun onDone(utteranceId: String?) {
                        idleHandler.post completion@{
                            if (generation != localVoiceGeneration) return@completion
                            if (test) setLocalVoiceVerified(true)
                            finishLocalSpeech(null)
                        }
                    }
                    @Deprecated("Deprecated in Android")
                    override fun onError(utteranceId: String?) {
                        idleHandler.post {
                            if (generation == localVoiceGeneration) finishLocalSpeech("speech_output")
                        }
                    }
                })
                engine.setSpeechRate(0.85f)
                if (engine.speak(text, TextToSpeech.QUEUE_FLUSH, null, "yorisoi-local-preview") != TextToSpeech.SUCCESS) {
                    finishLocalSpeech("speech_output")
                }
            }
        }
        idleHandler.postDelayed({
            if (generation == localVoiceGeneration) finishLocalSpeech("speech_output")
        }, 20_000L)
    }

    private fun finishLocalSpeech(error: String?) {
        localVoiceGeneration++
        val pending = localSpeechPending
        localSpeechPending = null
        val speech = localSpeech
        localSpeech = null
        runCatching { speech?.shutdown() }
        if (error == null) pending?.success(null) else pending?.error(error, null, null)
    }

    private fun stopLocalVoice() {
        finishLocalRecognition(null, "cancelled")
        finishLocalSpeech("cancelled")
    }

    override fun onDestroy() {
        stopLocalVoice()
        finishLocalDownload(null)
        slideshowWake?.destroy()
        slideshowWake = null
        super.onDestroy()
    }

    override fun onStop() {
        // Another app came to the front (the screen is still on): when the
        // companion home returns, media it left playing is paused.
        leftForAnotherApp = !isFinishing &&
            getSystemService(PowerManager::class.java)?.isInteractive == true
        slideshowWake?.stopped()
        familyChannel?.invokeMethod("callNotVisible", null)
        AppUpdates.appVisible = false
        super.onStop()
        AppUpdates.considerIdleUpdate(this)
    }

    private fun blockedFamilyChannel(): String? {
        if (Build.VERSION.SDK_INT < 26) return null
        val manager = getSystemService(NotificationManager::class.java)
        return listOf(FamilyPresenceService.HELP_CHANNEL, FamilySosAlert.CHANNEL).firstOrNull {
            manager.getNotificationChannel(it)?.importance == NotificationManager.IMPORTANCE_NONE
        }
    }

    private fun featurePermissionAllowed(name: String): Boolean = when (name) {
        "familyNotifications" -> incomingCallWake.notificationsAllowed() && blockedFamilyChannel() == null
        "camera" -> checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED
        "microphone" -> hasLocalMicPermission()
        else -> true
    }

    private fun openFeaturePermissions(missing: List<String>, result: MethodChannel.Result) {
        if (featurePermissionRequest != null) {
            result.success(false)
            return
        }
        if (missing.isEmpty()) {
            result.success(true)
            return
        }
        val preferences = getSharedPreferences("companion_standby", Context.MODE_PRIVATE)
        val requestable = missing.mapNotNull { name ->
            when (name) {
                "familyNotifications" -> if (Build.VERSION.SDK_INT >= 33 &&
                    checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
                ) Manifest.permission.POST_NOTIFICATIONS to "requested_notifications" else null
                "camera" -> Manifest.permission.CAMERA to "requested_camera"
                "microphone" -> Manifest.permission.RECORD_AUDIO to "requested_microphone"
                else -> null
            }
        }.filter { (permission, key) ->
            !preferences.getBoolean(key, false) || shouldShowRequestPermissionRationale(permission)
        }
        if (requestable.isNotEmpty()) {
            preferences.edit().apply {
                for ((_, key) in requestable) putBoolean(key, true)
            }.apply()
            featurePermissionRequest = result
            try {
                requestPermissions(requestable.map { it.first }.toTypedArray(), FEATURE_PERMISSION_REQUEST)
            } catch (_: RuntimeException) {
                featurePermissionRequest = null
                result.success(false)
            }
            return
        }
        val appDetails = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName"))
        val settings = if (Build.VERSION.SDK_INT >= 26 && "familyNotifications" in missing) {
            val blocked = if (incomingCallWake.notificationsAllowed()) blockedFamilyChannel() else null
            if (blocked == null) {
                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
            } else {
                Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
                    .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                    .putExtra(Settings.EXTRA_CHANNEL_ID, blocked)
            }
        } else appDetails
        result.success(runCatching { startActivity(settings) }
            .recoverCatching { startActivity(appDetails) }.isSuccess)
    }

    private fun allowUpdateNotifications() {
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            getSharedPreferences("companion_standby", Context.MODE_PRIVATE)
                .edit().putBoolean("requested_notifications", true).apply()
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 4131)
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "yorisoi/voice_organizer")
            .setMethodCallHandler(null)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "yorisoi/permissions")
            .setMethodCallHandler(null)
        featurePermissionRequest?.success(false)
        featurePermissionRequest = null
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "yorisoi/local_voice")
            .setMethodCallHandler(null)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "yorisoi/reset")
            .setMethodCallHandler(null)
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
        familyChannel?.setMethodCallHandler(null)
        familyChannel = null
        if (FamilyPresenceService.attachedEngine === flutterEngine) {
            FamilyPresenceService.attachedEngine = null
            if (FamilyPresenceService.retainedEngine === flutterEngine) {
                FamilyPresenceService.bindBackgroundChannel(applicationContext, flutterEngine)
            }
        }
        val pendingAuthentication = fingerprintRequest
        fingerprintRequest = null
        pendingAuthentication?.cancel()
        if (!retained) {
            updateChannel?.setMethodCallHandler(null)
            AppUpdates.callActive = false
        }
        updateChannel = null
        CompanionGuardService.clearLauncherHealth()
        callBackground?.close()
        callBackground = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}


private const val FEATURE_PERMISSION_REQUEST = 4141
private const val BRAVE_PACKAGE = "com.brave.browser"
private const val BRAVE_SHORTCUT_PREFIX = "brave-pwa:"

class PortalPinActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT < 26 || intent.action != LauncherApps.ACTION_CONFIRM_PIN_SHORTCUT) {
            finish()
            return
        }
        val launcher = getSystemService(LauncherApps::class.java)
        val request = runCatching {
            launcher?.takeIf { it.hasShortcutHostPermission() }?.getPinItemRequest(intent)
        }.getOrNull()
        if (request == null || !request.isValid ||
            request.requestType != LauncherApps.PinItemRequest.REQUEST_TYPE_SHORTCUT) {
            finish()
            return
        }
        val shortcut = request.shortcutInfo
        if (shortcut == null || shortcut.`package` != BRAVE_PACKAGE) {
            finish()
            return
        }
        AlertDialog.Builder(this)
            .setTitle("加入 Brave 主畫面應用")
            .setMessage(shortcut.shortLabel?.toString().orEmpty())
            .setNegativeButton("取消", null)
            .setPositiveButton("加入") { _, _ ->
                if (!runCatching { request.accept() }.getOrDefault(false)) {
                    android.widget.Toast.makeText(this, "無法加入應用", android.widget.Toast.LENGTH_SHORT).show()
                }
            }
            .setOnDismissListener { finish() }
            .show()
    }
}
