package io.github.quarkli.yorisoi

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.wifi.WifiManager
import android.os.SystemClock

/**
 * Notices when the companion's Wi-Fi drops and decides when care mode should
 * turn Wi-Fi off and on again to make Android reconnect.
 *
 * Android 10+ lets no ordinary app switch Wi-Fi, so the accessibility service
 * flips the switch in Wi-Fi settings the way a person would. Outages are
 * journaled by kind, so the logs say whether the tablet lost Wi-Fi, Wi-Fi was
 * switched off, or Wi-Fi was up without internet.
 */
internal object WifiKeeper {
    @Volatile var fixing = false
    private var outageKind: String? = null
    private var outageSince = 0L
    private var outageStartedAt = 0L
    private var attempts = 0
    private var nextAttemptAt = 0L
    private var attemptedAt = 0L

    private fun prefs(context: Context) =
        context.getSharedPreferences("wifi_keeper", Context.MODE_PRIVATE)

    fun enabled(context: Context) = prefs(context).getBoolean("enabled", true)

    fun setEnabled(context: Context, enabled: Boolean) {
        prefs(context).edit().putBoolean("enabled", enabled).apply()
    }

    /** ok, off (Wi-Fi switched off), disconnected (on, not joined) or no_internet (joined, no internet). */
    @Suppress("DEPRECATION")
    fun state(context: Context): String {
        val connectivity = context.getSystemService(ConnectivityManager::class.java) ?: return "ok"
        val active = connectivity.activeNetwork
        val capabilities = active?.let { connectivity.getNetworkCapabilities(it) }
        if (capabilities?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true) return "ok"
        val wifi = context.applicationContext.getSystemService(WifiManager::class.java)
        if (wifi != null && !wifi.isWifiEnabled) return "off"
        return if (capabilities?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true) "no_internet"
        else "disconnected"
    }

    /**
     * Called about once a minute; returns true when Wi-Fi should be switched off
     * and on now. A due attempt waits while someone is using the tablet.
     */
    fun check(context: Context): Boolean {
        val now = SystemClock.elapsedRealtime()
        val kind = state(context)
        if (kind == "ok") {
            if (outageKind != null) {
                val fixed = attemptedAt > 0 && now - attemptedAt < 3 * 60_000L
                AppUpdates.recordRecovery(context, if (fixed) "wifi_reconnect_ok" else "wifi_restored")
                remember(context, outageStartedAt, System.currentTimeMillis() - outageStartedAt)
            }
            outageKind = null
            attempts = 0
            attemptedAt = 0L
            return false
        }
        if (kind != outageKind) {
            if (outageKind == null) {
                outageSince = now
                outageStartedAt = System.currentTimeMillis()
                attempts = 0
            }
            outageKind = kind
            AppUpdates.recordRecovery(context, "wifi_lost_$kind")
            nextAttemptAt = outageSince + firstDelay(kind)
        }
        if (fixing || !enabled(context) || AppUpdates.callActive || now < nextAttemptAt) return false
        if (!UserPresence.away(context)) return false
        attempts++
        attemptedAt = now
        nextAttemptAt = now + laterDelay(kind, attempts)
        return true
    }

    private fun firstDelay(kind: String) = when (kind) {
        "off" -> 60_000L
        "disconnected" -> 2 * 60_000L
        else -> 10 * 60_000L
    }

    private fun laterDelay(kind: String, attempts: Int): Long {
        val minutes = if (kind == "no_internet") {
            if (attempts == 1) 30L else 120L
        } else when (attempts) {
            1 -> 10L
            2 -> 30L
            else -> 60L
        }
        return minutes * 60_000L
    }

    private const val WEEK_MS = 7 * 24 * 60 * 60 * 1000L

    /** Keeps each ended outage (start, length) for a week, for family to see. */
    private fun remember(context: Context, startedAt: Long, length: Long) {
        if (startedAt <= 0 || length < 0) return
        val now = System.currentTimeMillis()
        val kept = outages(context).filter { it.first > now - WEEK_MS }.takeLast(199) + Pair(startedAt, length)
        prefs(context).edit()
            .putString("outages", kept.joinToString(";") { "${it.first},${it.second}" })
            .apply()
    }

    private fun outages(context: Context): List<Pair<Long, Long>> =
        (prefs(context).getString("outages", "") ?: "").split(';').mapNotNull { entry ->
            val parts = entry.split(',')
            val start = parts.getOrNull(0)?.toLongOrNull()
            val length = parts.getOrNull(1)?.toLongOrNull()
            if (start == null || length == null) null else Pair(start, length)
        }

    /**
     * The last week's Wi-Fi outages for family: how many, their minutes in all,
     * the longest, when the last began, and whether Wi-Fi is down now.
     */
    fun summary(context: Context): Map<String, Any> {
        val now = System.currentTimeMillis()
        val week = outages(context).filter { it.first > now - WEEK_MS }
        val current = outageKind?.let { now - outageStartedAt }
        val lengths = week.map { it.second } + listOfNotNull(current)
        return mapOf(
            "outages" to lengths.size,
            "outageMinutes" to (lengths.sum() / 60_000L).toInt(),
            "longestMinutes" to ((lengths.maxOrNull() ?: 0L) / 60_000L).toInt(),
            "lastOutageAt" to (if (current != null) outageStartedAt else week.lastOrNull()?.first ?: 0L),
            "wifiNow" to state(context),
        )
    }

    /** Records the outcome of a switch: toggled, not_found or locked. */
    fun finished(context: Context, result: String) {
        // Only a switch that happened can take credit for the reconnect.
        if (result != "toggled") attemptedAt = 0L
        AppUpdates.recordRecovery(context, "wifi_reconnect_$result")
    }
}
