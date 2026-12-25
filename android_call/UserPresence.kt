package io.github.quarkli.yorisoi

import android.content.Context
import android.media.AudioManager
import android.os.PowerManager
import android.os.SystemClock

/**
 * Whether anyone is using the companion, so care mode's maintenance (such as
 * reconnecting Wi-Fi) waits until nobody is.
 */
internal object UserPresence {
    private const val IDLE_MS = 5 * 60 * 1000L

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
