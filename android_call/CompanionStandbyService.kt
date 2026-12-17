package io.github.quarkli.yorisoi

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Network
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

/** Holds the companion Flutter engine and its single authenticated relay connection. */
class CompanionStandbyService : Service() {
    private var recoveryHeartbeat: CompanionRecoveryHeartbeat? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForeground(NOTIFICATION_ID, standbyNotification(this, relayOnline))
        if (!enabled(this)) {
            stopSelf(startId)
            return START_NOT_STICKY
        }
        if (!running) AppUpdates.recordRecovery(this, "standby_started")
        running = true
        if (retainedEngine == null) {
            // An update restarts the process. Reuse an Activity engine if the
            // user has already opened the portal while the service was starting.
            retainedEngine = attachedEngine
            if (retainedEngine == null) {
                var engine: FlutterEngine? = null
                try {
                    val created = FlutterEngine(applicationContext)
                    engine = created
                    retainedEngine = created
                    bindBackgroundChannels(applicationContext, created)
                    created.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
                } catch (error: Exception) {
                    retainedEngine = null
                    engine?.destroy()
                    AppUpdates.recordRecovery(this, "standby_engine_failed")
                    Log.w(TAG, "Could not restore the companion engine", error)
                    AppUpdates.notify(this, "更新完成，請開啟我在恢復待接聽。", null)
                    stopSelf(startId)
                }
            }
        }
        if (retainedEngine == null) return START_NOT_STICKY
        watchNetwork()
        if (recoveryHeartbeat == null) {
            val heartbeat = CompanionRecoveryHeartbeat(applicationContext)
            try {
                heartbeat.start()
                recoveryHeartbeat = heartbeat
            } catch (error: RuntimeException) {
                heartbeat.close()
                Log.w(TAG, "Could not bind companion recovery", error)
            }
        }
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
                    val messenger = retainedEngine?.dartExecutor?.binaryMessenger ?: return@post
                    MethodChannel(messenger, "yorisoi/portal").invokeMethod("relayNetworkAvailable", null)
                }
            }
        }
        try {
            connectivity.registerDefaultNetworkCallback(callback)
            networkCallback = callback
        } catch (error: RuntimeException) {
            Log.w(TAG, "Could not watch the standby network", error)
        }
    }

    override fun onDestroy() {
        networkCallback?.let {
            getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(it)
        }
        networkCallback = null
        recoveryHeartbeat?.close()
        recoveryHeartbeat = null
        running = false
        AppUpdates.recordRecovery(this, "standby_stopped")
        val engine = retainedEngine
        retainedEngine = null
        if (engine != null && engine !== attachedEngine) {
            relayOnline = false
            IncomingCallWake.get(this).end()
            AppUpdates.callActive = false
            engine.destroy()
        }
        super.onDestroy()
    }

    companion object {
        private const val TAG = "YorisoiStandby"
        private const val CHANNEL = "yorisoi_companion_standby"
        private const val NOTIFICATION_ID = 4133
        var retainedEngine: FlutterEngine? = null
            private set
        var attachedEngine: FlutterEngine? = null
        var launcherResumed = false
        private var running = false
        @Volatile var relayOnline = false
            private set
        /** Flutter has reported the relay at least once, so it is expected to connect. */
        @Volatile var relayReported = false
            private set

        private fun preferences(context: Context) =
            context.getSharedPreferences("companion_standby", Context.MODE_PRIVATE)

        fun enabled(context: Context): Boolean = preferences(context).getBoolean("enabled", false)

        private fun startService(context: Context) {
            val intent = Intent(context, CompanionStandbyService::class.java)
            if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(intent)
            else context.startService(intent)
        }

        fun restoreAfterUpdate(context: Context): Boolean {
            if (!enabled(context)) return false
            CompanionRecoveryService.start(context)
            return try {
                startService(context)
                true
            } catch (error: Exception) {
                Log.w(TAG, "Android did not restart standby after the update", error)
                false
            }
        }

        fun start(context: Context, engine: FlutterEngine) {
            if (retainedEngine === engine) return
            retainedEngine = engine
            try {
                startService(context)
            } catch (error: Exception) {
                retainedEngine = null
                throw error
            }
        }

        fun resume(context: Context, engine: FlutterEngine) {
            val settings = preferences(context)
            val preferred = settings.getBoolean("preferred", settings.getBoolean("enabled", true))
            if (preferred) setEnabled(context, engine, true)
        }

        fun setEnabled(context: Context, engine: FlutterEngine, enabled: Boolean) {
            preferences(context).edit().putBoolean("preferred", enabled)
                .putBoolean("enabled", enabled).apply()
            if (enabled) start(context, engine)
            else {
                context.stopService(Intent(context, CompanionStandbyService::class.java))
                CompanionRecoveryService.stop(context)
            }
        }

        fun leaveCompanionRole(context: Context) {
            val settings = preferences(context)
            settings.edit().putBoolean("preferred",
                settings.getBoolean("preferred", settings.getBoolean("enabled", true)))
                .putBoolean("enabled", false).apply()
            context.stopService(Intent(context, CompanionStandbyService::class.java))
            CompanionRecoveryService.stop(context)
        }

        /** Flutter reports either a bare flag or {online, relay}. */
        fun reportRelay(context: Context, arguments: Any?) {
            val map = arguments as? Map<*, *>
            (map?.get("relay") as? String)?.let { UpdateRescue.saveAppRelay(context, it) }
            setRelayStatus(context, arguments == true || map?.get("online") == true)
        }

        fun setRelayStatus(context: Context, online: Boolean) {
            relayReported = true
            if (online) {
                UpdateRescue.markRelaySeen(context)
                UpdateRescue.confirm(context)
            }
            if (relayOnline == online) return
            relayOnline = online
            AppUpdates.recordRecovery(context, if (online) "relay_ready" else "relay_disconnected")
            val notifications = context.getSystemService(NotificationManager::class.java)
            if (running && notifications?.areNotificationsEnabled() == true) {
                notifications.notify(NOTIFICATION_ID, standbyNotification(context, online))
            }
        }

        fun bindBackgroundChannels(context: Context, engine: FlutterEngine) {
            IncomingCallWake.get(context).bind(engine)
            val messenger = engine.dartExecutor.binaryMessenger
            CompanionUsage.bind(context, messenger)
            MethodChannel(messenger, "yorisoi/portal").setMethodCallHandler { call, result ->
                when (call.method) {
                    "relayOnline" -> {
                        reportRelay(context, call.arguments)
                        result.success(null)
                    }
                    "diagnosticSnapshot" -> AppUpdates.readDiagnosticSnapshot(context,
                        call.argument<Number>("afterAnr")?.toLong(), result)
                    else -> result.notImplemented()
                }
            }
            MethodChannel(messenger, "yorisoi/update").setMethodCallHandler { call, result ->
                if (call.method == "callActive") {
                    AppUpdates.callActive = call.argument<Boolean>("value") == true
                    result.success(null)
                } else result.notImplemented()
            }
        }

        @Suppress("DEPRECATION")
        private fun standbyNotification(context: Context, online: Boolean): Notification {
            val openApp = PendingIntent.getActivity(
                context, NOTIFICATION_ID,
                Intent(context, MainActivity::class.java).setAction(Intent.ACTION_MAIN),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val builder = if (Build.VERSION.SDK_INT >= 26) {
                context.getSystemService(NotificationManager::class.java)?.createNotificationChannel(
                    NotificationChannel(CHANNEL, "常駐待接聽", NotificationManager.IMPORTANCE_LOW),
                )
                Notification.Builder(context, CHANNEL)
            } else Notification.Builder(context)
            return builder
                .setSmallIcon(android.R.drawable.sym_call_incoming)
                .setContentTitle("我在")
                .setContentText(if (online) "常駐待接聽已開啟" else "正在恢復待接聽")
                .setContentIntent(openApp)
                .setOnlyAlertOnce(true)
                .setOngoing(true)
                .build()
        }
    }
}
