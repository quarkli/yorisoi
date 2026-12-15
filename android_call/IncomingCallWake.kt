package io.github.quarkli.yorisoi

import android.Manifest
import android.app.Activity
import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioManager
import android.media.ToneGenerator
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import android.text.format.DateFormat
import android.view.WindowManager
import android.view.KeyEvent
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.lang.ref.WeakReference
import java.util.UUID

/** Displays an incoming-call activity for an invitation the app has already authenticated. */
internal class IncomingCallWake private constructor(private val context: Context) {
    private val notifications = context.getSystemService(NotificationManager::class.java)
    private var host: WeakReference<Activity>? = null
    private var token: String? = null
    private var expiresAt = 0L
    private var showingOverLockScreen = false
    private var traceWindowFocus = false
    private var countdownTone: ToneGenerator? = null
    private var pauseMediaOnAccept = false

    private val preferences = context.getSharedPreferences("companion_standby", Context.MODE_PRIVATE)

    fun ownsWakeWindow(): Boolean = showingOverLockScreen

    fun autoWakeEnabled(): Boolean = preferences.getBoolean("auto_wake", false)

    fun setAutoWakeEnabled(enabled: Boolean) {
        preferences.edit().putBoolean("auto_wake", enabled).apply()
    }

    fun autoReturnEnabled(): Boolean = preferences.getBoolean("auto_return", false)

    fun setAutoReturnEnabled(enabled: Boolean) {
        preferences.edit().putBoolean("auto_return", enabled).apply()
    }

