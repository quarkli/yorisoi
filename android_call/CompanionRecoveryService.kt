package io.github.quarkli.yorisoi

import android.app.ActivityManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Message
import android.os.Messenger
import android.os.PowerManager
import android.os.Process
import android.os.SystemClock
import android.util.AtomicFile
import android.util.Log
import java.io.File

/** Watches the companion process from a separate Android process. It never starts Flutter. */
class CompanionRecoveryService : Service() {
    private data class Heartbeat(
        val pid: Int,
        val receivedAt: Long,
        val launcherWaiting: Boolean,
        val recoveryProtected: Boolean,
        val relayOnline: Boolean,
        val relayExpected: Boolean,
    )

    private val handler = Handler(Looper.getMainLooper())
    private var heartbeat: Heartbeat? = null
    private var unhealthySince: Long? = null
    private var requestedRestartOf: Int? = null
    private var notifiedWaitingOf: Int? = null
    private var lastRestart: Long? = null
    /** When the relay was first seen up while the companion stayed off it. */
    private var relayHealthySince: Long? = null
    private var lastHealthCheck = 0L
    private var healthChecking = false
    private var rollingBack = false

    private val messenger = Messenger(Handler(Looper.getMainLooper()) { message ->
        if (message.what != REPORT || message.sendingUid != Process.myUid() || message.arg1 <= 0) {
            return@Handler false
        }
        val previous = heartbeat
        heartbeat = Heartbeat(
            pid = message.arg1,
            receivedAt = SystemClock.uptimeMillis(),
            launcherWaiting = message.arg2 and LAUNCHER_WAITING != 0,
            recoveryProtected = message.arg2 and RECOVERY_PROTECTED != 0,
            relayOnline = message.arg2 and RELAY_ONLINE != 0,
            relayExpected = message.arg2 and RELAY_EXPECTED != 0,
        )
        if (previous?.pid != message.arg1) {
            unhealthySince = null
            requestedRestartOf = null
            notifiedWaitingOf = null
            record("companion_process_heartbeat")
            getSystemService(NotificationManager::class.java)?.notify(
                NOTIFICATION_ID, notification(needsAttention = false),
            )
        }
        true
    })

