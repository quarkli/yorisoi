package io.github.quarkli.yorisoi

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.view.WindowManager
import java.util.UUID

/** Displays an incoming-call activity for an invitation the app has already authenticated. */
internal class IncomingCallWake(private val activity: Activity) {
    private val notifications = activity.getSystemService(NotificationManager::class.java)
    private var token: String? = null
    private var expiresAt = 0L
    private var showingOverLockScreen = false

    fun notifyIncoming(expiresAt: Long): Boolean {
        val manager = notifications ?: return false
        val remaining = expiresAt - System.currentTimeMillis()
        if (remaining <= 0 || remaining > 25_000 ||
            !manager.areNotificationsEnabled() ||
            (Build.VERSION.SDK_INT >= 33 &&
                activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED)
        ) return false

        val intentToken = UUID.randomUUID().toString()
        token = intentToken
        this.expiresAt = expiresAt
        val target = Intent(activity, MainActivity::class.java)
            .setAction(ACTION)
            .putExtra(TOKEN, intentToken)
        val open = PendingIntent.getActivity(
            activity, NOTIFICATION_ID, target,
            PendingIntent.FLAG_CANCEL_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        @Suppress("DEPRECATION")
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(NotificationChannel(
                CHANNEL, "視訊來電", NotificationManager.IMPORTANCE_HIGH,
            ).apply { lockscreenVisibility = Notification.VISIBILITY_PRIVATE })
            Notification.Builder(activity, CHANNEL).setTimeoutAfter(remaining)
        } else Notification.Builder(activity).setPriority(Notification.PRIORITY_HIGH)

        builder.setSmallIcon(android.R.drawable.sym_call_incoming)
            .setContentTitle("歲月同安")
            .setContentText("有家人來電，點此接聽。")
            .setCategory(Notification.CATEGORY_CALL)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setContentIntent(open)
            .setAutoCancel(true)
        if (Build.VERSION.SDK_INT < 34 || manager.canUseFullScreenIntent()) {
            builder.setFullScreenIntent(open, true)
        }
        manager.notify(NOTIFICATION_ID, builder.build())
        return true
    }

    fun acceptIntent(intent: Intent) {
        val expected = token ?: return
        if (intent.action != ACTION || intent.getStringExtra(TOKEN) != expected ||
            expiresAt <= System.currentTimeMillis()) return
        token = null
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
        if (Build.VERSION.SDK_INT >= 27) {
            activity.setTurnScreenOn(false)
            activity.setShowWhenLocked(false)
        } else {
            @Suppress("DEPRECATION")
            activity.window.clearFlags(WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON)
        }
    }

    fun configurePermissions() {
        if (Build.VERSION.SDK_INT >= 33 &&
            activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTIFICATION_ID)
        } else if (Build.VERSION.SDK_INT >= 34 && notifications?.canUseFullScreenIntent() != true) {
            activity.startActivity(Intent(
                Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT,
                Uri.parse("package:${activity.packageName}"),
            ))
        } else {
            activity.startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, activity.packageName))
        }
    }

    private companion object {
        const val CHANNEL = "yorisoi_incoming_call"
        const val NOTIFICATION_ID = 4132
        const val ACTION = "io.github.quarkli.yorisoi.INCOMING_CALL"
        const val TOKEN = "incoming_token"
    }
}
