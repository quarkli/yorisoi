package io.github.quarkli.yorisoi

import android.app.KeyguardManager
import android.content.Context
import android.os.BatteryManager
import android.os.SystemClock
import java.util.Calendar

/**
 * Decides when care mode restarts the tablet: once a night, between 3 and 5
 * a.m., while nobody uses it. A restart ends apps that froze or piled up in the
 * background, which Android 14 lets no ordinary app end itself.
 *
 * Android lets no ordinary app restart the device either, so the guard opens
 * the power menu and presses "restart" the way a person would. A tablet with a
 * screen lock PIN is never restarted: until someone enters the PIN, the
 * companion could not start and family calls would not reach it.
 */
internal object DailyRestart {
    private const val FIRST_HOUR = 3
    private const val LAST_HOUR = 5
    private const val MIN_UPTIME_MS = 6 * 60 * 60 * 1000L
    @Volatile var restarting = false

    private fun prefs(context: Context) =
        context.getSharedPreferences("daily_restart", Context.MODE_PRIVATE)

    fun enabled(context: Context) = prefs(context).getBoolean("enabled", true)

    fun setEnabled(context: Context, enabled: Boolean) {
        prefs(context).edit().putBoolean("enabled", enabled).apply()
    }

    /** A screen lock PIN, pattern or password: after a restart the companion waits for it. */
    fun locked(context: Context) =
        context.getSystemService(KeyguardManager::class.java)?.isDeviceSecure == true

    private fun today(): Int {
        val now = Calendar.getInstance()
        return now.get(Calendar.YEAR) * 1000 + now.get(Calendar.DAY_OF_YEAR)
    }

    /** Checked every few minutes. */
    fun due(context: Context): Boolean {
        if (restarting || WifiKeeper.fixing || !enabled(context)) return false
        val hour = Calendar.getInstance().get(Calendar.HOUR_OF_DAY)
        if (hour < FIRST_HOUR || hour >= LAST_HOUR) return false
        val state = prefs(context)
        if (state.getInt("day", 0) == today()) return false
        // Restarted (or switched on) not long ago: nothing has piled up yet.
        if (SystemClock.elapsedRealtime() < MIN_UPTIME_MS) return false
        if (locked(context)) {
            state.edit().putInt("day", today()).apply()
            AppUpdates.recordRecovery(context, "daily_restart_skipped_locked")
            return false
        }
        val battery = context.getSystemService(BatteryManager::class.java)
        val level = battery?.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY) ?: 100
        if (level in 0..14 && battery?.isCharging != true) return false
        return UserPresence.away(context)
    }

    /** A restart is about to be asked for: once a night, whatever comes of it. */
    fun started(context: Context) {
        prefs(context).edit().putInt("day", today()).putLong("requestedAt", System.currentTimeMillis()).apply()
        AppUpdates.recordRecovery(context, "daily_restart_requested")
    }

    /** Records the outcome when the restart did not happen: not_found or menu_missing. */
    fun failed(context: Context, result: String) {
        prefs(context).edit().remove("requestedAt").apply()
        AppUpdates.recordRecovery(context, "daily_restart_$result")
    }

    /** When the tablet last started, and when the last nightly restart was, for family. */
    fun summary(context: Context): Map<String, Any> = mapOf(
        "bootAt" to (System.currentTimeMillis() - SystemClock.elapsedRealtime()),
        "nightlyAt" to prefs(context).getLong("nightlyAt", 0L),
        "dailyRestart" to enabled(context),
        "restartLocked" to locked(context),
    )

    /** On start: journals that the asked-for restart happened. */
    fun noteBoot(context: Context) {
        val state = prefs(context)
        val requestedAt = state.getLong("requestedAt", 0L)
        if (requestedAt == 0L) return
        state.edit().remove("requestedAt").apply()
        val ago = System.currentTimeMillis() - requestedAt
        if (ago in 0..15 * 60_000L && SystemClock.elapsedRealtime() < 15 * 60_000L) {
            AppUpdates.recordRecovery(context, "daily_restart_done")
            state.edit().putLong("nightlyAt", System.currentTimeMillis()).apply()
        }
    }
}
