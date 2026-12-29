package io.github.quarkli.yorisoi

import android.app.AlarmManager
import android.app.KeyguardManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import java.io.File
import java.util.Calendar

/** Coordinates the idle clock and the one-shot alarm while the companion home owns the slideshow. */
internal class SlideshowWake(
    private val host: MainActivity,
    private val isDefaultHome: () -> Boolean,
    private val onDockChanged: (Boolean) -> Unit,
    private val holdWakeWindow: (showWhenLocked: Boolean, turnScreenOn: Boolean) -> Unit,
) {
    private val app = host.applicationContext
    private val alarms = app.getSystemService(AlarmManager::class.java)
    private val power = app.getSystemService(PowerManager::class.java)
    private val keyguard = app.getSystemService(KeyguardManager::class.java)
    private val settings = app.getSharedPreferences("companion_slideshow", Context.MODE_PRIVATE)
    private val handler = Handler(Looper.getMainLooper())
    private val pendingAlarm = PendingIntent.getBroadcast(
        app, 4142, Intent(app, SlideshowAlarmReceiver::class.java),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
    )
    private var home = false
    private var stoppedForOtherApp = false
    private var docked = CompanionUsage.isDocked(app)
    private var eligibleSince = SystemClock.elapsedRealtime()
    private var dockedSince = eligibleSince
    private var playing = false
    private var wakeWindow = false
    private var wakeRequest = false
    private var alarmAt: Long? = null
    private var hostStopped = false
    private val confirmOtherActivity = Runnable {
        // Stopped behind the lock screen is not another app in front (as after a restart).
        if (hostStopped && power?.isInteractive == true && keyguard?.isKeyguardLocked != true) {
            stoppedForOtherApp = true
            closeWakeWindow()
        }
        reconcile()
    }
    private val endWakeRequest = Runnable {
        if (!playing) closeWakeWindow()
    }

    private val environmentalChanges = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            updateDock()
            when (intent.action) {
                Intent.ACTION_SCREEN_OFF -> {
                    handler.removeCallbacks(confirmOtherActivity)
                    if (playing || wakeWindow) interacted()
                    setPlaying(false)
                    closeWakeWindow()
                }
                Intent.ACTION_SCREEN_ON -> if (!wakeWindow) interacted()
                Intent.ACTION_TIME_CHANGED, Intent.ACTION_TIMEZONE_CHANGED -> interacted()
            }
            reconcile()
        }
    }

    init {
        current = this
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_DOCK_EVENT)
            addAction(Intent.ACTION_BATTERY_CHANGED)
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_TIME_CHANGED)
            addAction(Intent.ACTION_TIMEZONE_CHANGED)
            if (Build.VERSION.SDK_INT >= 31) {
                addAction(AlarmManager.ACTION_SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED)
            }
        }
        if (Build.VERSION.SDK_INT >= 33) {
            app.registerReceiver(environmentalChanges, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("DEPRECATION")
            app.registerReceiver(environmentalChanges, filter)
        }
    }

    fun exactAllowed(): Boolean = Build.VERSION.SDK_INT < 31 || alarms?.canScheduleExactAlarms() == true

    fun setHome(eligible: Boolean) {
        if (home != eligible) {
            home = eligible
            eligibleSince = SystemClock.elapsedRealtime()
        }
        if (!eligible) closeWakeWindow()
        reconcile()
    }

    fun resumed() {
        hostStopped = false
        handler.removeCallbacks(confirmOtherActivity)
        if (stoppedForOtherApp) eligibleSince = SystemClock.elapsedRealtime()
        stoppedForOtherApp = false
        updateDock()
        reconcile()
    }

    fun stopped() {
        hostStopped = true
        handler.removeCallbacks(confirmOtherActivity)
        // Android may stop the activity just before reporting the screen as non-interactive.
        if (power?.isInteractive == true) {
            handler.postDelayed(confirmOtherActivity, 500L)
        } else {
            reconcile()
        }
    }

    fun interacted() {
        eligibleSince = SystemClock.elapsedRealtime()
        reconcile()
    }

    fun settingsChanged() {
        eligibleSince = SystemClock.elapsedRealtime()
        reconcile()
    }

    fun setPlaying(value: Boolean) {
        playing = value
        if (value && wakeRequest) {
            wakeRequest = false
            holdWakeWindow(true, false)
        } else if (!value && !wakeRequest) {
            closeWakeWindow()
        }
    }

    fun ready(): Boolean {
        updateDock()
        val now = System.currentTimeMillis()
        val schedule = schedule(now)
        return schedule != null && now >= schedule &&
            (!wakeWindow || keyguard?.isDeviceSecure != true)
    }

    private fun updateDock() {
        val next = CompanionUsage.isDocked(app)
        if (docked == next) return
        docked = next
        dockedSince = SystemClock.elapsedRealtime()
        if (!next) {
            setPlaying(false)
            closeWakeWindow()
        }
        onDockChanged(next)
    }

    private fun schedule(now: Long): Long? {
        if (!home || stoppedForOtherApp || !docked || AppUpdates.callActive ||
            !settings.getBoolean("enabled", false)) return null
        val album = settings.getString("photos", null) ?: return null
        if (!File(app.filesDir, "slideshow/$album").isDirectory) return null
        val wallIdle = now + (maxOf(eligibleSince, dockedSince) + IDLE_MS -
            SystemClock.elapsedRealtime()).coerceAtLeast(0)
        return nextSlideshowStart(
            now, wallIdle, settings.getInt("start", 540), settings.getInt("end", 1320),
        )
    }

    private fun reconcile() {
        if (power?.isInteractive != false || !isDefaultHome() || keyguard?.isDeviceSecure != false) {
            cancelAlarm()
            return
        }
        val whenReady = schedule(System.currentTimeMillis())
        if (whenReady == null) {
            cancelAlarm()
            return
        }
        val trigger = maxOf(whenReady, System.currentTimeMillis() + 500L)
        if (alarmAt?.let { kotlin.math.abs(it - trigger) < 1000 } == true) return
        val manager = alarms ?: return
        try {
            if (exactAllowed()) manager.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, trigger, pendingAlarm)
            else manager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, trigger, pendingAlarm)
            alarmAt = trigger
        } catch (error: SecurityException) {
            manager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, trigger, pendingAlarm)
            alarmAt = trigger
        }
    }

    private fun cancelAlarm() {
        if (alarmAt != null) alarms?.cancel(pendingAlarm)
        alarmAt = null
    }

    private fun closeWakeWindow() {
        handler.removeCallbacks(endWakeRequest)
        wakeRequest = false
        if (!wakeWindow) return
        wakeWindow = false
        holdWakeWindow(false, false)
    }

    private fun onAlarm() {
        alarmAt = null
        updateDock()
        if (power?.isInteractive != false || !isDefaultHome() || keyguard?.isDeviceSecure != false) return
        if (!ready()) {
            reconcile()
            return
        }
        wakeWindow = true
        wakeRequest = true
        holdWakeWindow(true, true)
        handler.postDelayed(endWakeRequest, 20_000L)
        try {
            host.startActivity(Intent(app, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP))
        } catch (error: RuntimeException) {
            Log.w("YorisoiSlideshow", "Android did not open the scheduled slideshow", error)
            closeWakeWindow()
        }
    }

    fun destroy() {
        handler.removeCallbacks(confirmOtherActivity)
        cancelAlarm()
        closeWakeWindow()
        app.unregisterReceiver(environmentalChanges)
        if (current === this) current = null
    }

    companion object {
        private const val IDLE_MS = 5 * 60 * 1000L
        private var current: SlideshowWake? = null

        fun dispatchAlarm() {
            current?.onAlarm()
        }
    }
}

class SlideshowAlarmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        SlideshowWake.dispatchAlarm()
    }
}

internal fun nextSlideshowStart(now: Long, idleReady: Long, start: Int, end: Int): Long? {
    if (start == end) return idleReady
    fun wallTime(dayOffset: Int, minute: Int) = Calendar.getInstance().apply {
        timeInMillis = now
        add(Calendar.DATE, dayOffset)
        set(Calendar.HOUR_OF_DAY, minute / 60)
        set(Calendar.MINUTE, minute % 60)
        set(Calendar.SECOND, 0)
        set(Calendar.MILLISECOND, 0)
    }.timeInMillis
    for (day in -1..1) {
        val opens = wallTime(day, start)
        val closes = wallTime(if (end < start) day + 1 else day, end)
        val ready = maxOf(idleReady, opens + 5 * 60 * 1000L)
        if (ready < closes) return ready
    }
    return null
}
