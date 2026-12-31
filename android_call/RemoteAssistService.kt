package io.github.quarkli.yorisoi

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Handler
import android.os.Looper
import android.graphics.Bitmap
import android.graphics.Path
import android.graphics.Point
import android.graphics.Rect
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import android.view.Gravity
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import android.widget.Button
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executors
import kotlin.math.roundToInt

class RemoteAssistService : AccessibilityService() {
    private data class Target(val id: Int, val bounds: Rect)
    private data class Frame(val token: Int, val target: Target, val timestamp: Long)
    private var session: String? = null
    private var fullDisplay = false
    private var allowedApps = emptySet<String>()
    private var overlay: Button? = null
    private var screenWake: PowerManager.WakeLock? = null
    private var sequence = 0
    private val recentFrames = ArrayDeque<Frame>()
    private val handler = Handler(Looper.getMainLooper())
    private val expire = Runnable { endSession() }
    private val screenReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == Intent.ACTION_SCREEN_OFF) endSession()
        }
    }

    override fun onCreate() {
        super.onCreate()
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(screenReceiver, IntentFilter(Intent.ACTION_SCREEN_OFF), Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("DEPRECATION")
            registerReceiver(screenReceiver, IntentFilter(Intent.ACTION_SCREEN_OFF))
        }
    }

    override fun onServiceConnected() {
        active = this
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) = Unit

    override fun onInterrupt() {
        endSession()
    }

    override fun onDestroy() {
        if (active === this) active = null
        endSession()
        unregisterReceiver(screenReceiver)
        super.onDestroy()
    }

    private fun canAssist(): Boolean =
        Build.VERSION.SDK_INT >= 34 &&
            getSystemService(PowerManager::class.java)?.isInteractive == true &&
            getSystemService(KeyguardManager::class.java)?.isKeyguardLocked == false

    @Suppress("DEPRECATION")
    private fun currentTarget(): Target? {
        if (!canAssist() || session == null) return null
        val root = rootInActiveWindow ?: return null
        val name = root.packageName?.toString() ?: return null
        if (root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)?.isPassword == true) return null
        if (fullDisplay) {
            if (name.endsWith("permissioncontroller") || name.endsWith("packageinstaller")) return null
            val window = windows.firstOrNull {
                it.id == root.windowId && it.displayId == android.view.Display.DEFAULT_DISPLAY
            } ?: return null
            val size = Point()
            getSystemService(WindowManager::class.java)?.defaultDisplay?.getRealSize(size)
            return if (size.x <= 0 || size.y <= 0) null
                else Target(window.id, Rect(0, 0, size.x, size.y))
        }
        if (name !in allowedApps) return null
        val window = windows.firstOrNull {
            it.id == root.windowId && it.type == AccessibilityWindowInfo.TYPE_APPLICATION &&
                it.displayId == android.view.Display.DEFAULT_DISPLAY
        } ?: return null
        // Do not inject through a keyboard or a system dialog layered over this window.
        if (windows.any { it.layer > window.layer &&
                (it.type == AccessibilityWindowInfo.TYPE_INPUT_METHOD ||
                    it.type == AccessibilityWindowInfo.TYPE_SYSTEM) &&
                it.isActive }) return null
        val bounds = Rect().also(window::getBoundsInScreen)
        return if (bounds.isEmpty) null else Target(window.id, bounds)
    }

    @Suppress("DEPRECATION")
    private fun startSession(id: String, packages: List<String>, label: String, entireScreen: Boolean): Boolean {
        if (!canAssist() || session != null || id.isBlank()) return false
        val manager = getSystemService(WindowManager::class.java) ?: return false
        val stop = Button(this).apply {
            val type = if (entireScreen) "停止整屏協助" else "停止協助"
            text = "$type · ${label.take(20)}"
            setOnClickListener { endSession() }
        }
        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT, WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON,
            android.graphics.PixelFormat.TRANSLUCENT,
        ).apply { gravity = Gravity.TOP or Gravity.END }
        manager.addView(stop, params)
        overlay = stop
        allowedApps = (packages.filter { it.matches(Regex("[A-Za-z][A-Za-z0-9_.]{1,199}")) }
            .filterNot { it == "com.android.settings" || it == "com.android.systemui" ||
                it.endsWith("permissioncontroller") }).toSet() + packageName
        fullDisplay = entireScreen
        session = id
        val duration = 10 * 60 * 1000L
        val power = getSystemService(PowerManager::class.java)
        screenWake = runCatching {
            power?.newWakeLock(PowerManager.SCREEN_DIM_WAKE_LOCK, "$packageName:remote-assist")
                ?.apply { acquire(duration) }
        }.getOrNull()
        handler.postDelayed(expire, duration)
        return true
    }

    private fun endSession(notify: Boolean = true) {
        val previous = session ?: return
        session = null
        fullDisplay = false
        handler.removeCallbacks(expire)
        recentFrames.clear()
        allowedApps = emptySet()
        overlay?.let { runCatching { getSystemService(WindowManager::class.java)?.removeView(it) } }
        overlay = null
        screenWake?.let { if (it.isHeld) runCatching { it.release() } }
        screenWake = null
        if (notify) channel?.invokeMethod("stopped", previous)
    }

    private fun screenshot(id: String, result: MethodChannel.Result) {
        if (session != id || !canAssist()) {
            if (session == id) endSession()
            result.success(null)
            return
        }
        val target = currentTarget()
        if (target == null) {
            result.success(null)
            return
        }
        if (Build.VERSION.SDK_INT < 34) {
            result.success(null)
            return
        }
        val callback = object : TakeScreenshotCallback {
            override fun onSuccess(screenshot: ScreenshotResult) {
                val bytes = runCatching {
                    screenshot.hardwareBuffer.use { buffer ->
                        val bitmap = Bitmap.wrapHardwareBuffer(buffer, screenshot.colorSpace)
                            ?: return@runCatching null
                        try {
                            encodeScreen(bitmap, 1440, 64)?.takeIf { it.size <= 320_000 }
                                ?: encodeScreen(bitmap, 900, 58)
                        } finally {
                            bitmap.recycle()
                        }
                    }
                }.getOrNull()
                mainExecutor.execute {
                    if (bytes == null || bytes.size > 320_000 || session != id || currentTarget() != target) {
                        result.success(null)
                    } else {
                        val token = ++sequence
                        if (recentFrames.size >= 3) recentFrames.removeFirst()
                        recentFrames.addLast(Frame(token, target, SystemClock.elapsedRealtime()))
                        result.success(mapOf("image" to bytes, "frame" to token, "fullDisplay" to fullDisplay))
                    }
                }
            }

            override fun onFailure(errorCode: Int) {
                mainExecutor.execute { result.success(null) }
            }
        }
        if (fullDisplay) {
            takeScreenshot(android.view.Display.DEFAULT_DISPLAY, screenshotExecutor, callback)
        } else {
            takeScreenshotOfWindow(target.id, screenshotExecutor, callback)
        }
    }

    private fun encodeScreen(bitmap: Bitmap, longEdge: Int, quality: Int): ByteArray? {
        val ratio = minOf(1.0, longEdge.toDouble() / maxOf(bitmap.width, bitmap.height))
        val scaled = Bitmap.createScaledBitmap(
            bitmap, maxOf(1, (bitmap.width * ratio).roundToInt()),
            maxOf(1, (bitmap.height * ratio).roundToInt()), true,
        )
        return try {
            ByteArrayOutputStream().use { out ->
                if (scaled.compress(Bitmap.CompressFormat.JPEG, quality, out)) out.toByteArray() else null
            }
        } finally {
            if (scaled !== bitmap) scaled.recycle()
        }
    }

    private fun input(id: String, args: Map<*, *>): Boolean {
        if (id != session) return false
        val frame = recentFrames.firstOrNull { it.token == args["frame"] } ?: return false
        if (SystemClock.elapsedRealtime() - frame.timestamp > 3500 || currentTarget() != frame.target) return false
        if (args["notifications"] == true) return fullDisplay && performGlobalAction(GLOBAL_ACTION_NOTIFICATIONS)
        if (args["back"] == true) return performGlobalAction(GLOBAL_ACTION_BACK)
        val points = listOf("x", "y", "endX", "endY").map {
            (args[it] as? Number)?.toDouble() ?: return false
        }
        if (points.any { it !in 0.0..1.0 }) return false
        val bounds = frame.target.bounds
        if (args["strokes"] != null) {
            return strokeTouches(args["strokes"], bounds)?.let { dispatchStrokes(it, bounds) } ?: false
        }
        val path = Path().apply {
            moveTo((bounds.left + points[0] * (bounds.width() - 1)).toFloat(),
                (bounds.top + points[1] * (bounds.height() - 1)).toFloat())
            if (args["swipe"] == true) lineTo(
                (bounds.left + points[2] * (bounds.width() - 1)).toFloat(),
                (bounds.top + points[3] * (bounds.height() - 1)).toFloat(),
            )
        }
        val duration = if (args["swipe"] == true) 250L else 55L
        return dispatchGesture(GestureDescription.Builder()
            .addStroke(GestureDescription.StrokeDescription(path, 0, duration)).build(), null, null)
    }

    private class Touch(val x: Float, val y: Float, val ms: Long)

    /** Up to two fingers' paths from family, each sample x, y (fractions) and ms; null if malformed. */
    private fun strokeTouches(raw: Any?, bounds: android.graphics.Rect): List<List<Touch>>? {
        val list = raw as? List<*> ?: return null
        if (list.isEmpty() || list.size > 2) return null
        return list.map { stroke ->
            val values = (stroke as? List<*>)?.map { (it as? Number)?.toDouble() ?: return null } ?: return null
            if (values.isEmpty() || values.size % 3 != 0 || values.size > 3 * 40) return null
            var last = 0L
            values.chunked(3).map { (x, y, ms) ->
                if (x !in 0.0..1.0 || y !in 0.0..1.0 || ms !in 0.0..10_000.0 || ms < last) return null
                last = ms.toLong()
                Touch((bounds.left + x * (bounds.width() - 1)).toFloat(),
                    (bounds.top + y * (bounds.height() - 1)).toFloat(), ms.toLong())
            }
        }
    }

    private fun pathOf(touches: List<Touch>): Path = Path().apply {
        moveTo(touches.first().x, touches.first().y)
        touches.drop(1).forEach { lineTo(it.x, it.y) }
    }

    /**
     * Replays family's fingers on the tablet with their timing: a finger held still is a long
     * press; held, then moved, it presses first and then drags (selecting text, moving icons).
     */
    private fun dispatchStrokes(strokes: List<List<Touch>>, bounds: android.graphics.Rect): Boolean {
        if (strokes.size == 2) {
            val gesture = GestureDescription.Builder()
            strokes.forEach { touches ->
                val start = touches.first().ms
                gesture.addStroke(GestureDescription.StrokeDescription(
                    pathOf(touches), start, (touches.last().ms - start).coerceIn(40L, 10_000L)))
            }
            return dispatchGesture(gesture.build(), null, null)
        }
        val touches = strokes.single()
        val slop = maxOf(bounds.width(), bounds.height()) * 0.012f
        val first = touches.first()
        val moved = touches.indexOfFirst { kotlin.math.hypot(it.x - first.x, it.y - first.y) > slop }
        val duration = (touches.last().ms - first.ms).coerceIn(40L, 10_000L)
        val holdMs = if (moved > 0) touches[moved - 1].ms - first.ms else 0L
        if (moved < 0 || holdMs < LONG_PRESS_MS || Build.VERSION.SDK_INT < 26) {
            return dispatchGesture(GestureDescription.Builder()
                .addStroke(GestureDescription.StrokeDescription(pathOf(touches), 0, duration)).build(), null, null)
        }
        val hold = GestureDescription.StrokeDescription(pathOf(listOf(first)), 0, holdMs, true)
        val rest = touches.drop(moved - 1)
        return dispatchGesture(GestureDescription.Builder().addStroke(hold).build(), object : GestureResultCallback() {
            override fun onCompleted(gestureDescription: GestureDescription?) {
                val drag = hold.continueStroke(pathOf(listOf(first) + rest), 0,
                    (rest.last().ms - rest.first().ms).coerceIn(40L, 10_000L), false)
                dispatchGesture(GestureDescription.Builder().addStroke(drag).build(), null, null)
            }
        }, null)
    }

    companion object {
        private const val LONG_PRESS_MS = 350L
        private var active: RemoteAssistService? = null
        private var channel: MethodChannel? = null
        private val screenshotExecutor = Executors.newSingleThreadExecutor()

        fun fullDisplayActive(): Boolean = active?.let { it.session != null && it.fullDisplay } == true

        fun bind(context: Context, messenger: io.flutter.plugin.common.BinaryMessenger) {
            val appContext = context.applicationContext
            channel = MethodChannel(messenger, "yorisoi/remote-assist").apply {
                setMethodCallHandler { call, result ->
                    val service = active
                    try {
                        when (call.method) {
                            "available" -> result.success(service != null && Build.VERSION.SDK_INT >= 34)
                            "begin" -> result.success(service?.startSession(
                                call.argument<String>("session").orEmpty(),
                                call.argument<List<String>>("packages").orEmpty(),
                                call.argument<String>("name").orEmpty(),
                                call.argument<Boolean>("fullDisplay") == true,
                            ) == true)
                            "end" -> {
                                if (service?.session == call.arguments && service != null) service.endSession(false)
                                result.success(null)
                            }
                            "capture" -> if (service == null) result.success(null) else
                                service.screenshot(call.arguments as String, result)
                            "input" -> result.success(service?.input(
                                call.argument<String>("session").orEmpty(), call.arguments as Map<*, *>,
                            ) == true)
                            "settings" -> {
                                appContext.startActivity(android.content.Intent(android.provider.Settings.ACTION_ACCESSIBILITY_SETTINGS)
                                    .addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK))
                                result.success(null)
                            }
                            else -> result.notImplemented()
                        }
                    } catch (_: Exception) {
                        result.error("assist", "Remote assistance operation failed", null)
                    }
                }
            }
        }
    }
}