    fun notifyIncoming(expiresAt: Long, assist: Boolean = false): Boolean {
        preferences.edit().remove("last_wake_trace").apply()
        val manager = notifications ?: return false
        val remaining = expiresAt - System.currentTimeMillis()
        if (remaining <= 0 || remaining > 25_000) {
            record("收到背景來電，已超過顯示期限")
            return false
        }
        if (!notificationsAllowed()) {
            record("收到背景來電，通知權限未開啟")
            return false
        }

        pauseMediaOnAccept = false
        val intentToken = UUID.randomUUID().toString()
        token = intentToken
        this.expiresAt = expiresAt
        val target = Intent(context, MainActivity::class.java)
            .setAction(ACTION)
            .putExtra(TOKEN, intentToken)
        traceWindowFocus = false
        val open = PendingIntent.getActivity(
            context, NOTIFICATION_ID, target,
            PendingIntent.FLAG_CANCEL_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        @Suppress("DEPRECATION")
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(NotificationChannel(
                CHANNEL, "視訊來電", NotificationManager.IMPORTANCE_HIGH,
            ).apply { lockscreenVisibility = Notification.VISIBILITY_PRIVATE })
            Notification.Builder(context, CHANNEL).setTimeoutAfter(remaining)
        } else Notification.Builder(context).setPriority(Notification.PRIORITY_HIGH)

        builder.setSmallIcon(android.R.drawable.sym_call_incoming)
            .setContentTitle("我在")
            .setContentText(if (assist) "有家人請求遠端協助。" else "有家人來電，點此接聽。")
            .setCategory(Notification.CATEGORY_CALL)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setContentIntent(open)
            .setAutoCancel(true)
        val fullScreenStatus = when {
            !autoWakeEnabled() -> "應用內自動亮屏關閉"
            !fullScreenAllowed() -> "系統全螢幕通知未授權"
            !channelAllowsFullScreen() -> "視訊來電通知類別的重要程度不足"
            else -> null
        }
        if (fullScreenStatus == null) {
            val launch = PendingIntent.getActivity(
                context, NOTIFICATION_ID + 1, Intent(target).putExtra(AUTOMATIC, true),
                PendingIntent.FLAG_CANCEL_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            builder.setFullScreenIntent(launch, true)
        }
        record("收到背景來電；${screenState()}")
        manager.notify(NOTIFICATION_ID, builder.build())
        record(if (fullScreenStatus == null) "通知已發出，已附全螢幕請求"
            else "通知已發出，未附全螢幕請求（$fullScreenStatus）")
        if (autoReturnEnabled() && runCatching {
                CompanionGuardService.returnHomeForInvitation(context)
            }.getOrDefault(false)) {
            pauseMediaOnAccept = !assist
            record("已要求返回我在主畫面")
        }
        return true
    }

    private fun screenState(): String {
        val interactive = context.getSystemService(PowerManager::class.java)?.isInteractive == true
        val locked = context.getSystemService(KeyguardManager::class.java)?.isKeyguardLocked == true
        return "裝置可互動：${if (interactive) "是" else "否"}，鎖定畫面：${if (locked) "有" else "無"}"
    }

    private fun record(event: String) {
        val now = System.currentTimeMillis()
        val time = DateFormat.format("MM/dd HH:mm:ss", now)
        val previous = preferences.getString("last_wake_trace", "").orEmpty()
        preferences.edit().putString(
            "last_wake_trace", (previous.lineSequence().filter { it.isNotEmpty() } +
                "$time  $event").toList().takeLast(10).joinToString("\n"),
        ).apply()
    }

    fun onWindowFocused() {
        if (!traceWindowFocus || System.currentTimeMillis() >= expiresAt) return
        traceWindowFocus = false
        record("來電視窗取得焦點；${screenState()}")
    }

    fun attach(activity: Activity) {
        host = WeakReference(activity)
    }

    fun detach(activity: Activity) {
        if (host?.get() === activity) {
            host = null
            showingOverLockScreen = false
            stopCountdownTone()
        }
    }

    fun acceptIntent(intent: Intent) {
        val activity = host?.get() ?: return
        val expected = token ?: return
        if (intent.action != ACTION || intent.getStringExtra(TOKEN) != expected ||
            expiresAt <= System.currentTimeMillis()) return
        token = null
        val source = if (intent.getBooleanExtra(AUTOMATIC, false)) "全螢幕請求" else "點擊通知"
        record("Android 已開啟來電畫面（$source）；${screenState()}")
        traceWindowFocus = true
        if (!autoWakeEnabled()) return
        showingOverLockScreen = true
        if (Build.VERSION.SDK_INT >= 27) {
            activity.setShowWhenLocked(true)
            activity.setTurnScreenOn(true)
        } else {
            @Suppress("DEPRECATION")
            activity.window.addFlags(WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON)
        }
    }

    fun dismissNotification() {
        token = null
        notifications?.cancel(NOTIFICATION_ID)
    }

    private fun playCountdownTone() {
        val audio = context.getSystemService(AudioManager::class.java) ?: return
        if (host?.get() == null || audio.ringerMode != AudioManager.RINGER_MODE_NORMAL) return
        // The ring stream, usually louder than notifications on a tablet.
        val tone = countdownTone ?: ToneGenerator(AudioManager.STREAM_RING, ToneGenerator.MAX_VOLUME)
            .also { countdownTone = it }
        // Two short, clearly separate beeps once, as the incoming call starts.
        tone.startTone(ToneGenerator.TONE_DTMF_D, 220)
        android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
            if (countdownTone === tone) tone.startTone(ToneGenerator.TONE_DTMF_D, 220)
        }, 420)
    }

    private fun pauseMediaForAcceptedCall() {
        if (!pauseMediaOnAccept) return
        pauseMediaOnAccept = false
        val audio = context.getSystemService(AudioManager::class.java) ?: return
        if (!audio.isMusicActive) return
        audio.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_MEDIA_PAUSE))
        audio.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_MEDIA_PAUSE))
    }

    private fun stopCountdownTone() {
        countdownTone?.release()
        countdownTone = null
    }

    fun end() {
        pauseMediaOnAccept = false
        stopCountdownTone()
        dismissNotification()
        traceWindowFocus = false
        if (!showingOverLockScreen) return
        showingOverLockScreen = false
        val activity = host?.get() ?: return
        if (Build.VERSION.SDK_INT >= 27) {
            activity.setTurnScreenOn(false)
            activity.setShowWhenLocked(false)
        } else {
            @Suppress("DEPRECATION")
            activity.window.clearFlags(WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON)
        }
    }

    fun notificationsAllowed(): Boolean =
        notifications?.areNotificationsEnabled() == true &&
            (Build.VERSION.SDK_INT < 33 ||
                context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED)

    fun fullScreenAllowed(): Boolean =
        Build.VERSION.SDK_INT < 34 || notifications?.canUseFullScreenIntent() == true

    fun channelAllowsFullScreen(): Boolean =
        Build.VERSION.SDK_INT < 26 || (notifications?.getNotificationChannel(CHANNEL)?.importance
            ?: NotificationManager.IMPORTANCE_HIGH) >= NotificationManager.IMPORTANCE_HIGH

    fun bind(engine: FlutterEngine) {
        MethodChannel(engine.dartExecutor.binaryMessenger, "yorisoi/incoming-call").setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "notifyAssist" -> result.success(notifyIncoming(
                        (call.arguments as? Number)?.toLong() ?: 0L, assist = true,
                    ))
                    "notify" -> result.success(notifyIncoming((call.arguments as? Number)?.toLong() ?: 0L))
                    "playCountdownTone" -> {
                        playCountdownTone()
                        result.success(null)
                    }
                    "pauseMediaForAcceptedCall" -> {
                        pauseMediaForAcceptedCall()
                        result.success(null)
                    }
                    "stopCountdownTone" -> {
                        stopCountdownTone()
                        result.success(null)
                    }
                    "wakeDiagnostics" -> result.success(preferences.getString("last_wake_trace", ""))
                    "wakeCountdown" -> {
                        record("陪伴端已開始 5 秒接聽倒數")
                        result.success(null)
                    }
                    "dismissNotification" -> {
                        dismissNotification()
                        result.success(null)
                    }
                    "end" -> {
                        end()
                        result.success(null)
                    }
                    "permissions" -> {
                        val activity = host?.get()
                        if (activity == null) result.notImplemented()
                        else {
                            configurePermissions(activity)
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

    fun configurePermissions(activity: Activity) {
        if (!notificationsAllowed()) {
            if (Build.VERSION.SDK_INT >= 33 &&
                activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
                (!preferences.getBoolean("requested_notifications", false) ||
                    activity.shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS))) {
                preferences.edit().putBoolean("requested_notifications", true).apply()
                activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 4140)
            } else {
                openAppNotificationSettings(activity)
            }
        } else if (autoWakeEnabled() && !fullScreenAllowed()) {
            activity.startActivity(Intent(
                Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT,
                Uri.parse("package:${activity.packageName}"),
            ))
        } else if (autoWakeEnabled() && !channelAllowsFullScreen() && Build.VERSION.SDK_INT >= 26) {
            activity.startActivity(Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, activity.packageName)
                .putExtra(Settings.EXTRA_CHANNEL_ID, CHANNEL))
        } else {
            openAppNotificationSettings(activity)
        }
    }

    private fun openAppNotificationSettings(activity: Activity) {
        val app = Uri.parse("package:${activity.packageName}")
        val settings = if (Build.VERSION.SDK_INT >= 26) Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
            .putExtra(Settings.EXTRA_APP_PACKAGE, activity.packageName)
        else Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, app)
        activity.startActivity(settings)
    }

    companion object {
        private var instance: IncomingCallWake? = null

        fun get(context: Context): IncomingCallWake =
            instance ?: IncomingCallWake(context.applicationContext).also { instance = it }


        const val CHANNEL = "yorisoi_incoming_call"
        const val NOTIFICATION_ID = 4132
        const val ACTION = "io.github.quarkli.yorisoi.INCOMING_CALL"
        const val TOKEN = "incoming_token"
        private const val AUTOMATIC = "incoming_full_screen"
    }
}
