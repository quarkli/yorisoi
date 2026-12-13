package io.github.quarkli.yorisoi

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Holds the same authenticated family relay with or without its Activity. */
class FamilyPresenceService : Service() {
    private val mainHandler = Handler(Looper.getMainLooper())
    private var networkCallback: ConnectivityManager.NetworkCallback? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForeground(NOTIFICATION_ID, presenceNotification())
        if (!enabled(this)) {
            stopSelf(startId)
            return START_NOT_STICKY
        }
        if (retainedEngine == null) {
            retainedEngine = attachedEngine
            if (retainedEngine == null) {
                var created: FlutterEngine? = null
                try {
                    val engine = FlutterEngine(applicationContext)
                    created = engine
                    retainedEngine = engine
                    bindBackgroundChannel(applicationContext, engine)
                    engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
                } catch (error: RuntimeException) {
                    retainedEngine = null
                    created?.destroy()
                    Log.w(TAG, "Could not restore the family relay", error)
                    stopSelf(startId)
                    return START_NOT_STICKY
                }
            }
        }
        watchNetwork()
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun watchNetwork() {
        if (Build.VERSION.SDK_INT < 24 || networkCallback != null) return
        val connectivity = getSystemService(ConnectivityManager::class.java) ?: return
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                mainHandler.post {
                    if (networkCallback !== this) return@post
                    val engine = retainedEngine ?: return@post
                    MethodChannel(engine.dartExecutor.binaryMessenger, FAMILY_CHANNEL)
                        .invokeMethod("familyNetworkAvailable", null)
                }
            }
        }
        runCatching {
            connectivity.registerDefaultNetworkCallback(callback)
            networkCallback = callback
        }.onFailure { Log.w(TAG, "Could not watch the family network", it) }
    }

    @Suppress("DEPRECATION")
    private fun presenceNotification(): Notification {
        val notifications = getSystemService(NotificationManager::class.java)
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            notifications.createNotificationChannel(
                NotificationChannel(CHANNEL, "家人端背景連線", NotificationManager.IMPORTANCE_LOW),
            )
            Notification.Builder(this, CHANNEL)
        } else Notification.Builder(this)
        val openApp = PendingIntent.getActivity(
            this, NOTIFICATION_ID, Intent(this, MainActivity::class.java)
                .setAction(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        return builder.setSmallIcon(android.R.drawable.stat_notify_sync_noanim)
            .setContentTitle("我在 · 家人端背景連線")
            .setContentText("保持連線以接收求助與 SOS")
            .setOngoing(true)
            .setShowWhen(false)
            .setContentIntent(openApp)
            .build()
    }

    override fun onDestroy() {
        networkCallback?.let { callback ->
            getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(callback)
        }
        networkCallback = null
        val engine = retainedEngine
        retainedEngine = null
        if (engine != null && engine !== attachedEngine) engine.destroy()
        super.onDestroy()
    }

    companion object {
        private const val TAG = "YorisoiFamilyPresence"
        private const val CHANNEL = "yorisoi_family_presence"
        private const val NOTIFICATION_ID = 4134
        private const val HELP_NOTIFICATION_ID = 4137
        const val FAMILY_CHANNEL = "yorisoi/family"
        const val HELP_CHANNEL = "yorisoi_family_help"

        var retainedEngine: FlutterEngine? = null
            private set
        var attachedEngine: FlutterEngine? = null

        private fun preferences(context: Context) =
            context.getSharedPreferences("family_presence", Context.MODE_PRIVATE)

        private fun enabled(context: Context) = preferences(context).getBoolean("enabled", false)

        private fun start(context: Context) {
            val intent = Intent(context, FamilyPresenceService::class.java)
            if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(intent)
            else context.startService(intent)
        }

        fun attach(context: Context, engine: FlutterEngine) {
            if (retainedEngine === engine) return
            preferences(context).edit().putBoolean("enabled", true).apply()
            retainedEngine = engine
            try {
                start(context)
            } catch (error: RuntimeException) {
                retainedEngine = null
                throw error
            }
        }

        fun disable(context: Context) {
            if (!enabled(context) && retainedEngine == null) return
            preferences(context).edit().remove("enabled").apply()
            context.stopService(Intent(context, FamilyPresenceService::class.java))
        }

        fun restore(context: Context) {
            if (enabled(context)) runCatching { start(context) }
                .onFailure { Log.w(TAG, "Android did not restart the family relay", it) }
        }

        fun batteryExempt(context: Context): Boolean =
            context.getSystemService(PowerManager::class.java)?.isIgnoringBatteryOptimizations(context.packageName) == true

        fun bindBackgroundChannel(context: Context, engine: FlutterEngine) {
            MethodChannel(engine.dartExecutor.binaryMessenger, FAMILY_CHANNEL)
                .setMethodCallHandler { call, result ->
                    if (!handleHelpMethod(context, call, result)) result.notImplemented()
                }
        }

        fun handleHelpMethod(context: Context, call: MethodCall, result: MethodChannel.Result): Boolean {
            when (call.method) {
                "familyHelpNotification" -> {
                    val id = call.argument<String>("id")
                    val text = call.argument<String>("text")
                    if (id == null || text == null) {
                        result.success(false)
                        return true
                    }
                    val posted = runCatching {
                        if (call.argument<Boolean>("emergency") == true) {
                            FamilySosAlert.receive(context, id, text)
                        } else showHelpNotification(context, id, text)
                    }.isSuccess
                    result.success(posted)
                }
                "dismissFamilyHelpNotification" -> {
                    val id = call.arguments as? String
                    if (id != null) {
                        context.getSystemService(NotificationManager::class.java).cancel(id, HELP_NOTIFICATION_ID)
                        FamilySosAlert.dismiss(context, id)
                    }
                    result.success(null)
                }
                else -> return false
            }
            return true
        }

        @Suppress("DEPRECATION")
        private fun showHelpNotification(context: Context, id: String, text: String) {
            if (Build.VERSION.SDK_INT >= 33 &&
                context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) return
            val notifications = context.getSystemService(NotificationManager::class.java)
            val builder = if (Build.VERSION.SDK_INT >= 26) {
                notifications.createNotificationChannel(
                    NotificationChannel(HELP_CHANNEL, "求助訊息", NotificationManager.IMPORTANCE_HIGH).apply {
                        lockscreenVisibility = Notification.VISIBILITY_PRIVATE
                    },
                )
                Notification.Builder(context, HELP_CHANNEL)
            } else Notification.Builder(context).setPriority(Notification.PRIORITY_HIGH)
            notifications.notify(id, HELP_NOTIFICATION_ID, builder
                .setSmallIcon(android.R.drawable.ic_dialog_info)
                .setContentTitle("我在 · 收到求助訊息")
                .setContentText(text)
                .setStyle(Notification.BigTextStyle().bigText(text))
                .setVisibility(Notification.VISIBILITY_PRIVATE)
                .setContentIntent(FamilySosAlert.inboxIntent(context, id))
                .setOnlyAlertOnce(true)
                .setAutoCancel(true)
                .build())
        }
    }
}

class FamilyPresenceRestoreReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_BOOT_COMPLETED || intent.action == Intent.ACTION_MY_PACKAGE_REPLACED) {
            FamilyPresenceService.restore(context)
        }
    }
}
