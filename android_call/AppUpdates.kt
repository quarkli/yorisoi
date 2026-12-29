package io.github.quarkli.yorisoi

import android.Manifest
import android.app.DownloadManager
import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.content.pm.PackageInfo
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import androidx.work.workDataOf
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.concurrent.TimeUnit
import java.util.concurrent.Executors
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject

internal object AppUpdates {
    private const val REPOSITORY = "quarkli/yorisoi"
    private const val RELEASES = "https://api.github.com/repos/$REPOSITORY/releases?per_page=30"
    private const val APK = "yorisoi-network-debug.apk"
    private const val UNIVERSAL_APK = "yorisoi-universal.apk"
    private const val PERIODIC_WORK = "yorisoi-update-periodic"
    private const val CHECK_WORK = "yorisoi-update-check"
    private const val VISIBLE_CHECK_INTERVAL = 60 * 60 * 1000L
    private const val RESCUE_WAIT_MS = 60 * 60 * 1000L
    private const val CHANNEL = "yorisoi_updates"
    private const val NOTIFICATION = 4131
    private val manifestName = Regex("""yorisoi-update-(\d+)\.json""")
    private val networkTag = Regex("""android-test-network-\d+-\d+""")
    private val digestPattern = Regex("[0-9a-f]{64}")

    // Android launches the worker and the Flutter activity in the same process.
    @Volatile var appVisible = false
    @Volatile var callActive = false
    @Volatile var idleHomeAllowsInstall = false
    /** The companion shows its home page: not settings, a call or another screen. */
    @Volatile var onHome = false
    @Volatile private var confirmation: Intent? = null
    @Volatile private var checkingRelease = false

    private fun prefs(context: Context): SharedPreferences =
        context.getSharedPreferences("yorisoi.updates", Context.MODE_PRIVATE)

    private val recoveryLock = Any()
    private val diagnosticReads = Executors.newSingleThreadExecutor()
    private val familyCallStages = setOf(
        "call_teardown_started", "call_releasing_renderers", "call_releasing_peer",
        "call_camera_releasing", "call_releasing_stream", "call_camera_released",
        "call_teardown_slow", "call_teardown_failed", "call_teardown_finished",
    )
    private val diagnosticStages = setOf(
        "launcher_reload_requested", "launcher_ready", "launcher_recovery",
        "standby_started", "standby_engine_failed", "standby_stopped",
        "update_check_requested", "update_check_started", "update_check_current",
        "update_check_found", "update_check_failed", "update_download_started",
        "update_download_failed", "update_apk_rejected", "install_submitted",
        "install_confirmation_required", "installer_success", "installer_failed", "package_replaced",
        "rescue_download_started", "rescue_ready", "rescue_download_failed", "update_confirmed",
        "wifi_lost_off", "wifi_lost_disconnected", "wifi_lost_no_internet", "wifi_restored", "wifi_reconnect_ok", "wifi_reconnect_toggled", "wifi_reconnect_not_found", "wifi_reconnect_locked",
        "wifi_probe_page_missing", "wifi_probe_switch_missing", "wifi_probe_click_failed",
        "wifi_probe_used_switch", "wifi_probe_used_row", "wifi_probe_used_any",
        "daily_restart_requested", "daily_restart_done", "daily_restart_skipped_locked", "daily_restart_not_found", "daily_restart_menu_missing", "daily_restart_no_restart",
        "guard_home_unlisted", "guard_home_other", "guard_home_late", "guard_allowed_pip",
        "app_stop_done", "app_stop_already", "app_stop_not_found", "app_stop_no_confirm", "app_stop_open_failed",
    )

    fun recoveryTrace(context: Context): String =
        prefs(context).getString("recoveryTrace", "").orEmpty()

    /** Care mode's probes journal what they found, as wifi_probe_… stages. */
    private val probeStage = Regex("^wifi_probe_[a-z0-9_]{1,60}$")