    private val check = object : Runnable {
        override fun run() {
            checkCompanion()
            checkRelay()
            handler.postDelayed(this, CHECK_MS)
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val preferences = getSharedPreferences("companion_recovery_state", MODE_PRIVATE)
        val previous = preferences.getLong("lastRestart", -1)
        lastRestart = previous.takeIf { it in 0..SystemClock.elapsedRealtime() }
        startForeground(NOTIFICATION_ID, notification(needsAttention = requestedRestartOf != null))
        handler.removeCallbacks(check)
        handler.postDelayed(check, CHECK_MS)
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder = messenger.binder

    override fun onDestroy() {
        handler.removeCallbacks(check)
        super.onDestroy()
    }

    private fun checkCompanion() {
        val report = heartbeat ?: return
        val now = SystemClock.uptimeMillis()
        val elapsed = SystemClock.elapsedRealtime()
        val heartbeatAge = now - report.receivedAt
        val nativeUnresponsive = heartbeatAge >= HEARTBEAT_TIMEOUT_MS
        val protected = report.recoveryProtected && heartbeatAge < MAX_STALE_PROTECTION_MS
        val eligible = !protected &&
            getSystemService(PowerManager::class.java)?.isInteractive == true &&
            isDefaultHome(this) && (report.launcherWaiting || nativeUnresponsive)
        if (!eligible) {
            unhealthySince = null
            if (notifiedWaitingOf != null) {
                notifiedWaitingOf = null
                getSystemService(NotificationManager::class.java)?.notify(
                    NOTIFICATION_ID, notification(needsAttention = false),
                )
            }
            return
        }
        val since = unhealthySince ?: now.also { unhealthySince = it }
        if (now - since < UNHEALTHY_MS) return
        if (!nativeUnresponsive) {
            if (notifiedWaitingOf != report.pid) {
                notifiedWaitingOf = report.pid
                record("launcher_waiting_native_responsive")
                getSystemService(NotificationManager::class.java)?.notify(
                    NOTIFICATION_ID, notification(needsAttention = true),
                )
            }
            return
        }
        if (requestedRestartOf == report.pid ||
            lastRestart?.let { elapsed - it < RESTART_COOLDOWN_MS } == true) return

        // Only restart our default application process, never the monitor or another app.
        val target = getSystemService(ActivityManager::class.java)?.runningAppProcesses
            ?.firstOrNull { it.pid == report.pid && it.uid == Process.myUid() &&
                it.processName == packageName && it.pid != Process.myPid() }
        if (target == null) {
            requestedRestartOf = report.pid
            record("companion_process_missing")
        } else {
            requestedRestartOf = target.pid
            lastRestart = elapsed
            getSharedPreferences("companion_recovery_state", MODE_PRIVATE).edit()
                .putLong("lastRestart", elapsed).apply()
            record("restart_native_unresponsive")
            Process.killProcess(target.pid)
        }
        getSystemService(NotificationManager::class.java)?.notify(
            NOTIFICATION_ID, notification(needsAttention = true),
        )
    }

    private fun alive(report: Heartbeat?): Boolean =
        report != null && SystemClock.uptimeMillis() - report.receivedAt < HEARTBEAT_TIMEOUT_MS

    /**
     * The companion must reach the relay, or nobody can call it. If it stays off
     * while the relay answers, restart it; if that happens right after an update,
     * install the previous version again.
     */
    private fun checkRelay() {
        val report = heartbeat
        if (alive(report) && report?.relayOnline == true) {
            relayHealthySince = null
            return
        }
        val plan = UpdateRescue.probation(this)
        val relay = plan?.relay ?: UpdateRescue.relay(this) ?: return
        if (plan == null && !(alive(report) && expectsRelay(report))) {
            relayHealthySince = null
            return
        }
        val now = SystemClock.elapsedRealtime()
        if (healthChecking || now - lastHealthCheck < HEALTH_CHECK_MS) return
        lastHealthCheck = now
        healthChecking = true
        Thread {
            val healthy = UpdateRescue.relayHealthy(relay)
            handler.post {
                healthChecking = false
                relayHealthySince = if (healthy) relayHealthySince ?: SystemClock.elapsedRealtime() else null
                if (healthy) actOnRelay()
            }
        }.start()
    }

    /** This companion has reached the relay before, even if this process has not tried yet. */
    private fun expectsRelay(report: Heartbeat?): Boolean =
        report?.relayExpected == true || UpdateRescue.relaySeen(this)

    private fun actOnRelay() {
        val since = relayHealthySince ?: return
        if (SystemClock.elapsedRealtime() - since < RELAY_HEALTHY_MS || rollingBack) return
        val report = heartbeat
        if (alive(report) && (report?.relayOnline == true || report?.recoveryProtected == true)) return
        val plan = UpdateRescue.probation(this)
        if (plan != null) {
            val wall = System.currentTimeMillis()
            // A process that comes up wrong after an update usually recovers on a
            // restart, as the same version does after a reboot: try that first.
            if (plan.restartedAt == 0L && alive(report)) {
                if (wall - plan.installedAt < RESTART_AFTER_UPDATE_MS) return
                if (restart(report!!)) UpdateRescue.restarted(this, plan)
                return
            }
            val trialStart = maxOf(plan.installedAt, plan.restartedAt)
            if (wall - trialStart < PROBATION_MS || plan.attempts >= MAX_ROLLBACKS ||
                (plan.lastAttempt > 0 && wall - plan.lastAttempt < ROLLBACK_RETRY_MS)) return
            val reason = if (alive(report)) "relay_not_ready" else "process_not_running"
            rollingBack = true
            record("rollback_$reason")
            Thread {
                UpdateRescue.rollBack(applicationContext, plan, reason)
                handler.post { rollingBack = false }
            }.start()
            return
        }
        if (report == null || !alive(report) || !expectsRelay(report)) return
        val state = getSharedPreferences("companion_recovery_state", MODE_PRIVATE)
        val wall = System.currentTimeMillis()
        val recent = (state.getString("relayRestarts", "") ?: "").split(',')
            .mapNotNull { it.toLongOrNull() }.filter { wall - it in 0 until DAY_MS }
        if (recent.size >= MAX_RELAY_RESTARTS_PER_DAY ||
            recent.any { wall - it < RELAY_RESTART_COOLDOWN_MS }) return
        if (restart(report)) {
            state.edit().putString("relayRestarts", (recent + wall).joinToString(",")).apply()
        }
    }

    /** Ends the companion process; Android starts it again as the home screen and standby. */
    private fun restart(report: Heartbeat): Boolean {
        val target = getSystemService(ActivityManager::class.java)?.runningAppProcesses
            ?.firstOrNull { it.pid == report.pid && it.uid == Process.myUid() &&
                it.processName == packageName && it.pid != Process.myPid() } ?: return false
        relayHealthySince = null
        record("restart_relay_offline")
        UpdateRescue.leaveNotice(this, "restart")
        val relay = UpdateRescue.relay(this) ?: UpdateRescue.plan(this)?.relay
        val code = runCatching { UpdateRescue.installedCode(this) }.getOrDefault(0L)
        if (relay != null && code > 0) {
            Thread { UpdateRescue.report(applicationContext, relay, "restart_relay_offline", code) }.start()
        }
        Process.killProcess(target.pid)
        return true
    }

    private fun record(event: String) {
        val time = android.text.format.DateFormat.format("MM/dd HH:mm:ss", System.currentTimeMillis())
        val trace = (trace(this).lineSequence().filter { it.isNotBlank() } + "$time  $event")
            .toList().takeLast(24).joinToString("\n")
        val file = AtomicFile(traceFile(this))
        val output = runCatching { file.startWrite() }.getOrNull() ?: return
        try {
            output.write(trace.toByteArray(Charsets.UTF_8))
            file.finishWrite(output)
        } catch (error: Exception) {
            file.failWrite(output)
            Log.w(TAG, "Could not save the recovery event", error)
        }
    }

    @Suppress("DEPRECATION")
    private fun notification(needsAttention: Boolean): Notification {
        val manager = getSystemService(NotificationManager::class.java)
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            manager?.createNotificationChannel(NotificationChannel(
                CHANNEL, "陪伴端應急監測", NotificationManager.IMPORTANCE_LOW,
            ))
            Notification.Builder(this, CHANNEL)
        } else Notification.Builder(this)
        val open = PendingIntent.getActivity(
            this, NOTIFICATION_ID, Intent(this, MainActivity::class.java)
                .setAction(Intent.ACTION_MAIN).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return builder.setSmallIcon(android.R.drawable.sym_call_incoming)
            .setContentTitle("我在")
            .setContentText(if (needsAttention) "正在恢復待接聽，點此開啟我在。" else "陪伴端應急監測已啟用")
            .setContentIntent(open)
            .setOnlyAlertOnce(true)
            .setOngoing(true)
            .build()
    }

    companion object {
        private const val TAG = "YorisoiRecovery"
        private const val CHANNEL = "yorisoi_companion_recovery"
        private const val NOTIFICATION_ID = 4134
        private const val CHECK_MS = 10_000L
        private const val HEARTBEAT_TIMEOUT_MS = 40_000L
        private const val MAX_STALE_PROTECTION_MS = 120_000L
        private const val UNHEALTHY_MS = 90_000L
        private const val RESTART_COOLDOWN_MS = 5 * 60 * 1000L
        internal const val REPORT = 1
        internal const val LAUNCHER_WAITING = 1
        internal const val RECOVERY_PROTECTED = 2
        internal const val RELAY_ONLINE = 4
        internal const val RELAY_EXPECTED = 8
        private const val HEALTH_CHECK_MS = 60_000L
        /** The relay must answer this long while the companion stays off it. */
        private const val RELAY_HEALTHY_MS = 4 * 60 * 1000L
        /** After an update, how long before a companion still off the relay is restarted. */
        private const val RESTART_AFTER_UPDATE_MS = 5 * 60 * 1000L
        /** How long a new version has to reach the relay before it is rolled back. */
        private const val PROBATION_MS = 10 * 60 * 1000L
        private const val MAX_ROLLBACKS = 2
        private const val ROLLBACK_RETRY_MS = 30 * 60 * 1000L
        private const val RELAY_RESTART_COOLDOWN_MS = 30 * 60 * 1000L
        private const val MAX_RELAY_RESTARTS_PER_DAY = 3
        private const val DAY_MS = 24 * 60 * 60 * 1000L

        internal fun intent(context: Context) = Intent(context, CompanionRecoveryService::class.java)

        fun start(context: Context) {
            try {
                if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(intent(context))
                else context.startService(intent(context))
            } catch (error: RuntimeException) {
                Log.w(TAG, "Android did not start the companion monitor", error)
            }
        }

        fun stop(context: Context) {
            context.stopService(intent(context))
        }

        @Suppress("DEPRECATION")
        internal fun isDefaultHome(context: Context): Boolean {
            val home = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME)
            return context.packageManager.resolveActivity(home, PackageManager.MATCH_DEFAULT_ONLY)
                ?.activityInfo?.packageName == context.packageName
        }

        private fun traceFile(context: Context) = File(context.filesDir, "companion-recovery.log")

        fun trace(context: Context): String =
            runCatching { traceFile(context).readText() }.getOrDefault("")
    }
}

/** Sends lightweight native and Flutter health signals to the private monitor. */
internal class CompanionRecoveryHeartbeat(private val context: Context) : ServiceConnection {
    private val handler = Handler(Looper.getMainLooper())
    private var bound = false
    private var remote: Messenger? = null
    private val pulse = object : Runnable {
        override fun run() {
            report()
            handler.postDelayed(this, 10_000L)
        }
    }

