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

    private val checkCleaning = object : Runnable {
        override fun run() {
            handler.postDelayed(this, CLEAN_CHECK_MS)
            if (cleanable() && BackgroundCleaner.due(this@CompanionGuardService)) clean(null)
        }
    }
    private val checkWifi = object : Runnable {
        override fun run() {
            handler.postDelayed(this, WIFI_CHECK_MS)
            if (armed(this@CompanionGuardService) && !paused() &&
                WifiKeeper.check(this@CompanionGuardService)) fixWifi(null)
        }
    }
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
    private var cleanStep = 0
    private var cleanSwipes = 0
    private var cleanClosed = 0
    private var cleanDone: ((String) -> Unit)? = null

    override fun onServiceConnected() {
        instance = this
        handler.removeCallbacks(checkCleaning)
        handler.postDelayed(checkCleaning, CLEAN_CHECK_MS)
        handler.removeCallbacks(checkWifi)
        handler.postDelayed(checkWifi, WIFI_CHECK_MS)
        serviceInfo = serviceInfo.apply {
            eventTypes = eventTypes or AccessibilityEvent.TYPE_WINDOWS_CHANGED
        }
        scheduleForegroundCheck()
    }

    override fun onDestroy() {
        handler.removeCallbacks(checkForeground)
        handler.removeCallbacks(checkCleaning)
        handler.removeCallbacks(checkWifi)
        if (BackgroundCleaner.cleaning) finishCleaning("no_recents")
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
        !BackgroundCleaner.cleaning && !WifiKeeper.fixing && armed(this) && launcherHealthy() && !paused() &&
            !RemoteAssistService.fullDisplayActive() && isDefaultHome(this) &&
            getSystemService(PowerManager::class.java)?.isInteractive == true &&
            getSystemService(KeyguardManager::class.java)?.isKeyguardLocked == false

    private fun cleanable(): Boolean =
        armed(this) && !paused() && isDefaultHome(this) && !RemoteAssistService.fullDisplayActive() &&
            getSystemService(PowerManager::class.java)?.isInteractive == true &&
            getSystemService(KeyguardManager::class.java)?.isKeyguardLocked == false

    /** Opens recents and presses the system's "clear all", then returns home. */
    private fun clean(done: ((String) -> Unit)?) {
        if (BackgroundCleaner.cleaning || WifiKeeper.fixing) {
            done?.invoke("busy")
            return
        }
        BackgroundCleaner.cleaning = true
        cleanDone = done
        cleanStep = 0
        cleanSwipes = 0
        cleanClosed = 0
        if (!performGlobalAction(GLOBAL_ACTION_RECENTS)) {
            finishCleaning("no_recents")
            return
        }
        handler.postDelayed(::cleanStep, 700L)
    }

    private fun cleanStep() {
        if (!BackgroundCleaner.cleaning) return
        cleanStep++
        val roots = windows.mapNotNull { window ->
            try {
                if (window.type != AccessibilityWindowInfo.TYPE_APPLICATION) null
                else window.root?.takeIf { it.packageName?.toString() != packageName }
            } finally {
                window.recycle()
            }
        }
        try {
            if (roots.isEmpty()) {
                // Recents did not come up over the companion home.
                if (cleanStep >= 4) finishCleaning("no_recents") else handler.postDelayed(::cleanStep, 400L)
                return
            }
            val button = roots.firstNotNullOfOrNull { find(it) { node -> clearAll(node) } }
            if (button != null && onScreen(button)) {
                // The launcher may report the button as not visible while it is on screen and
                // refuse a click: tap it where it is, as a finger would.
                if (cleanSwipes > 0) AppUpdates.recordRecovery(this, "background_probe_swiped_$cleanSwipes")
                val visible = button.isVisibleToUser
                val tapped = tap(button)
                AppUpdates.recordRecovery(this, "background_probe_tap_${if (visible) "visible" else "hidden"}_" +
                    if (tapped) "sent" else "refused")
                finishCleaning(if (tapped) "cleared" else "not_found", if (tapped) 1200L else 0L)
                return
            }
            if (button != null && cleanSwipes == 0 && cleanClosed < 60 && cleanStep < 30) {
                // Each card offers a "close" action; closing them all needs no button in view.
                val closed = roots.sumOf { closeCards(it) }
                if (closed > 0) {
                    cleanClosed += closed
                    handler.postDelayed(::cleanStep, 900L)
                    return
                }
            }
            if (cleanClosed > 0) {
                AppUpdates.recordRecovery(this, "background_probe_closed_${minOf(cleanClosed, 99)}")
                finishCleaning("cleared", 600L)
                return
            }
            if (button != null && (cleanSwipes == 6 || cleanSwipes == 12)) {
                AppUpdates.recordRecovery(this, "background_probe_at${cleanSwipes}_${where(button)}")
            }
            if (button != null && cleanSwipes < 12) {
                // Out of view at the end of the cards: swipe the cards along, as a person would,
                // first towards the oldest (rightwards), then the other way.
                swipeRecents(cleanSwipes < 6)
                cleanSwipes++
                handler.postDelayed(::cleanStep, 700L)
                return
            }
            if (button != null) {
                val visible = button.isVisibleToUser
                if (visible && cleanSwipes > 0) AppUpdates.recordRecovery(this, "background_probe_swiped_$cleanSwipes")
                val pressed = press(button)
                AppUpdates.recordRecovery(this, "background_probe_try_${if (visible) "visible" else "hidden"}_" +
                    if (pressed) "pressed" else "refused")
                finishCleaning(if (pressed) "cleared" else "not_found", if (pressed) 900L else 0L)
                return
            }
            if (roots.any { root -> find(root) { label(it) in EMPTY_LABELS } != null }) {
                finishCleaning("empty")
                return
            }
            // "Clear all" sits past the last card; scroll the list towards it.
            val list = roots.firstNotNullOfOrNull { find(it) { node -> node.isScrollable } }
            val scrolled = list != null && (list.performAction(AccessibilityNodeInfo.ACTION_SCROLL_FORWARD) ||
                list.performAction(AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD))
            if (cleanStep >= 16 || (list == null && cleanStep >= 4) || (!scrolled && button == null && cleanStep >= 6)) {
                AppUpdates.recordRecovery(this, when {
                    button != null -> "background_probe_button_hidden"
                    list == null -> "background_probe_no_list"
                    else -> "background_probe_no_button"
                })
                finishCleaning("not_found")
            } else {
                handler.postDelayed(::cleanStep, if (scrolled) 350L else 400L)
            }
        } finally {
            roots.forEach { it.recycle() }
        }
    }

    /** Performs each recents card's close action; returns how many took it. */
    private fun closeCards(root: AccessibilityNodeInfo): Int {
        var closed = 0
        findAll(root) { node ->
            node.actionList.any { action -> action.label?.toString()?.trim()?.lowercase() in CLOSE_LABELS }
        }.forEach { node ->
            val action = node.actionList.first { it.label?.toString()?.trim()?.lowercase() in CLOSE_LABELS }
            if (node.performAction(action.id)) closed++
        }
        return closed
    }

    /** Where a node's left and right edges are, in tenths of the screen width (m = negative). */
    private fun where(node: AccessibilityNodeInfo): String {
        val bounds = android.graphics.Rect()
        node.getBoundsInScreen(bounds)
        if (bounds.isEmpty) return "empty"
        val width = resources.displayMetrics.widthPixels.coerceAtLeast(1)
        fun tenth(x: Int): String {
            val value = Math.floorDiv(x * 10, width).coerceIn(-9, 19)
            return if (value < 0) "m${-value}" else "$value"
        }
        return "${tenth(bounds.left)}_${tenth(bounds.right)}"
    }

    /** Wholly on the screen, so a tap lands on it. */
    private fun onScreen(node: AccessibilityNodeInfo): Boolean {
        val bounds = android.graphics.Rect()
        node.getBoundsInScreen(bounds)
        val metrics = resources.displayMetrics
        return !bounds.isEmpty && bounds.left >= 0 && bounds.top >= 0 &&
            bounds.right <= metrics.widthPixels && bounds.bottom <= metrics.heightPixels
    }

    private fun tap(node: AccessibilityNodeInfo): Boolean {
        val bounds = android.graphics.Rect()
        node.getBoundsInScreen(bounds)
        val path = android.graphics.Path().apply { moveTo(bounds.exactCenterX(), bounds.exactCenterY()) }
        return runCatching {
            dispatchGesture(android.accessibilityservice.GestureDescription.Builder()
                .addStroke(android.accessibilityservice.GestureDescription.StrokeDescription(path, 0L, 60L))
                .build(), null, null)
        }.getOrDefault(false)
    }

    private fun swipeRecents(rightwards: Boolean) {
        val metrics = resources.displayMetrics
        val y = metrics.heightPixels * 0.45f
        val (from, to) = if (rightwards) Pair(0.2f, 0.85f) else Pair(0.8f, 0.15f)
        val path = android.graphics.Path().apply {
            moveTo(metrics.widthPixels * from, y)
            lineTo(metrics.widthPixels * to, y)
        }
        runCatching {
            dispatchGesture(android.accessibilityservice.GestureDescription.Builder()
                .addStroke(android.accessibilityservice.GestureDescription.StrokeDescription(path, 0L, 220L))
                .build(), null, null)
        }
    }

    private fun finishCleaning(result: String, settle: Long = 0L) {
        val done = cleanDone
        cleanDone = null
        handler.postDelayed({
            performGlobalAction(GLOBAL_ACTION_HOME)
            handler.postDelayed({
                BackgroundCleaner.cleaning = false
                BackgroundCleaner.finished(this, result)
                done?.invoke(result)
                scheduleForegroundCheck()
            }, 600L)
        }, settle)
    }

    /** Wakes the screen if needed, opens Wi-Fi settings and switches Wi-Fi off and on again. */
    @Suppress("DEPRECATION")
    private fun fixWifi(done: ((String) -> Unit)?) {
        if (BackgroundCleaner.cleaning || WifiKeeper.fixing) {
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
            if (getSystemService(KeyguardManager::class.java)?.isKeyguardLocked != false) {
                finishWifi("locked")
                return@postDelayed
            }
            // The internet panel's switch worked on the tablet where the settings page's did not.
            if (!openInternetPanel() && !openWifiSettings()) finishWifi("not_found")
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

    private fun clearAll(node: AccessibilityNodeInfo): Boolean {
        val text = label(node).filter { it.isLetterOrDigit() }
        return text.isNotEmpty() && CLEAR_LABELS.any { text == it.filter { c -> c.isLetterOrDigit() } }
    }

    private fun label(node: AccessibilityNodeInfo): String =
        (node.text ?: node.contentDescription)?.toString()?.trim()?.lowercase().orEmpty()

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
        private const val CLEAN_CHECK_MS = 2 * 60 * 1000L
        private const val WIFI_CHECK_MS = 60 * 1000L
        private val CLOSE_LABELS = setOf("關閉", "关闭", "close", "dismiss", "移除", "remove", "關閉應用程式", "close app")
        private val OTHER_SWITCHES = listOf("飛航", "飞行", "airplane", "熱點", "热点", "hotspot", "行動數據", "移动数据",
            "mobile data", "藍牙", "蓝牙", "bluetooth")
        private val CLEAR_LABELS = setOf(
            "全部清除", "清除全部", "全部關閉", "關閉全部", "全部清除應用程式", "clear all", "close all",
        )
        private val EMPTY_LABELS = setOf(
            "沒有最近使用的項目", "最近沒有任何項目", "沒有最近使用的應用程式", "no recent items",
        )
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

        /** Clears recents now for the settings page; reports cleared, empty, not_found, no_recents or unavailable. */
        fun cleanNow(context: Context, done: (String) -> Unit) {
            val guard = instance
            if (guard == null || !armed(context)) done("unavailable") else guard.clean(done)
        }

        /** Switches Wi-Fi off and on now for the settings page. */
        fun fixWifiNow(context: Context, done: (String) -> Unit) {
            val guard = instance
            if (guard == null || !armed(context)) done("unavailable") else guard.fixWifi(done)
        }

        fun status(context: Context): Map<String, Boolean> = mapOf(
            "wifiKeeper" to WifiKeeper.enabled(context),
            "cleanBackground" to BackgroundCleaner.enabled(context),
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