    private fun diagnosticStage(stage: String) = stage in diagnosticStages || probeStage.matches(stage)

    fun recordRecovery(context: Context, event: String) {
        synchronized(recoveryLock) {
            val now = System.currentTimeMillis()
            val time = android.text.format.DateFormat.format("MM/dd HH:mm:ss", now)
            val line = "$time  $event"
            val trace = (recoveryTrace(context).lineSequence().filter { it.isNotBlank() } + line)
                .toList().takeLast(32).joinToString("\n")
            val state = prefs(context)
            val edit = state.edit().putString("recoveryTrace", trace)
            if (diagnosticStage(event)) {
                val previous = diagnosticJournal(state)
                val sequence = state.getLong("diagnosticSequence", 0L) + 1
                val events = JSONArray()
                for (i in maxOf(0, previous.length() - 47) until previous.length()) {
                    events.put(previous.get(i))
                }
                events.put(JSONObject().put("sequence", sequence).put("time", now).put("stage", event))
                edit.putLong("diagnosticSequence", sequence).putString("diagnosticJournal", events.toString())
            }
            edit.apply()
        }
    }

    private fun diagnosticJournal(state: SharedPreferences): JSONArray =
        runCatching { JSONArray(state.getString("diagnosticJournal", "[]") ?: "[]") }
            .getOrDefault(JSONArray())

    fun recordFamilyCallStage(context: Context, stage: String) {
        if (stage !in familyCallStages) return
        val time = android.text.format.DateFormat.format("MM/dd HH:mm:ss", System.currentTimeMillis())
        diagnosticReads.execute {
            val state = prefs(context)
            val lines = state.getString("familyCallTrace", "").orEmpty()
                .lineSequence().filter { it.isNotBlank() }.toList()
            val trace = (lines + "$time  $stage").takeLast(24).joinToString("\n")
            state.edit().putString("familyCallTrace", trace).apply()
        }
    }

    fun readDiagnosticSnapshot(context: Context, afterAnr: Long?, result: MethodChannel.Result) {
        diagnosticReads.execute {
            try {
                val history = if (Build.VERSION.SDK_INT >= 30) {
                    val manager = context.getSystemService(ActivityManager::class.java)
                    manager?.getHistoricalProcessExitReasons(context.packageName, 0, 12).orEmpty()
                } else emptyList()
                val exits = history.mapNotNull { exit ->
                    val kind = when (exit.reason) {
                        ApplicationExitInfo.REASON_CRASH,
                        ApplicationExitInfo.REASON_CRASH_NATIVE -> "process_crash"
                        ApplicationExitInfo.REASON_ANR -> "process_anr"
                        ApplicationExitInfo.REASON_LOW_MEMORY -> "process_low_memory"
                        ApplicationExitInfo.REASON_SIGNALED -> "process_signaled"
                        else -> return@mapNotNull null
                    }
                    mapOf("kind" to kind, "time" to exit.timestamp)
                }
                val anr = history.firstOrNull {
                    afterAnr != null && it.reason == ApplicationExitInfo.REASON_ANR && it.timestamp > afterAnr
                }?.let { mapOf("time" to it.timestamp, "stage" to classifyAnr(it)) }
                val journal = diagnosticJournal(prefs(context))
                val events = (0 until journal.length()).mapNotNull { i ->
                    val entry = journal.optJSONObject(i) ?: return@mapNotNull null
                    val stage = entry.optString("stage")
                    if (!diagnosticStage(stage)) return@mapNotNull null
                    mapOf("stage" to stage, "time" to entry.optLong("time"), "sequence" to entry.optLong("sequence"))
                }
                val installedSince = context.packageManager.getPackageInfo(context.packageName, 0).lastUpdateTime
                result.success(mapOf(
                    "exits" to exits, "events" to events, "anr" to anr, "installedSince" to installedSince,
                    "familyCallTrace" to prefs(context).getString("familyCallTrace", ""),
                ))
            } catch (_: Exception) {
                result.error("diagnostics", "Unable to read Android diagnostics", null)
            }
        }
    }

