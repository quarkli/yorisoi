package io.github.quarkli.yorisoi

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.AccessibilityServiceInfo
import android.app.KeyguardManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityManager
import android.view.accessibility.AccessibilityWindowInfo

/** Returns unauthorized foreground activities to the companion home while the launcher is healthy. */
class CompanionGuardService : AccessibilityService() {
    private val handler = Handler(Looper.getMainLooper())
    private var foregroundCheckQueued = false
    private val checkForeground = Runnable {
        foregroundCheckQueued = false
        guardForeground()
    }
    private var lastActionAt = 0L
    private var lastAction = 0
    private var allowedPackages = emptySet<String>()
    private var allowUntil = 0L
    private var externalOpened = false

    override fun onServiceConnected() {
        instance = this
        serviceInfo = serviceInfo.apply {
            eventTypes = eventTypes or AccessibilityEvent.TYPE_WINDOWS_CHANGED
        }
        scheduleForegroundCheck()
    }

    override fun onDestroy() {
        handler.removeCallbacks(checkForeground)
        if (instance === this) instance = null
        super.onDestroy()
    }

    override fun onInterrupt() = Unit

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null || !shouldGuard()) return
        dismissShade()
        scheduleForegroundCheck()
    }

    override fun onSystemActionsChanged() {
        if (!shouldGuard()) return
        dismissShade()
        scheduleForegroundCheck()
    }

    private fun scheduleForegroundCheck() {
        if (foregroundCheckQueued) return
        foregroundCheckQueued = true
        handler.postDelayed(checkForeground, 180L)
    }

    @Suppress("DEPRECATION")
    private fun guardForeground() {
        if (!shouldGuard() || dismissShade()) return
        val visible = windows
        val foreground = visible.firstOrNull { it.isActive } ?: visible.firstOrNull { it.isFocused }
        // System windows include the hardware power menu, keyboards and emergency UI.
        val provider = try {
            if (foreground?.type != AccessibilityWindowInfo.TYPE_APPLICATION) return
            val root = foreground.root ?: return
            try {
                root.packageName?.toString()
            } finally {
                root.recycle()
            }
        } finally {
            visible.forEach { it.recycle() }
        } ?: return

        when {
            provider == packageName -> if (externalOpened) clearExternalActivity()
            provider in SYSTEM_DIALOG_PACKAGES -> Unit
            provider in INSTALLER_PACKAGES && AppUpdates.installationPending(this) -> Unit
            provider in allowedPackages && (externalOpened || SystemClock.elapsedRealtime() < allowUntil) -> {
                externalOpened = true
            }
            else -> {
                clearExternalActivity()
                act(GLOBAL_ACTION_HOME)
            }
        }
    }

    private fun allowExternalActivity(packages: Set<String>) {
        allowedPackages = packages - ANDROID_SETTINGS
        allowUntil = SystemClock.elapsedRealtime() + 8_000L
        externalOpened = false
    }

    private fun clearExternalActivity() {
        allowedPackages = emptySet()
        allowUntil = 0L
        externalOpened = false
    }

    private fun shouldGuard(): Boolean =
        armed(this) && launcherHealthy() && !paused() &&
            !RemoteAssistService.fullDisplayActive() && isDefaultHome(this) &&
            getSystemService(PowerManager::class.java)?.isInteractive == true &&
            getSystemService(KeyguardManager::class.java)?.isKeyguardLocked == false

    private fun dismissShade(): Boolean =
        Build.VERSION.SDK_INT >= 31 &&
            systemActions.any { it.id == GLOBAL_ACTION_DISMISS_NOTIFICATION_SHADE } &&
            act(GLOBAL_ACTION_DISMISS_NOTIFICATION_SHADE)

    private fun act(action: Int): Boolean {
        val now = SystemClock.elapsedRealtime()
        if (action == lastAction && now - lastActionAt < 250L) return false
        lastAction = action
        lastActionAt = now
        return performGlobalAction(action)
    }

    companion object {
        private const val ANDROID_SETTINGS = "com.android.settings"
        private val SYSTEM_DIALOG_PACKAGES = setOf(
            "android", "com.android.systemui",
            "com.android.permissioncontroller", "com.google.android.permissioncontroller",
            "com.android.emergency", "com.android.phone",
        )
        private val INSTALLER_PACKAGES = setOf(
            "com.android.packageinstaller", "com.google.android.packageinstaller",
            "com.android.permissioncontroller", "com.google.android.permissioncontroller",
        )
        private const val PAUSE_MS = 5 * 60 * 1000L
        private var instance: CompanionGuardService? = null
        private var pausedUntil = 0L
        private var launcherHealthyUntil = 0L

        fun reportLauncherHealthy() {
            launcherHealthyUntil = SystemClock.elapsedRealtime() + 20_000L
            instance?.scheduleForegroundCheck()
        }

        fun launcherHealthy() = SystemClock.elapsedRealtime() < launcherHealthyUntil

        fun clearLauncherHealth() {
            launcherHealthyUntil = 0L
            instance?.clearExternalActivity()
        }

        fun allowPortalActivity(vararg packages: String) {
            instance?.allowExternalActivity(packages.toSet())
        }

        fun companionWindowFocused() {
            val guard = instance ?: return
            if (guard.externalOpened) guard.clearExternalActivity()
        }

        private fun preferences(context: Context) =
            context.getSharedPreferences("companion_guard", Context.MODE_PRIVATE)

        fun armed(context: Context) = preferences(context).getBoolean("armed", false)

        fun guardsDefaultHome(context: Context) = armed(context) && isDefaultHome(context)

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
            val enabled = preferences(context).edit().putBoolean("armed", true).commit()
            if (enabled) instance?.scheduleForegroundCheck()
            return enabled
        }

        fun maintenance(enable: Boolean) {
            pausedUntil = if (enable) SystemClock.elapsedRealtime() + PAUSE_MS else 0L
            if (enable) instance?.clearExternalActivity()
            else instance?.scheduleForegroundCheck()
        }

        fun exit(context: Context) {
            check(preferences(context).edit().putBoolean("armed", false).commit())
            pausedUntil = 0L
            instance?.disableSelf()
        }
    }
}