    fun start() {
        CompanionRecoveryService.start(context)
        bound = context.bindService(
            CompanionRecoveryService.intent(context), this, Context.BIND_AUTO_CREATE,
        )
        if (bound) handler.post(pulse)
    }

    fun close() {
        handler.removeCallbacks(pulse)
        if (bound) context.unbindService(this)
        bound = false
        remote = null
    }

    override fun onServiceConnected(name: ComponentName, binder: IBinder) {
        remote = Messenger(binder)
        report()
    }

    override fun onServiceDisconnected(name: ComponentName) {
        remote = null
    }

    private fun report() {
        val flags = (if (CompanionStandbyService.launcherResumed &&
            !CompanionGuardService.launcherHealthy()) CompanionRecoveryService.LAUNCHER_WAITING else 0) or
            (if (AppUpdates.callActive || AppUpdates.installationPending(context))
                CompanionRecoveryService.RECOVERY_PROTECTED else 0) or
            (if (CompanionStandbyService.relayOnline) CompanionRecoveryService.RELAY_ONLINE else 0) or
            (if (CompanionStandbyService.relayReported) CompanionRecoveryService.RELAY_EXPECTED else 0)
        val message = Message.obtain(null, CompanionRecoveryService.REPORT, Process.myPid(), flags)
        try {
            remote?.send(message)
        } catch (_: android.os.RemoteException) {
            // Android will reconnect the binding when the monitor is available again.
        }
    }
}
