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
import android.os.PowerManager
import io.flutter.embedding.android.FlutterEngine

/** Holds the companion Flutter engine and its single authenticated relay connection. */
class CompanionStandbyService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (retainedEngine == null) {
            stopSelf(startId)
            return START_NOT_STICKY
        }

        val openApp = PendingIntent.getActivity(
            this, NOTIFICATION_ID,
            Intent(this, MainActivity::class.java).setAction(Intent.ACTION_MAIN),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        @Suppress("DEPRECATION")
        val notification = if (Build.VERSION.SDK_INT >= 26) {
            getSystemService(NotificationManager::class.java)?.createNotificationChannel(
                NotificationChannel(CHANNEL, "常駐待接聽", NotificationManager.IMPORTANCE_LOW),
            )
            Notification.Builder(this, CHANNEL)
        } else Notification.Builder(this)
        startForeground(NOTIFICATION_ID, notification
            .setSmallIcon(android.R.drawable.sym_call_incoming)
            .setContentTitle("歲月同安")
            .setContentText("常駐待接聽已開啟")
            .setContentIntent(openApp)
            .setOngoing(true)
            .build())

        // User opted into standby. Keep the CPU available for the socket without
        // turning on the display. Android may restrict this lock during Doze.
        if (wakeLock == null) {
            wakeLock = getSystemService(PowerManager::class.java)
                ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "yorisoi:companion-standby")
                ?.apply {
                    setReferenceCounted(false)
                    acquire()
                }
        }
        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        wakeLock?.release()
        wakeLock = null
        val engine = retainedEngine
        retainedEngine = null
        if (engine != null && engine !== attachedEngine) {
            IncomingCallWake.get(this).end()
            AppUpdates.callActive = false
            engine.destroy()
        }
        super.onDestroy()
    }

    companion object {
        private const val CHANNEL = "yorisoi_companion_standby"
        private const val NOTIFICATION_ID = 4133
        var retainedEngine: FlutterEngine? = null
            private set
        var attachedEngine: FlutterEngine? = null
        private fun preferences(context: Context) =
            context.getSharedPreferences("companion_standby", Context.MODE_PRIVATE)

        fun enabled(context: Context): Boolean = preferences(context).getBoolean("enabled", false)

        fun start(context: Context, engine: FlutterEngine) {
            if (retainedEngine === engine) return
            retainedEngine = engine
            try {
                val intent = Intent(context, CompanionStandbyService::class.java)
                if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(intent)
                else context.startService(intent)
            } catch (error: Exception) {
                retainedEngine = null
                throw error
            }
        }

        fun setEnabled(context: Context, engine: FlutterEngine, enabled: Boolean) {
            if (enabled) start(context, engine)
            else context.stopService(Intent(context, CompanionStandbyService::class.java))
            preferences(context).edit().putBoolean("enabled", enabled).apply()
        }
    }
}
