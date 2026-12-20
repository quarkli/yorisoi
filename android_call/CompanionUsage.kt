package io.github.quarkli.yorisoi

import android.app.AppOpsManager
import android.app.KeyguardManager
import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.BatteryManager
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.Process
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors
import kotlin.math.sqrt

internal object CompanionUsage {
    private const val DOCK_POWER_SOURCE = 8 // BatteryManager.BATTERY_PLUGGED_DOCK
    private val main = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadExecutor()
    private var scannedThrough = 0L
    private var foreground: Pair<String, String?>? = null

    fun bind(context: Context, messenger: BinaryMessenger) {
        val app = context.applicationContext
        MethodChannel(messenger, "yorisoi/companion-usage").setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "allowed" -> result.success(usageAllowed(app))
                    "settings" -> {
                        app.startActivity(Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS)
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                        result.success(null)
                    }
                    "sample" -> sample(app, result)
                    "historyEnabled" -> {
                        val enabled = call.arguments == true
                        executor.execute {
                            runCatching { UsageHistory.setEnabled(app, enabled) }
                            main.post { result.success(null) }
                        }
                    }
                    "beginExclusion" -> {
                        executor.execute {
                            runCatching { UsageHistory.beginExclusion(app) }
                            main.post { result.success(null) }
                        }
                    }
                    "endExclusion" -> {
                        executor.execute {
                            runCatching { UsageHistory.endExclusion(app) }
                            main.post { result.success(null) }
                        }
                    }
                    "recordSpan" -> {
                        val key = call.argument<String>("key").orEmpty()
                        val kind = call.argument<String>("kind").orEmpty()
                        val start = call.argument<Number>("start")?.toLong() ?: 0L
                        val end = call.argument<Number>("end")?.toLong() ?: 0L
                        executor.execute {
                            if (key.isNotEmpty() && (kind == "feature" || kind == "call")) {
                                runCatching { UsageHistory.recordSpan(app, key, kind, start, end) }
                            }
                            main.post { result.success(null) }
                        }
                    }
                    "history" -> {
                        val from = call.argument<Number>("from")?.toInt() ?: 0
                        val to = call.argument<Number>("to")?.toInt() ?: 0
                        executor.execute {
                            val report = runCatching { UsageHistory.report(app, from, to) }.getOrNull()
                            main.post { result.success(report) }
                        }
                    }
                    else -> result.notImplemented()
                }
            } catch (_: Exception) {
                result.error("usage", "Unable to read companion status", null)
            }
        }
    }

    @Suppress("DEPRECATION")
    fun isDocked(context: Context): Boolean {
        val dock = context.registerReceiver(null, IntentFilter(Intent.ACTION_DOCK_EVENT))
        val state = dock?.getIntExtra(Intent.EXTRA_DOCK_STATE, Intent.EXTRA_DOCK_STATE_UNDOCKED)
        if (state != null && state != Intent.EXTRA_DOCK_STATE_UNDOCKED) return true
        val battery = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val plugged = battery?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0
        return plugged and DOCK_POWER_SOURCE != 0
    }

    private fun isInteractive(context: Context): Boolean =
        context.getSystemService(PowerManager::class.java)?.isInteractive == true &&
            context.getSystemService(KeyguardManager::class.java)?.isKeyguardLocked == false

    @Suppress("DEPRECATION")
    private fun usageAllowed(context: Context): Boolean =
        context.getSystemService(AppOpsManager::class.java)?.checkOpNoThrow(
            AppOpsManager.OPSTR_GET_USAGE_STATS, Process.myUid(), context.packageName,
        ) == AppOpsManager.MODE_ALLOWED

    @Suppress("DEPRECATION")
    private fun appLabel(context: Context): String? {
        val manager = context.getSystemService(UsageStatsManager::class.java) ?: return null
        val now = System.currentTimeMillis()
        if (scannedThrough > now || now - scannedThrough > 86_400_000) {
            foreground = null
            scannedThrough = now - 86_400_000
        }
        val events = manager.queryEvents(scannedThrough, now) ?: return null
        val event = UsageEvents.Event()
        while (events.hasNextEvent() && events.getNextEvent(event)) {
            val pkg = event.packageName ?: continue
            val component = pkg to event.className
            when (event.eventType) {
                UsageEvents.Event.MOVE_TO_FOREGROUND -> foreground = component
                UsageEvents.Event.MOVE_TO_BACKGROUND -> if (foreground == component) foreground = null
            }
        }
        scannedThrough = now
        val pkg = foreground?.first ?: return null
        if (pkg == "com.android.systemui") return null
        return runCatching {
            val pm = context.packageManager
            pm.getApplicationLabel(pm.getApplicationInfo(pkg, 0)).toString().trim().take(64)
        }.getOrNull()
    }

    private fun sample(context: Context, result: MethodChannel.Result) {
        val docked = isDocked(context)
        val battery = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val level = battery?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
        val scale = battery?.getIntExtra(BatteryManager.EXTRA_SCALE, -1) ?: -1
        val batteryPercent = if (level >= 0 && scale > 0) (level * 100 / scale).coerceIn(0, 100) else null
        val powered = (battery?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0) != 0
        val interactive = isInteractive(context)
        fun finish(moving: Boolean?) {
            executor.execute {
                val allowed = runCatching { usageAllowed(context) }.getOrDefault(false)
                val label = if (allowed && interactive) runCatching { appLabel(context) }.getOrNull() else null
                val otherApp = label != null && foreground?.first != context.packageName
                val foregroundPackage = if (label != null) foreground?.first else null
                runCatching { UsageHistory.ingest(context) }
                if (!allowed) {
                    foreground = null
                    scannedThrough = 0
                }
                main.post {
                    result.success(mapOf(
                        "docked" to docked,
                        "interactive" to interactive,
                        "moving" to moving,
                        "usageAllowed" to allowed,
                        "app" to label,
                        "package" to foregroundPackage,
                        "otherApp" to otherApp,
                        "battery" to batteryPercent,
                        "powered" to powered,
                    ))
                }
            }
        }
        if (docked || !interactive) {
            finish(null)
            return
        }
        val sensors = context.getSystemService(SensorManager::class.java)
        val accelerometer = sensors?.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)
        if (sensors == null || accelerometer == null) {
            finish(null)
            return
        }
        var previous: FloatArray? = null
        var samples = 0
        var shifts = 0
        val listener = object : SensorEventListener {
            override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit

            override fun onSensorChanged(event: SensorEvent) {
                val values = event.values
                val last = previous
                if (last != null) {
                    val dx = values[0] - last[0]
                    val dy = values[1] - last[1]
                    val dz = values[2] - last[2]
                    if (sqrt(dx * dx + dy * dy + dz * dz) > 0.32f) shifts++
                }
                previous = values.copyOf(3)
                samples++
            }
        }
        if (!sensors.registerListener(listener, accelerometer, 100_000, main)) {
            finish(null)
            return
        }
        main.postDelayed({
            sensors.unregisterListener(listener)
            finish(if (samples < 4 || !isInteractive(context)) null else shifts >= 2)
        }, 850L)
    }
}
