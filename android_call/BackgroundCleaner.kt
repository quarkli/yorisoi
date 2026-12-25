package io.github.quarkli.yorisoi

import android.content.Context
import android.media.AudioManager
import android.os.PowerManager
import android.os.SystemClock

/**
 * Decides when to clear the recent apps list for the elder.
 *
 * Android does not let an app force-stop others, so care mode's accessibility
 * service presses the system's own "clear all" in recents, the same as a person
 * swiping the apps away. It only does this when every other app has been out of
 * use for an hour: the companion home has stayed in front since the elder last
 * left it, so nothing in recents was touched within that time.
 */
internal object BackgroundCleaner {
    const val STALE_MS = 60 * 60 * 1000L
    const val IDLE_MS = 5 * 60 * 1000L
    private const val BACKOFF_MS = 6 * 60 * 60 * 1000L

    /** The last time the elder touched the companion home. */
    @Volatile private var touchedAt = SystemClock.elapsedRealtime()
    /** When the elder last came back to the home from another app. */
    @Volatile private var otherAppAt = SystemClock.elapsedRealtime()
    @Volatile private var cleanedAt = 0L
    @Volatile private var leaving = false
    @Volatile var cleaning = false

    private fun prefs(context: Context) =
        context.getSharedPreferences("background_cleaner", Context.MODE_PRIVATE)

    fun enabled(context: Context) = prefs(context).getBoolean("enabled", true)

    fun setEnabled(context: Context, enabled: Boolean) {
        prefs(context).edit().putBoolean("enabled", enabled).apply()
    }

    fun touched() {
        touchedAt = SystemClock.elapsedRealtime()
    }

    /** The home lost the screen. Screen off, the lock screen and our own clearing are not another app. */
    fun paused(context: Context) {
        if (cleaning) return
        val interactive = context.getSystemService(PowerManager::class.java)?.isInteractive == true
        if (interactive) leaving = true
    }

    fun resumed() {
        if (!leaving) return
        leaving = false
        otherAppAt = SystemClock.elapsedRealtime()
    }

    /**
     * Nobody is using the tablet: the screen is off, or it sits on the companion
     * home untouched for 5 minutes; and no call, voice assistant or playback.
     * Maintenance such as reconnecting Wi-Fi waits for this.
     */
    fun userAway(context: Context): Boolean {
        if (AppUpdates.callActive || RemoteAssistService.fullDisplayActive()) return false
        val audio = context.getSystemService(AudioManager::class.java) ?: return false
        if (audio.mode != AudioManager.MODE_NORMAL || audio.isMusicActive) return false
        val screenOn = context.getSystemService(PowerManager::class.java)?.isInteractive == true
        return !screenOn || (AppUpdates.onHome && SystemClock.elapsedRealtime() - touchedAt >= IDLE_MS)
    }

    fun due(context: Context): Boolean {
        val now = SystemClock.elapsedRealtime()
        if (cleaning || !enabled(context) || !AppUpdates.onHome || AppUpdates.callActive) return false
        if (now < prefs(context).getLong("backoffUntil", 0L).let { if (it > now + BACKOFF_MS) 0L else it }) return false
        // Something was opened since the last clearing, and it has sat unused for an hour.
        if (otherAppAt <= cleanedAt || now - otherAppAt < STALE_MS || now - touchedAt < IDLE_MS) return false
        // Leave the voice assistant, calls and anything playing alone.
        val audio = context.getSystemService(AudioManager::class.java) ?: return false
        return audio.mode == AudioManager.MODE_NORMAL && !audio.isMusicActive
    }

    /**
     * Ends the cached processes of every other launchable app; Android keeps
     * what is in the foreground, playing or otherwise in use. Returns how many
     * apps were asked.
     */
    fun endBackgroundApps(context: Context): Int {
        val activities = context.getSystemService(android.app.ActivityManager::class.java) ?: return 0
        val launcher = android.content.Intent(android.content.Intent.ACTION_MAIN)
            .addCategory(android.content.Intent.CATEGORY_LAUNCHER)
        val packages = context.packageManager.queryIntentActivities(launcher, 0)
            .map { it.activityInfo.packageName }
            .filter { it != context.packageName }
            .toSet()
        packages.forEach { activities.killBackgroundProcesses(it) }
        return packages.size
    }

    /** Records the outcome: cleared, empty or refused. */
    fun finished(context: Context, result: String) {
        val now = SystemClock.elapsedRealtime()
        cleanedAt = now
        val edit = prefs(context).edit()
        if (result == "refused") edit.putLong("backoffUntil", now + BACKOFF_MS)
        else edit.remove("backoffUntil")
        edit.apply()
        AppUpdates.recordRecovery(context, "background_clean_$result")
    }
}
