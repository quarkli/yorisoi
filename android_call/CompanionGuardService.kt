package io.github.quarkli.yorisoi

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.AccessibilityServiceInfo
import android.app.KeyguardManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Rect
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityManager
import android.view.accessibility.AccessibilityNodeInfo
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
    // Apps shown in a picture-in-picture window at the last check: tapping one brings it back.
    private var pipPackages = emptySet<String>()
    // The home shortcut app to force-stop once the person is back on the home screen.
    private var stopOnReturn: String? = null
    private var stopping: String? = null
    private var stopTries = 0
    private var stopPressed = false

    private val checkWifi = object : Runnable {
        override fun run() {
            handler.postDelayed(this, WIFI_CHECK_MS)
            if (armed(this@CompanionGuardService) && !paused() &&
                WifiKeeper.check(this@CompanionGuardService)) fixWifi(null)
        }
    }
    private val checkRestart = object : Runnable {
        override fun run() {
            handler.postDelayed(this, RESTART_CHECK_MS)
            if (armed(this@CompanionGuardService) && !paused() && DailyRestart.due(this@CompanionGuardService)) {
                restart(null)
            }
        }
    }
    private var restartStep = 0
    private var restartPresses = 0
    private var restartDone: ((String) -> Unit)? = null
    private var restartWake: PowerManager.WakeLock? = null
    private var wifiStep = 0
    private var wifiTurnedOff = false
    private var wifiCandidate = 0
    private var wifiRetries = 0
    private var wifiPressedAt = 0L
    // Whether the last press was to switch Wi-Fi on: while it starts, it still reads off.
    private var wifiPressedOn = false
    private var wifiPanel = false
    private var wifiPressed: String? = null
    private var wifiDone: ((String) -> Unit)? = null
    private var wifiWake: PowerManager.WakeLock? = null

    override fun onServiceConnected() {
        instance = this
        handler.removeCallbacks(checkWifi)
        handler.postDelayed(checkWifi, WIFI_CHECK_MS)
        handler.removeCallbacks(checkRestart)
        handler.postDelayed(checkRestart, RESTART_CHECK_MS)
        DailyRestart.noteBoot(this)
        serviceInfo = serviceInfo.apply {
            eventTypes = eventTypes or AccessibilityEvent.TYPE_WINDOWS_CHANGED
        }
        scheduleForegroundCheck()
    }

    override fun onDestroy() {
        handler.removeCallbacks(checkForeground)
        handler.removeCallbacks(checkWifi)
        handler.removeCallbacks(checkRestart)
        if (WifiKeeper.fixing) finishWifi("not_found")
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
        var inPip = false
        val previousPip = pipPackages
        // System windows include the hardware power menu, keyboards and emergency UI.
        val provider = try {
            pipPackages = visible.filter {
                Build.VERSION.SDK_INT >= 26 && it.type == AccessibilityWindowInfo.TYPE_APPLICATION &&
                    it.isInPictureInPictureMode
            }.mapNotNull { packageOf(it) }.toSet()
            if (foreground?.type != AccessibilityWindowInfo.TYPE_APPLICATION) return
            inPip = Build.VERSION.SDK_INT >= 26 && foreground.isInPictureInPictureMode
            packageOf(foreground)
        } finally {
            visible.forEach { it.recycle() }
        } ?: return

        when {
            provider == packageName -> if (externalOpened) returnedHome()
            provider in SYSTEM_DIALOG_PACKAGES -> Unit
            provider in INSTALLER_PACKAGES && AppUpdates.installationPending(this) -> Unit
            provider in allowedPackages && (externalOpened || SystemClock.elapsedRealtime() < allowUntil) -> {
                externalOpened = true
            }
            // A video app opened from the home screen and shrunk to a small window, then tapped
            // to fill the screen again, is the same app the person chose: let it back.
            inPip || provider in previousPip || provider in pipPackages -> {
                if (!inPip) AppUpdates.recordRecovery(this, "guard_allowed_pip")
                allowedPackages = setOf(provider)
                externalOpened = true
            }
            else -> {
                val reason = when {
                    allowedPackages.isEmpty() -> "unlisted"
                    provider !in allowedPackages -> "other"
                    else -> "late"
                }
                AppUpdates.recordRecovery(this, "guard_home_$reason")
                clearExternalActivity()
                act(GLOBAL_ACTION_HOME)
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun packageOf(window: AccessibilityWindowInfo): String? {
        val root = window.root ?: return null
        return try {
            root.packageName?.toString()
        } finally {
            root.recycle()
        }
    }

    /** Back on the home screen from an app: forget it, and stop it if it came from a shortcut. */
    private fun returnedHome() {
        val target = stopOnReturn
        clearExternalActivity()
        if (target != null && stopsApps(this) && !AppUpdates.callActive) {
            handler.postDelayed({ forceStop(target) }, 400L)
        }
    }

    private fun allowExternalActivity(packages: Set<String>, stop: String? = null) {
        stopOnReturn = stop
        allowedPackages = packages - ANDROID_SETTINGS
        // A large app such as YouTube can take a while to come back after the tablet reclaimed it.
        allowUntil = SystemClock.elapsedRealtime() + 30_000L
        externalOpened = false
    }

    private fun clearExternalActivity() {
        stopOnReturn = null
        allowedPackages = emptySet()
        allowUntil = 0L
        externalOpened = false
    }

    private fun shouldGuard(): Boolean =
        stopping == null && !WifiKeeper.fixing && !DailyRestart.restarting && armed(this) && launcherHealthy() && !paused() &&
            !RemoteAssistService.fullDisplayActive() && isDefaultHome(this) &&
            getSystemService(PowerManager::class.java)?.isInteractive == true &&
            getSystemService(KeyguardManager::class.java)?.isKeyguardLocked == false

    /**
     * Force-stops [target] the only way an app may: its App info page, "Force stop", then
     * the dialog's confirm button. The page shows for about two seconds.
     */
    private fun forceStop(target: String) {
        if (stopping != null || WifiKeeper.fixing || DailyRestart.restarting || !armed(this) || paused() ||
            target == packageName || target == ANDROID_SETTINGS) return
        stopping = target
        stopTries = 0
        stopPressed = false
        val page = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$target"))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_HISTORY or
                Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS or Intent.FLAG_ACTIVITY_NO_ANIMATION)
        try {
            startActivity(page)
        } catch (_: RuntimeException) {
            finishStop("open_failed")
            return
        }
        handler.postDelayed(::stopStep, 500L)
    }

    private fun stopStep() {
        if (stopping == null) return
        stopTries++
        val roots = windows.mapNotNull { window ->
            try {
                window.root?.takeIf { it.packageName?.toString() != packageName }
            } finally {
                window.recycle()
            }
        }
        try {
            if (!stopPressed) {
                val button = roots.firstNotNullOfOrNull { root -> find(root) { forceStopLabel(it) } }
                when {
                    button != null && !clickTarget(button).isEnabled -> finishStop("already")
                    button != null && press(button) -> {
                        stopPressed = true
                        stopTries = 0
                        handler.postDelayed(::stopStep, 400L)
                    }
                    stopTries < 12 -> handler.postDelayed(::stopStep, 400L)
                    else -> finishStop("not_found")
                }
            } else {
                // The confirmation is a standard alert dialog: its positive button.
                val confirm = roots.firstNotNullOfOrNull { root ->
                    find(root) { it.viewIdResourceName == "android:id/button1" }
                }
                when {
                    confirm != null && press(confirm) -> handler.postDelayed({ finishStop("done") }, 300L)
                    stopTries < 10 -> handler.postDelayed(::stopStep, 300L)
                    else -> finishStop("no_confirm")
                }
            }
        } finally {
            roots.forEach { it.recycle() }
        }
    }

    private fun forceStopLabel(node: AccessibilityNodeInfo): Boolean {
        val text = (node.text ?: node.contentDescription)?.toString() ?: return false
        return text.lowercase().filter { it.isLetterOrDigit() } in FORCE_STOP_LABELS
    }

    /** The node that takes the click: the node itself or its nearest clickable ancestor. */
    private fun clickTarget(node: AccessibilityNodeInfo): AccessibilityNodeInfo {
        var target: AccessibilityNodeInfo? = node
        var level = 0
        while (target != null && level < 6) {
            if (target.isClickable) return target
            target = target.parent
            level++
        }
        return node
    }

    private fun finishStop(result: String) {
        if (stopping == null) return
        AppUpdates.recordRecovery(this, "app_stop_$result")
        performGlobalAction(GLOBAL_ACTION_HOME)
        handler.postDelayed({
            stopping = null
            scheduleForegroundCheck()
        }, 500L)
    }

    /** Wakes the screen if needed, opens the power menu and presses "restart". */
    @Suppress("DEPRECATION")
    private fun restart(done: ((String) -> Unit)?) {
        if (WifiKeeper.fixing || DailyRestart.restarting) {
            done?.invoke("busy")
            return
        }
        if (DailyRestart.locked(this)) {
            done?.invoke("locked")
            return
        }
        DailyRestart.restarting = true
        restartDone = done
        restartStep = 0
        restartPresses = 0
        DailyRestart.started(this)
        val power = getSystemService(PowerManager::class.java)
        if (power?.isInteractive != true) {
            restartWake = runCatching {
                power?.newWakeLock(PowerManager.SCREEN_BRIGHT_WAKE_LOCK or PowerManager.ACQUIRE_CAUSES_WAKEUP,
                    "$packageName:restart")?.apply { acquire(30_000L) }
            }.getOrNull()
        }
        handler.postDelayed({
            // The power menu opens over the lock screen too; an unlocked one is surer.
            unlockThen(onLocked = { openPowerMenu() }) { openPowerMenu() }
        }, 1200L)
    }

    private fun openPowerMenu() {
        if (!performGlobalAction(GLOBAL_ACTION_POWER_DIALOG)) {
            finishRestart("menu_missing")
            return
        }
        handler.postDelayed(::restartStep, 1200L)
    }

    /**
     * Runs [then] once the lock screen is out of the way. With no PIN, pattern or
     * password the lock screen is swiped up, as a person would; the screen had
     * just been woken, and nobody was using the tablet.
     */
    private fun unlockThen(attempt: Int = 0, onLocked: () -> Unit, then: () -> Unit) {
        val keyguard = getSystemService(KeyguardManager::class.java)
        if (keyguard?.isKeyguardLocked != true) {
            if (attempt > 0) AppUpdates.recordRecovery(this, "wifi_probe_lock_swiped_$attempt")
            then()
            return
        }
        if (keyguard.isDeviceSecure || attempt >= 3) {
            onLocked()
            return
        }
        val metrics = resources.displayMetrics
        val path = android.graphics.Path().apply {
            moveTo(metrics.widthPixels / 2f, metrics.heightPixels * 0.9f)
            lineTo(metrics.widthPixels / 2f, metrics.heightPixels * 0.3f)
        }
        runCatching {
            dispatchGesture(android.accessibilityservice.GestureDescription.Builder()
                .addStroke(android.accessibilityservice.GestureDescription.StrokeDescription(path, 0L, 300L))
                .build(), null, null)
        }
        handler.postDelayed({ unlockThen(attempt + 1, onLocked, then) }, 1200L)
    }

    private fun restartStep() {
        if (!DailyRestart.restarting) return
        restartStep++
        // The power menu is a system window.
        val roots = windows.mapNotNull { window ->
            try {
                window.root?.takeIf { it.packageName?.toString() != packageName }
            } finally {
                window.recycle()
            }
        }
        try {
            val button = roots.firstNotNullOfOrNull { root -> find(root) { restartButton(it) } }
            when {
                button != null && restartPresses < 3 -> {
                    // Some versions ask to tap once more to confirm.
                    if (press(button)) restartPresses++
                    restartDone?.invoke("restarting")
                    restartDone = null
                    handler.postDelayed(::restartStep, 2500L)
                }
                button == null && restartPresses > 0 -> {
                    // Pressed, and the menu went away: Android is restarting.
                    handler.postDelayed({ finishRestart("no_restart") }, 30_000L)
                }
                restartStep < 6 -> handler.postDelayed(::restartStep, 500L)
                else -> finishRestart(if (restartPresses > 0) "no_restart" else "not_found")
            }
        } finally {
            roots.forEach { it.recycle() }
        }
    }

    private fun restartButton(node: AccessibilityNodeInfo): Boolean {
        val text = (node.text ?: node.contentDescription)?.toString() ?: return false
        val plain = text.lowercase().filter { it.isLetterOrDigit() }
        return plain in RESTART_LABELS
    }

    /** The restart did not happen (still running): close the menu and say why. */
    private fun finishRestart(result: String) {
        if (!DailyRestart.restarting) return
        performGlobalAction(GLOBAL_ACTION_BACK)
        DailyRestart.restarting = false
        runCatching { restartWake?.takeIf { it.isHeld }?.release() }
        restartWake = null
        DailyRestart.failed(this, result)
        restartDone?.invoke(result)
        restartDone = null
        scheduleForegroundCheck()
    }

    /** Wakes the screen if needed, opens Wi-Fi settings and switches Wi-Fi off and on again. */
    @Suppress("DEPRECATION")
    private fun fixWifi(done: ((String) -> Unit)?) {
        if (WifiKeeper.fixing || DailyRestart.restarting) {
            done?.invoke("busy")
            return
        }
        WifiKeeper.fixing = true
        wifiDone = done
        wifiStep = 0
        wifiTurnedOff = false
        wifiCandidate = 0
        wifiRetries = 0
        wifiPanel = false
        wifiPressed = null
        val power = getSystemService(PowerManager::class.java)
        val wake = power?.isInteractive != true
        if (wake) {
            wifiWake = runCatching {
                power?.newWakeLock(PowerManager.SCREEN_BRIGHT_WAKE_LOCK or PowerManager.ACQUIRE_CAUSES_WAKEUP,
                    "$packageName:wifi")?.apply { acquire(30_000L) }
            }.getOrNull()
        }
        handler.postDelayed({
            unlockThen(onLocked = { finishWifi("locked") }) {
                // The internet panel's switch worked on the tablet where the settings page's did not.
                if (!openInternetPanel() && !openWifiSettings()) finishWifi("not_found")
            }
        }, if (wake) 1500L else 0L)
    }

    /**
     * Switches Wi-Fi off, then on, by pressing what looks like its switch and
     * checking with WifiManager that the press worked; on to the next candidate
     * when it did not.
     */
    private fun wifiStep() {
        if (!WifiKeeper.fixing) return
        wifiStep++
        val wifi = applicationContext.getSystemService(android.net.wifi.WifiManager::class.java)
        @Suppress("DEPRECATION") val enabled = wifi?.isWifiEnabled == true
        if (!enabled) wifiTurnedOff = true
        val wanted = wifiTurnedOff
        if (enabled == wanted) {
            // Wi-Fi is on: the second press worked, or it was off and the first did.
            finishWifi("toggled", 1000L)
            return
        }
        if (!enabled && wifiPressed != null && !wifiPressedOn) {
            // Off now; give Android a moment before switching back on.
            AppUpdates.recordRecovery(this, "wifi_probe_used${if (wifiPanel) "_panel" else ""}_${wifiPressed}")
            wifiPressed = null
            wifiStep = 0
            handler.postDelayed(::wifiStep, 1500L)
            return
        }
        if (wifiPressed != null && SystemClock.elapsedRealtime() - wifiPressedAt < 5000L) {
            // Pressed: Wi-Fi takes a moment to switch. Watch it rather than press again.
            handler.postDelayed(::wifiStep, 500L)
            return
        }
        if (wifiPressed != null) {
            // Pressed, and Wi-Fi did not change. Switching back on keeps to the
            // switch that turned it off, retrying it, so Wi-Fi is not left off.
            wifiPressed = null
            if (wifiTurnedOff && wifiRetries < 3) wifiRetries++ else wifiCandidate++
        }
        // Any app window but ours: the Wi-Fi page may be shown by another package.
        // The internet panel is a system window.
        val roots = windows.mapNotNull { window ->
            try {
                if (!wifiPanel && window.type != AccessibilityWindowInfo.TYPE_APPLICATION) null
                else window.root?.takeIf { it.packageName?.toString() != packageName }
            } finally {
                window.recycle()
            }
        }
        try {
            val candidates = roots.flatMap { wifiCandidates(it) }
            if (candidates.isEmpty()) {
                if (wifiStep < 8) {
                    handler.postDelayed(::wifiStep, 500L)
                } else {
                    AppUpdates.recordRecovery(this,
                        if (roots.isEmpty()) "wifi_probe_page_missing" else "wifi_probe_switch_missing")
                    if (!wifiTurnedOff && wifiPanel && openWifiSettings()) return
                    finishWifi("not_found")
                }
                return
            }
            val candidate = candidates.getOrNull(wifiCandidate)
            if (candidate == null) {
                AppUpdates.recordRecovery(this, "wifi_probe_click_failed")
                if (wifiPanel && !wifiTurnedOff && openWifiSettings()) return
                finishWifi("not_found")
                return
            }
            val node = candidate.second
            val pressed = press(node)
            AppUpdates.recordRecovery(this, "wifi_probe_try${if (wifiPanel) "_panel" else ""}_${candidate.first}_" +
                nodeClass(node) + "_" + (if (node.isClickable) "c" else "") + (if (node.isCheckable) "k" else "") +
                (if (node.isChecked) "x" else "") + "_" + if (pressed) "pressed" else "refused")
            wifiPressed = if (pressed) candidate.first else null
            wifiPressedAt = SystemClock.elapsedRealtime()
            wifiPressedOn = wanted
            if (wifiPressed == null) wifiCandidate++
            handler.postDelayed(::wifiStep, if (wifiPressed != null) 500L else 300L)
        } finally {
            roots.forEach { it.recycle() }
        }
    }

    /**
     * What may be the Wi-Fi switch, best first: a switch in the row titled
     * "Wi-Fi" or "使用 Wi-Fi", that row itself, then any switch on the page.
     */
    private fun wifiCandidates(root: AccessibilityNodeInfo): List<Pair<String, AccessibilityNodeInfo>> {
        val out = ArrayList<Pair<String, AccessibilityNodeInfo>>()
        fun add(kind: String, node: AccessibilityNodeInfo) {
            if (out.none { it.second == node } && out.size < 8) out.add(Pair(kind, node))
        }
        val titles = findAll(root) { wifiTitle(it) }
        for (title in titles) {
            var row: AccessibilityNodeInfo? = title.parent
            for (level in 0 until 4) {
                val current = row ?: break
                find(current) { it.isCheckable }?.let { add("switch", it) }
                row = current.parent
            }
        }
        for (title in titles) {
            var row: AccessibilityNodeInfo? = title
            for (level in 0 until 4) {
                val current = row ?: break
                if (current.isClickable) {
                    add("row", current)
                    break
                }
                row = current.parent
            }
        }
        if (titles.isEmpty()) {
            // Not airplane mode, hotspot or mobile data, which can sit on the same page.
            findAll(root) { it.isCheckable || it.className?.toString()?.endsWith("Switch") == true }
                .filter { !otherSwitch(it) }
                .forEach { add("any", it) }
        }
        return out
    }

    /** Android's internet panel, with its own Wi-Fi switch. */
    private fun openInternetPanel(): Boolean {
        if (Build.VERSION.SDK_INT < 29) return false
        val opened = runCatching {
            startActivity(Intent(Settings.Panel.ACTION_INTERNET_CONNECTIVITY).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        }.isSuccess
        if (!opened) return false
        AppUpdates.recordRecovery(this, "wifi_probe_panel_opened")
        wifiPanel = true
        wifiCandidate = 0
        wifiRetries = 0
        wifiPressed = null
        wifiStep = 0
        handler.postDelayed(::wifiStep, 1500L)
        return true
    }

    /** Wi-Fi settings, when the internet panel is missing or its switch did nothing. */
    private fun openWifiSettings(): Boolean {
        if (wifiPanel) performGlobalAction(GLOBAL_ACTION_BACK)
        val opened = runCatching {
            startActivity(Intent(Settings.ACTION_WIFI_SETTINGS)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_HISTORY))
        }.isSuccess
        if (!opened) return false
        AppUpdates.recordRecovery(this, "wifi_probe_settings_opened")
        wifiPanel = false
        wifiCandidate = 0
        wifiRetries = 0
        wifiPressed = null
        wifiStep = 0
        handler.postDelayed(::wifiStep, 1500L)
        return true
    }

    private fun nodeClass(node: AccessibilityNodeInfo): String =
        (node.className?.toString()?.substringAfterLast('.') ?: "none").lowercase().filter { it in 'a'..'z' }.take(20)
            .ifEmpty { "none" }

    private fun findAll(
        node: AccessibilityNodeInfo,
        depth: Int = 0,
        out: MutableList<AccessibilityNodeInfo> = ArrayList(),
        match: (AccessibilityNodeInfo) -> Boolean,
    ): List<AccessibilityNodeInfo> {
        if (match(node)) out.add(node)
        if (depth > 60 || out.size >= 12) return out
        for (i in 0 until node.childCount) {
            val child = node.getChild(i) ?: continue
            findAll(child, depth + 1, out, match)
        }
        return out
    }

    private fun otherSwitch(node: AccessibilityNodeInfo): Boolean {
        var row: AccessibilityNodeInfo? = node
        for (level in 0 until 4) {
            val current = row ?: break
            val texts = findAll(current) { it.text != null || it.contentDescription != null }
                .joinToString(" ") { ((it.text ?: it.contentDescription) ?: "").toString().lowercase() }
            if (OTHER_SWITCHES.any { it in texts }) return true
            row = current.parent
        }
        return false
    }

    private fun wifiTitle(node: AccessibilityNodeInfo): Boolean {
        val text = (node.text ?: node.contentDescription)?.toString() ?: return false
        val plain = text.lowercase().filter { it.isLetterOrDigit() }
        return plain == "wifi" || plain == "使用wifi"
    }

    /** Clicks the node, or the nearest ancestor that takes the click. */
    private fun press(node: AccessibilityNodeInfo): Boolean {
        var target: AccessibilityNodeInfo? = node
        var level = 0
        while (target != null && level < 6) {
            if ((target.isClickable || target === node) &&
                target.performAction(AccessibilityNodeInfo.ACTION_CLICK)) return true
            target = target.parent
            level++
        }
        return false
    }

    private fun finishWifi(result: String, settle: Long = 0L) {
        val done = wifiDone
        wifiDone = null
        handler.postDelayed({
            if (wifiPanel) performGlobalAction(GLOBAL_ACTION_BACK)
            performGlobalAction(GLOBAL_ACTION_HOME)
            handler.postDelayed({
                WifiKeeper.fixing = false
                runCatching { wifiWake?.takeIf { it.isHeld }?.release() }
                wifiWake = null
                WifiKeeper.finished(this, result)
                done?.invoke(result)
                scheduleForegroundCheck()
            }, 600L)
        }, settle)
    }

    /** Depth-first search; the caller owns only the returned node, which is not recycled here. */
    private fun find(node: AccessibilityNodeInfo, depth: Int = 0,
                     match: (AccessibilityNodeInfo) -> Boolean): AccessibilityNodeInfo? {
        if (match(node)) return node
        if (depth > 60) return null
        for (i in 0 until node.childCount) {
            val child = node.getChild(i) ?: continue
            find(child, depth + 1, match)?.let { return it }
        }
        return null
    }

    /**
     * Closes the notification shade, only while it is open: closing system dialogs also
     * cancels a swipe home or back in progress, so it must not run on every window change.
     */
    private fun dismissShade(): Boolean =
        Build.VERSION.SDK_INT >= 31 &&
            systemActions.any { it.id == GLOBAL_ACTION_DISMISS_NOTIFICATION_SHADE } &&
            shadeOpen() &&
            act(GLOBAL_ACTION_DISMISS_NOTIFICATION_SHADE)

    /** Whether a System UI panel covers a large part of the screen: the shade or quick settings. */
    @Suppress("DEPRECATION")
    private fun shadeOpen(): Boolean {
        val screen = resources.displayMetrics
        val visible = try { windows } catch (_: RuntimeException) { return false }
        return try {
            visible.any { window ->
                if (window.type != AccessibilityWindowInfo.TYPE_SYSTEM) return@any false
                val bounds = Rect().also(window::getBoundsInScreen)
                bounds.height() > screen.heightPixels / 3 && bounds.width() > screen.widthPixels / 3 &&
                    packageOf(window) == "com.android.systemui"
            }
        } finally {
            visible.forEach { it.recycle() }
        }
    }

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
        private const val WIFI_CHECK_MS = 60 * 1000L
        private const val RESTART_CHECK_MS = 5 * 60 * 1000L
        private val FORCE_STOP_LABELS = setOf("強制停止", "强行停止", "强制停止", "強制結束", "forcestop")
        private val RESTART_LABELS = setOf("重新啟動", "重新開機", "重启", "重新启动", "restart", "reboot")
        private val OTHER_SWITCHES = listOf("飛航", "飞行", "airplane", "熱點", "热点", "hotspot", "行動數據", "移动数据",
            "mobile data", "藍牙", "蓝牙", "bluetooth")
        private var instance: CompanionGuardService? = null
        private var pausedUntil = 0L
        private var launcherHealthyUntil = 0L

        fun reportLauncherHealthy() {
            launcherHealthyUntil = SystemClock.elapsedRealtime() + 20_000L
            instance?.scheduleForegroundCheck()
        }

        fun launcherHealthy() = SystemClock.elapsedRealtime() < launcherHealthyUntil

        fun clearLauncherHealth() {
            // The app the person opened stays allowed: the home can be rebuilt behind it.
            launcherHealthyUntil = 0L
        }

        fun allowPortalActivity(vararg packages: String) {
            instance?.allowExternalActivity(packages.toSet())
        }

        /** A home shortcut opened [packageName]: it is stopped when the person returns home. */
        fun allowShortcutApp(packageName: String) {
            instance?.allowExternalActivity(setOf(packageName), stop = packageName)
        }

        fun companionWindowFocused() {
            val guard = instance ?: return
            if (guard.externalOpened) guard.returnedHome()
        }

        fun stopsApps(context: Context) = preferences(context).getBoolean("stop_apps", true)

        fun setStopsApps(context: Context, enabled: Boolean) {
            preferences(context).edit().putBoolean("stop_apps", enabled).apply()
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

        /** Restarts the tablet now for the settings page: restarting, locked, not_found, menu_missing, busy or unavailable. */
        fun restartNow(context: Context, done: (String) -> Unit) {
            val guard = instance
            if (guard == null || !armed(context)) done("unavailable") else guard.restart(done)
        }

        /** Switches Wi-Fi off and on now for the settings page. */
        fun fixWifiNow(context: Context, done: (String) -> Unit) {
            val guard = instance
            if (guard == null || !armed(context)) done("unavailable") else guard.fixWifi(done)
        }

        fun status(context: Context): Map<String, Boolean> = mapOf(
            "wifiKeeper" to WifiKeeper.enabled(context),
            "dailyRestart" to DailyRestart.enabled(context),
            "stopApps" to stopsApps(context),
            "restartLocked" to DailyRestart.locked(context),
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
