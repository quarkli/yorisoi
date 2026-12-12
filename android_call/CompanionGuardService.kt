package io.github.quarkli.yorisoi

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.AccessibilityServiceInfo
import android.app.KeyguardManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.SystemClock
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityManager

/** Guards Android Settings while keeping system recovery controls available. */
class CompanionGuardService : AccessibilityService() {
    private var lastAction = 0L

    override fun onServiceConnected() {
        instance = this
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    override fun onInterrupt() = Unit

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null || !shouldGuard()) return
        if (event.eventType == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED &&
            event.packageName?.toString() == ANDROID_SETTINGS) {
            val root = rootInActiveWindow ?: return
            @Suppress("DEPRECATION")
            val isSettings = try {
                root.packageName?.toString() == ANDROID_SETTINGS
            } finally {
                root.recycle()
            }
            if (isSettings) act(GLOBAL_ACTION_HOME)
        }
    }

    private fun shouldGuard(): Boolean =
        armed(this) && launcherHealthy() && !paused() &&
            !RemoteAssistService.fullDisplayActive() && isDefaultHome(this) &&
            getSystemService(KeyguardManager::class.java)?.isKeyguardLocked == false

    private fun act(action: Int): Boolean {
        val now = SystemClock.elapsedRealtime()
        if (now - lastAction < 200) return false
        lastAction = now
        return performGlobalAction(action)
    }

    companion object {
        private const val ANDROID_SETTINGS = "com.android.settings"
        private const val PAUSE_MS = 5 * 60 * 1000L
        private var instance: CompanionGuardService? = null
        private var pausedUntil = 0L
        private var launcherHealthyUntil = 0L

        fun reportLauncherHealthy() {
            launcherHealthyUntil = SystemClock.elapsedRealtime() + 20_000L
        }

        fun launcherHealthy() = SystemClock.elapsedRealtime() < launcherHealthyUntil

        fun clearLauncherHealth() {
            launcherHealthyUntil = 0L
        }

        private fun preferences(context: Context) =
            context.getSharedPreferences("companion_guard", Context.MODE_PRIVATE)

        fun armed(context: Context) = preferences(context).getBoolean("armed", false)

        private fun paused() = SystemClock.elapsedRealtime() < pausedUntil

        @Suppress("DEPRECATION")
        private fun isDefaultHome(context: Context): Boolean {
            val home = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME)
            return context.packageManager.resolveActivity(home, PackageManager.MATCH_DEFAULT_ONLY)
                ?.activityInfo?.packageName == context.packageName
        }

        private fun authorized(context: Context): Boolean {
            val manager = context.getSystemService(AccessibilityManager::class.java) ?: return false
            val component = ComponentName(context, CompanionGuardService::class.java)
            return manager.getEnabledAccessibilityServiceList(AccessibilityServiceInfo.FEEDBACK_ALL_MASK).any {
                val info = it.resolveInfo.serviceInfo
                ComponentName(info.packageName, info.name) == component
            }
        }

        fun canReturnHome(context: Context): Boolean =
            instance != null && isDefaultHome(context)

        fun returnHomeForInvitation(context: Context): Boolean {
            if (!canReturnHome(context) ||
                context.getSystemService(android.os.PowerManager::class.java)?.isInteractive != true ||
                context.getSystemService(KeyguardManager::class.java)?.isKeyguardLocked != false) return false
            return instance?.act(GLOBAL_ACTION_HOME) == true
        }

        fun status(context: Context): Map<String, Boolean> = mapOf(
            "defaultHome" to isDefaultHome(context),
            "serviceEnabled" to authorized(context),
            "connected" to (instance != null),
            "armed" to armed(context),
            "paused" to paused(),
        )

        fun enable(context: Context): Boolean {
            if (!isDefaultHome(context) || instance == null || !authorized(context)) return false
            pausedUntil = 0L
            return preferences(context).edit().putBoolean("armed", true).commit()
        }

        fun maintenance(enable: Boolean) {
            pausedUntil = if (enable) SystemClock.elapsedRealtime() + PAUSE_MS else 0L
        }

        fun exit(context: Context) {
            check(preferences(context).edit().putBoolean("armed", false).commit())
            pausedUntil = 0L
            instance?.disableSelf()
        }
    }
}