    private fun classifyAnr(exit: ApplicationExitInfo): String {
        val main = runCatching {
            exit.traceInputStream?.bufferedReader()?.use { reader ->
                val prefix = CharArray(65_536)
                val count = reader.read(prefix)
                if (count <= 0) return@use ""
                String(prefix, 0, count).lineSequence()
                    .dropWhile { !it.startsWith("\"main\"") }.drop(1)
                    .takeWhile { it.isNotBlank() }.take(48).joinToString("\n")
            }
        }.getOrNull().orEmpty()
        return when {
            "android.app.DownloadManager.query" in main -> "anr_download_query"
            "androidx.work." in main -> "anr_work_manager"
            "getHistoricalProcessExitReasons" in main -> "anr_exit_history"
            "android.os.BinderProxy.transact" in main -> "anr_android_binder"
            "io.flutter." in main -> "anr_flutter"
            else -> "anr_unclassified"
        }
    }

    fun installationPending(context: Context): Boolean = when (prefs(context).getString("stage", "")) {
        "installing", "confirm" -> true
        else -> false
    }

    fun automatic(context: Context) = prefs(context).getBoolean("auto", false)

    fun canInstall(context: Context): Boolean =
        Build.VERSION.SDK_INT < 26 || context.packageManager.canRequestPackageInstalls()

    fun status(context: Context): Map<String, Any> = prefs(context).let { state ->
        val downloadId = state.getLong("downloadId", -1)
        val savedStage = state.getString("stage", "idle") ?: "idle"
        val stage = when {
            checkingRelease -> "checking"
            // Older versions persisted this even before the worker started.
            savedStage == "checking" -> "error"
            else -> savedStage
        }
        val progress = if (stage == "downloading" && downloadId >= 0) {
            download(context, downloadId)?.progress ?: -1
        } else -1
        mapOf(
            "automatic" to automatic(context),
            "canInstall" to canInstall(context),
            "callActive" to callActive,
            "guardedHome" to CompanionGuardService.guardsDefaultHome(context),
            "stage" to stage,
            "version" to (state.getString("version", "") ?: ""),
            "progress" to progress,
            "lastChecked" to state.getLong("lastChecked", 0L),
            "installRequested" to installRequested(context),
        )
    }

    fun setAutomatic(context: Context, enabled: Boolean) {
        prefs(context).edit().putBoolean("auto", enabled).apply()
        if (enabled) {
            schedule(context)
            enqueue(context)
        } else {
            WorkManager.getInstance(context).cancelUniqueWork(PERIODIC_WORK)
        }
    }

