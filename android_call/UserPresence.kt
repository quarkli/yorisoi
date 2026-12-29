package io.github.quarkli.yorisoi

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioManager
import android.os.BatteryManager
import android.os.PowerManager
import android.os.SystemClock

/**
 * Whether anyone is using the companion, so care mode's maintenance (such as
 * reconnecting Wi-Fi) waits until nobody is.
 */
internal object UserPresence {
    private const val IDLE_MS = 5 * 60 * 1000L
    private const val DOCK_POWER_SOURCE = 8 // BatteryManager.BATTERY_PLUGGED_DOCK

    /** When the screen last turned off, or 0 while it is on; set by care mode's service. */
    @Volatile private var screenOffAt = 0L

    fun screenChanged(on: Boolean) {
        screenOffAt = if (on) 0L else SystemClock.elapsedRealtime()
    }

    /** The tablet sits on its charging dock. */
    fun docked(context: Context): Boolean {
        val dock = context.registerReceiver(null, IntentFilter(Intent.ACTION_DOCK_EVENT))
        val state = dock?.getIntExtra(Intent.EXTRA_DOCK_STATE, Intent.EXTRA_DOCK_STATE_UNDOCKED)
        if (state != null && state != Intent.EXTRA_DOCK_STATE_UNDOCKED) return true
        val battery = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val plugged = battery?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0
        return plugged and DOCK_POWER_SOURCE != 0
    }

    /**
     * Nobody has used the tablet for [idleMs]: the screen has been off that long, or it
     * has sat on the companion home untouched that long; and no call, assistant or playback.
     */
    fun idleFor(context: Context, idleMs: Long): Boolean {
        if (!quiet(context)) return false
        val now = SystemClock.elapsedRealtime()
        val screenOn = context.getSystemService(PowerManager::class.java)?.isInteractive == true
        if (!screenOn) {
            // Off since before care mode's service started: count from now.
            if (screenOffAt == 0L) screenOffAt = now
            return now - screenOffAt >= idleMs && now - touchedAt >= idleMs
        }
        return AppUpdates.onHome && now - touchedAt >= idleMs
    }

    private fun quiet(context: Context): Boolean {
        if (AppUpdates.callActive || RemoteAssistService.fullDisplayActive()) return false
        val audio = context.getSystemService(AudioManager::class.java) ?: return false
        return audio.mode == AudioManager.MODE_NORMAL && !audio.isMusicActive
    }

    /** The last time the companion home was touched. */
    @Volatile private var touchedAt = SystemClock.elapsedRealtime()

    fun touched() {
        touchedAt = SystemClock.elapsedRealtime()
    }

    /**
     * Nobody is using the tablet: the screen is off, or it sits on the companion
     * home untouched for 5 minutes; and no call, voice assistant or playback.
     */
    fun away(context: Context): Boolean {
        if (AppUpdates.callActive || RemoteAssistService.fullDisplayActive()) return false
        val audio = context.getSystemService(AudioManager::class.java) ?: return false
        if (audio.mode != AudioManager.MODE_NORMAL || audio.isMusicActive) return false
        val screenOn = context.getSystemService(PowerManager::class.java)?.isInteractive == true
        return !screenOn || (AppUpdates.onHome && SystemClock.elapsedRealtime() - touchedAt >= IDLE_MS)
    }
}
