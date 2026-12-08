package io.github.quarkli.yorisoi

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.IBinder

/** Keeps the existing family Activity and its relay eligible to run while in the background. */
class FamilyPresenceService : Service() {
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val notifications = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= 26) {
            notifications.createNotificationChannel(
                NotificationChannel(CHANNEL, "家人端背景連線", NotificationManager.IMPORTANCE_LOW),
            )
        }
        val openApp = PendingIntent.getActivity(
            this, NOTIFICATION_ID, Intent(this, MainActivity::class.java)
                .setAction(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        @Suppress("DEPRECATION")
        val builder = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, CHANNEL)
            else Notification.Builder(this)
        startForeground(NOTIFICATION_ID, builder
            .setSmallIcon(android.R.drawable.stat_notify_sync_noanim)
            .setContentTitle("我在 · 家人端背景連線")
            .setContentText("點此返回我在")
            .setOngoing(true)
            .setShowWhen(false)
            .setContentIntent(openApp)
            .build())
        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    companion object {
        private const val CHANNEL = "yorisoi_family_presence"
        private const val NOTIFICATION_ID = 4134

        fun setEnabled(context: Context, enabled: Boolean) {
            val intent = Intent(context, FamilyPresenceService::class.java)
            if (!enabled) context.stopService(intent)
            else if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(intent)
            else context.startService(intent)
        }
    }
}