    fun schedule(context: Context) {
        if (!automatic(context)) return
        WorkManager.getInstance(context).enqueueUniquePeriodicWork(
            PERIODIC_WORK,
            ExistingPeriodicWorkPolicy.KEEP,
            PeriodicWorkRequestBuilder<YorisoiUpdateWorker>(12, TimeUnit.HOURS)
                .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.UNMETERED).build())
                .setInputData(workDataOf("mode" to "periodic"))
                .build(),
        )
    }

    fun enqueue(context: Context, mode: String = "auto") {
        val name = if (mode == "auto") CHECK_WORK else "$CHECK_WORK-$mode"
        val constraints = Constraints.Builder().apply {
            if (mode == "auto") setRequiredNetworkType(NetworkType.UNMETERED)
        }.build()
        WorkManager.getInstance(context).enqueueUniqueWork(
            name,
            if (mode == "check") ExistingWorkPolicy.REPLACE else ExistingWorkPolicy.KEEP,
            OneTimeWorkRequestBuilder<YorisoiUpdateWorker>()
                .setConstraints(constraints)
                .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
                .setInputData(workDataOf("mode" to mode))
                .build(),
        )
        if (mode == "check") {
            prefs(context).edit().putBoolean("installRequested", true).apply()
            recordRecovery(context, "update_check_requested")
        }
    }

    fun checkIfDue(context: Context) {
        if (!automatic(context)) return
        val state = prefs(context)
        if (state.getLong("downloadId", -1) >= 0) return
        val elapsed = System.currentTimeMillis() - state.getLong("lastCheckAttempt", 0L)
        if (elapsed !in 0L until VISIBLE_CHECK_INTERVAL) enqueue(context)
    }

    fun considerIdleUpdate(context: Context) {
        if (!automatic(context) && !installRequested(context)) return
        val stage = prefs(context).getString("stage", "")
        if (stage == "ready" || (stage == "downloading" && installRequested(context))) {
            enqueue(context, "install-auto")
        } else {
            checkIfDue(context)
        }
    }

    /** Someone pressed 檢查更新: install what it finds once they are back on the home page. */
    fun installRequested(context: Context) = prefs(context).getBoolean("installRequested", false)

    private fun clearInstallRequest(context: Context) {
        prefs(context).edit().remove("installRequested").apply()
    }

    private fun requestedInstallAllowed(context: Context): Boolean =
        installRequested(context) && !callActive && (!appVisible || onHome ||
            context.getSystemService(PowerManager::class.java)?.isInteractive == false)

    private fun installAllowed(context: Context, manual: Boolean): Boolean =
        !callActive && (manual || automaticInstallAllowed(context) || requestedInstallAllowed(context))

    /**
     * Installs on their own only while nobody is using the device: the companion
     * has sat on its home page for five minutes, or its screen is off. Being
     * hidden is enough on a family phone, but not on the companion, whose user
     * may be in another app.
     */
    private fun automaticInstallAllowed(context: Context): Boolean =
        automatic(context) && !callActive &&
            (idleHomeAllowsInstall ||
            context.getSystemService(PowerManager::class.java)?.isInteractive == false ||
            (!appVisible && !CompanionRecoveryService.isDefaultHome(context)))

    fun pendingConfirmation(): Intent? = confirmation
    fun setStatus(context: Context, stage: String) {
        prefs(context).edit().putString("stage", stage).apply()
    }

    private data class Release(
        val version: String, val code: Long, val uri: String, val size: Long, val digest: String,
        val rescue: UpdateRescue.Rescue?, val relay: String?,
    )
    private data class Download(val status: Int, val progress: Int)

    private fun json(url: String): String {
        val connection = URL(url).openConnection() as HttpURLConnection
        connection.connectTimeout = 12000
        connection.readTimeout = 12000
        connection.setRequestProperty("User-Agent", "Yorisoi-Android")
        try {
            require(connection.responseCode == 200)
            connection.inputStream.bufferedReader().use { return it.readText() }
        } finally {
            connection.disconnect()
        }
    }

    private fun newestRelease(installed: Long): Release? {
        val releases = JSONArray(json(RELEASES))
        var newest = installed
        var selectedTag: String? = null
        var manifest: String? = null
        for (r in 0 until releases.length()) {
            val release = releases.getJSONObject(r)
            val tag = release.optString("tag_name")
            if (!networkTag.matches(tag) || release.optBoolean("draft")) continue
            val assets = release.optJSONArray("assets") ?: continue
            if ((0 until assets.length()).none { assets.getJSONObject(it).optString("name") == APK }) continue
            for (a in 0 until assets.length()) {
                val file = assets.getJSONObject(a).optString("name")
                val code = manifestName.matchEntire(file)?.groupValues?.get(1)?.toLongOrNull() ?: continue
                if (code > newest) {
                    newest = code
                    selectedTag = tag
                    manifest = file
                }
            }
        }
        val tag = selectedTag ?: return null
        val base = "https://github.com/$REPOSITORY/releases/download/$tag/"
        val info = JSONObject(json(base + manifest))
        require(info.getLong("versionCode") == newest)
        val digest = info.getString("sha256")
        val bytes = info.getLong("size")
        val version = info.getString("version")
        require(bytes in 1L..500_000_000L && digestPattern.matches(digest) && version.length in 1..40)
        val rescue = info.optJSONObject("rescue")?.let { saved ->
            val code = saved.optLong("versionCode", -1)
            val size = saved.optLong("size", -1)
            val sha = saved.optString("sha256")
            if (code > newest && size in 1L..500_000_000L && digestPattern.matches(sha)) {
                UpdateRescue.Rescue(base + "yorisoi-rescue.apk", code, size, sha)
            } else null
        }
        // The main APK carries arm64 code alone; other devices take the universal one.
        if (!Build.SUPPORTED_ABIS.contains("arm64-v8a")) {
            val universal = info.optJSONObject("universal")
            val size = universal?.optLong("size", -1) ?: -1
            val sha = universal?.optString("sha256").orEmpty()
            if (size in 1L..500_000_000L && digestPattern.matches(sha)) {
                return Release(version, newest, base + UNIVERSAL_APK, size, sha, null,
                    UpdateRescue.validRelay(info.optString("relay").ifEmpty { null }))
            }
        }
        return Release(version, newest, base + APK, bytes, digest, rescue,
            UpdateRescue.validRelay(info.optString("relay").ifEmpty { null }))
    }

    private fun savedRescue(state: SharedPreferences): UpdateRescue.Rescue? {
        val uri = state.getString("rescueUri", null) ?: return null
        val digest = state.getString("rescueDigest", null) ?: return null
        val code = state.getLong("rescueCode", -1)
        val size = state.getLong("rescueSize", -1)
        return if (code > 0 && size > 0) UpdateRescue.Rescue(uri, code, size, digest) else null
    }

    private fun file(context: Context, version: Long): File =
        File(requireNotNull(context.getExternalFilesDir("updates")), "yorisoi-$version.apk")

    private fun manager(context: Context) = requireNotNull(context.getSystemService(DownloadManager::class.java))

    private fun download(context: Context, id: Long): Download? =
        manager(context).query(DownloadManager.Query().setFilterById(id))?.use {
            if (!it.moveToFirst()) return@use null
            val status = it.getInt(it.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS))
            val total = it.getLong(it.getColumnIndexOrThrow(DownloadManager.COLUMN_TOTAL_SIZE_BYTES))
            val downloaded = it.getLong(it.getColumnIndexOrThrow(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR))
            Download(status, if (total > 0) (downloaded * 100 / total).toInt().coerceIn(0, 100) else -1)
        }

    private fun startDownload(context: Context, release: Release, manual: Boolean) {
        file(context, release.code).delete()
        val request = DownloadManager.Request(Uri.parse(release.uri))
            .setTitle("我在 ${release.version}")
            .setDescription("下載應用程式更新")
            .setAllowedOverMetered(manual)
            .setAllowedOverRoaming(false)
            .setDestinationInExternalFilesDir(context, "updates", "yorisoi-${release.code}.apk")
        val id = manager(context).enqueue(request)
        prefs(context).edit()
            .putLong("downloadId", id).putLong("code", release.code)
            .putLong("size", release.size).putString("digest", release.digest)
            .putString("version", release.version).putString("stage", "downloading")
            .putString("rescueUri", release.rescue?.uri).putLong("rescueCode", release.rescue?.code ?: -1)
            .putLong("rescueSize", release.rescue?.size ?: -1).putString("rescueDigest", release.rescue?.digest)
            .putString("relay", release.relay).apply()
        UpdateRescue.saveRelay(context, release.relay)
        recordRecovery(context, "update_download_started")
    }

    private fun installed(context: Context): PackageInfo = context.packageManager.getPackageInfo(
        context.packageName, signerFlags(),
    )

    @Suppress("DEPRECATION")
    private fun signerFlags(): Int = if (Build.VERSION.SDK_INT >= 28)
        PackageManager.GET_SIGNING_CERTIFICATES else PackageManager.GET_SIGNATURES

    @Suppress("DEPRECATION")
    private fun code(info: PackageInfo): Long =
        if (Build.VERSION.SDK_INT >= 28) info.longVersionCode else info.versionCode.toLong()

    @Suppress("DEPRECATION")
    private fun signers(info: PackageInfo): Set<String> {
        val signatures = if (Build.VERSION.SDK_INT >= 28) info.signingInfo?.apkContentsSigners else info.signatures
        return signatures.orEmpty().map { hash(it.toByteArray()) }.toSet()
    }

    private fun hash(data: ByteArray) = MessageDigest.getInstance("SHA-256").digest(data).hex()
    private fun ByteArray.hex() = joinToString("") { "%02x".format(it) }

    private fun verify(context: Context, apk: File, current: PackageInfo, state: SharedPreferences) {
        require(apk.length() == state.getLong("size", -1))
        val digest = MessageDigest.getInstance("SHA-256")
        apk.inputStream().buffered().use { input ->
            val buffer = ByteArray(128 * 1024)
            while (true) {
                val n = input.read(buffer)
                if (n < 0) break
                digest.update(buffer, 0, n)
            }
        }
        require(digest.digest().hex() == state.getString("digest", null))
        val next = requireNotNull(context.packageManager.getPackageArchiveInfo(apk.path, signerFlags()))
        val trustedSigners = signers(current)
        require(next.packageName == context.packageName && code(next) > code(current) &&
            code(next) == state.getLong("code", -1) && trustedSigners.isNotEmpty() &&
            trustedSigners == signers(next))
    }

    @Suppress("DEPRECATION")
    private fun ensureNotificationChannel(context: Context): Notification.Builder {
        return if (Build.VERSION.SDK_INT >= 26) {
            requireNotNull(context.getSystemService(NotificationManager::class.java))
                .createNotificationChannel(NotificationChannel(CHANNEL, "我在更新", NotificationManager.IMPORTANCE_DEFAULT))
            Notification.Builder(context, CHANNEL)
        } else Notification.Builder(context)
    }

    fun notify(context: Context, text: String, intent: Intent?) {
        if (Build.VERSION.SDK_INT >= 33 && context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS)
            != PackageManager.PERMISSION_GRANTED) return
        val destination = intent ?: context.packageManager.getLaunchIntentForPackage(context.packageName)
        val action = destination?.let { PendingIntent.getActivity(
            context, NOTIFICATION, it, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        ) }
        val notification = ensureNotificationChannel(context)
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setContentTitle("我在更新")
            .setContentText(text)
            .setAutoCancel(true)
        if (action != null) notification.setContentIntent(action)
        context.getSystemService(NotificationManager::class.java)?.notify(NOTIFICATION, notification.build())
    }

    private fun install(context: Context, apk: File, manual: Boolean) {
        if (!installAllowed(context, manual) || !canInstall(context)) return
        val installer = context.packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL).apply {
            setAppPackageName(context.packageName)
            setSize(apk.length())
            if (Build.VERSION.SDK_INT >= 31) {
                setRequireUserAction(if (manual) PackageInstaller.SessionParams.USER_ACTION_REQUIRED
                    else PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
            }
        }
        val id = installer.createSession(params)
        try {
            installer.openSession(id).use { session ->
                session.openWrite("base.apk", 0, apk.length()).use { stream ->
                    apk.inputStream().use { it.copyTo(stream) }
                    session.fsync(stream)
                }
                if (!installAllowed(context, manual)) {
                    installer.abandonSession(id)
                    return
                }
                val callback = Intent(context, YorisoiUpdateReceiver::class.java)
                val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                    if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0
                val sender = PendingIntent.getBroadcast(context, id, callback, flags).intentSender
                prefs(context).edit().putInt("session", id).putString("stage", "installing").commit()
                val state = prefs(context)
                UpdateRescue.arm(
                    context, code(installed(context)), state.getLong("code", -1),
                    state.getString("version", "") ?: "", savedRescue(state), state.getString("relay", null),
                )
                recordRecovery(context, "install_submitted")
                session.commit(sender)
            }
        } catch (error: Exception) {
            runCatching { installer.abandonSession(id) }
            prefs(context).edit().remove("session").putString("stage", "ready").apply()
            throw error
        }
    }

    @Synchronized
    fun run(context: Context, mode: String, firstAttempt: Boolean): Boolean = try {
        runWork(context, mode, firstAttempt)
    } catch (error: Exception) {
        recordCheckFailure(context)
        throw error
    }

    private fun runWork(context: Context, mode: String, firstAttempt: Boolean): Boolean {
        if (mode == "periodic") {
            if (automatic(context)) enqueue(context)
            return false
        }
        val manualCheck = mode == "check"
        val manualInstall = mode == "install"
        val installOnly = manualInstall || mode == "install-auto"
        val state = prefs(context)
        val stage = state.getString("stage", "idle")
        if (stage == "installing" || stage == "confirm") {
            val session = state.getInt("session", -1)
            if (session >= 0 && context.packageManager.packageInstaller.getSessionInfo(session) != null) return false
            state.edit().remove("session").putString("stage", "ready").apply()
        }
        if (!manualCheck && !manualInstall && !automatic(context) && !installRequested(context)) return false
        val current = installed(context)
        val installedCode = code(current)
        val id = state.getLong("downloadId", -1)
        if (id >= 0) {
            val target = state.getLong("code", -1)
            val transfer = download(context, id)
            when {
                target <= installedCode || transfer == null || transfer.status == DownloadManager.STATUS_FAILED -> {
                    if (target > installedCode) recordRecovery(context, "update_download_failed")
                    clearDownload(context, if (target <= installedCode) "idle" else "error")
                    if (!manualCheck || !firstAttempt) return false
                }
                transfer.status != DownloadManager.STATUS_SUCCESSFUL -> return true
                else -> {
                    if (manualCheck && (firstAttempt || stage == "ready")) {
                        val next = checkRelease(context, state, target)
                        if (next != null) {
                            clearDownload(context, "idle")
                            startDownload(context, next, manual = true)
                            return true
                        }
                    }
                    val apk = file(context, target)
                    val installNow = manualInstall || (installAllowed(context, false) && canInstall(context))
                    if (stage != "ready" || installNow) {
                        try {
                            verify(context, apk, current, state)
                        } catch (_: Exception) {
                            recordRecovery(context, "update_apk_rejected")
                            clearDownload(context, "rejected")
                            return false
                        }
                        if (stage != "ready") state.edit().putLong("readyAt", System.currentTimeMillis()).apply()
                        setStatus(context, "ready")
                    }
                    // Keep the previous version too, in case this one cannot reach the relay.
                    // An automatic install waits up to an hour for it; after that it goes ahead.
                    val rescue = savedRescue(state)?.let { UpdateRescue.fetch(context, it) }
                    val waited = System.currentTimeMillis() - state.getLong("readyAt", 0L)
                    if (installNow && !manualInstall && rescue == UpdateRescue.Fetch.PENDING &&
                        waited in 0L until RESCUE_WAIT_MS) return true
                    if (installNow) {
                        install(context, apk, manualInstall)
                    } else if (stage != "ready") {
                        notify(context, "更新已下載，可以從設定安裝。", null)
                    }
                    return false
                }
            }
        }
        if (installOnly) return false
        val next = checkRelease(context, state, installedCode)
        if (next == null) {
            setStatus(context, "current")
            clearInstallRequest(context)
        }
        else startDownload(context, next, manualCheck)
        return next != null
    }

    private fun checkRelease(context: Context, state: SharedPreferences, afterCode: Long): Release? {
        checkingRelease = true
        try {
            recordRecovery(context, "update_check_started")
            state.edit().putLong("lastCheckAttempt", System.currentTimeMillis()).apply()
            val release = newestRelease(afterCode)
            state.edit().putLong("lastChecked", System.currentTimeMillis()).apply()
            recordRecovery(context, if (release == null) "update_check_current" else "update_check_found")
            return release
        } catch (error: Exception) {
            recordRecovery(context, "update_check_failed")
            throw error
        } finally {
            checkingRelease = false
        }
    }

    private fun recordCheckFailure(context: Context) {
        val stage = prefs(context).getString("stage", "idle")
        if (stage != "ready" && stage != "downloading" && stage != "installing" && stage != "confirm") {
            setStatus(context, "error")
        }
    }

    private fun clearDownload(context: Context, stage: String) {
        val state = prefs(context)
        val id = state.getLong("downloadId", -1)
        if (id >= 0) runCatching { manager(context).remove(id) }
        state.edit().remove("downloadId").remove("version").remove("digest")
            .remove("size").remove("code").remove("session")
            .remove("rescueUri").remove("rescueCode").remove("rescueSize").remove("rescueDigest").remove("readyAt")
            .putString("stage", stage).apply()
        confirmation = null
    }

    fun received(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_MY_PACKAGE_REPLACED) {
            CompanionGuardService.clearLauncherHealth()
            recordRecovery(context, "package_replaced")
            UpdateRescue.packageReplaced(context)
            clearInstallRequest(context)
            clearDownload(context, "current")
            schedule(context)
            val restoring = CompanionStandbyService.restoreAfterUpdate(context)
            recordRecovery(context, if (restoring) "standby_requested" else "standby_not_requested")
            val home = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME)
            val homeActivity = context.packageManager
                .resolveActivity(home, PackageManager.MATCH_DEFAULT_ONLY)?.activityInfo
            if (homeActivity?.packageName == context.packageName &&
                homeActivity.name == context.packageName + ".PortalHome") {
                home.setClassName(homeActivity.packageName, homeActivity.name)
                home.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                recordRecovery(context, "launcher_requested")
                runCatching { context.startActivity(home) }.onFailure { error ->
                    recordRecovery(context, "launcher_request_failed")
                    android.util.Log.w("YorisoiUpdate", "Could not reopen the companion launcher", error)
                }
            }
            val message = "新版已安裝。若未回到首頁，點此開啟我在。"
            notify(context, message, null)
            return
        }
        val state = prefs(context)
        val session = state.getInt("session", -1)
        if (session < 0 || intent.getIntExtra(PackageInstaller.EXTRA_SESSION_ID, -2) != session) return
        when (intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                @Suppress("DEPRECATION")
                val next = intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)
                confirmation = next
                setStatus(context, "confirm")
                // Asked for from settings and now on screen: show Android's prompt at once.
                if (next != null && installRequested(context) && appVisible) {
                    runCatching { context.startActivity(Intent(next).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
                }
                recordRecovery(context, "install_confirmation_required")
                notify(context, "更新等待確認，請回到我在的設定確認安裝。", null)
            }
            PackageInstaller.STATUS_SUCCESS -> {
                recordRecovery(context, "installer_success")
                clearDownload(context, "current")
            }
            else -> {
                recordRecovery(context, "installer_failed")
                confirmation = null
                state.edit().remove("session").putString("stage", "ready").apply()
                notify(context, "更新尚未安裝，可從設定再試一次。", null)
            }
        }
    }
}

class YorisoiUpdateWorker(context: Context, parameters: WorkerParameters) : Worker(context, parameters) {
    override fun doWork(): Result = try {
        if (AppUpdates.run(applicationContext, inputData.getString("mode") ?: "auto",
                firstAttempt = runAttemptCount == 0)) Result.retry()
        else Result.success()
    } catch (_: Exception) {
        if (runAttemptCount < 3) Result.retry() else Result.failure()
    }
}

class YorisoiUpdateReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) = AppUpdates.received(context, intent)
}
