package io.github.quarkli.yorisoi

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.view.WindowManager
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

    private val preferences = context.getSharedPreferences("companion_standby", Context.MODE_PRIVATE)

    fun autoWakeEnabled(): Boolean = preferences.getBoolean("auto_wake", false)

    fun setAutoWakeEnabled(enabled: Boolean) {
        preferences.edit().putBoolean("auto_wake", enabled).apply()
    }

    fun notifyIncoming(expiresAt: Long): Boolean {
        val manager = notifications ?: return false
        val remaining = expiresAt - System.currentTimeMillis()
        if (remaining <= 0 || remaining > 25_000 ||
            !manager.areNotificationsEnabled() ||
            (Build.VERSION.SDK_INT >= 33 &&
                context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED)
        ) return false

        val intentToken = UUID.randomUUID().toString()
        token = intentToken
        this.expiresAt = expiresAt
        val target = Intent(context, MainActivity::class.java)
            .setAction(ACTION)
            .putExtra(TOKEN, intentToken)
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
            .setContentTitle("歲月同安")
            .setContentText("有家人來電，點此接聽。")
            .setCategory(Notification.CATEGORY_CALL)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setContentIntent(open)
            .setAutoCancel(true)
        if (autoWakeEnabled() && fullScreenAllowed() && channelAllowsFullScreen()) {
            builder.setFullScreenIntent(open, true)
        }
        manager.notify(NOTIFICATION_ID, builder.build())
        return true
    }

    fun attach(activity: Activity) {
        host = WeakReference(activity)
    }

    fun detach(activity: Activity) {
        if (host?.get() === activity) {
            host = null
            showingOverLockScreen = false
        }
    }

    fun acceptIntent(intent: Intent) {
        val activity = host?.get() ?: return
        val expected = token ?: return
        if (intent.action != ACTION || intent.getStringExtra(TOKEN) != expected ||
            expiresAt <= System.currentTimeMillis()) return
        token = null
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

    fun end() {
        dismissNotification()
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
                    "notify" -> result.success(notifyIncoming((call.arguments as? Number)?.toLong() ?: 0L))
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
                activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTIFICATION_ID)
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
    }
}
