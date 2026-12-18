package io.github.quarkli.yorisoi

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.os.Build
import android.util.AtomicFile
import android.util.Log
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.security.SecureRandom
import org.json.JSONObject

/**
 * Lets a companion that nobody can reach go back to the version that worked.
 *
 * Android never installs a lower versionCode, so each release carries the
 * previous release again as a rescue APK whose versionCode is one higher. It is
 * downloaded with the update and kept while the new version is on probation.
 * The watchdog in the :recovery process installs it when the new version has
 * not reached the relay long after the update, while the relay itself is up.
 * Nothing here needs Flutter, so a broken Dart build cannot stop it.
 */
internal object UpdateRescue {
    private const val TAG = "YorisoiRescue"
    private const val PLAN = "update-rescue.json"
    private const val RELAY = "update-relay.txt"
    private const val DEVICE = "update-device.txt"
    private val digestPattern = Regex("[0-9a-f]{64}")
    private val relayPattern = Regex("""https://[A-Za-z0-9.-]+(:\d+)?""")

    data class Rescue(val uri: String, val code: Long, val size: Long, val digest: String)

    data class Plan(
        val from: Long, val to: Long, val version: String, val rescueCode: Long,
        val size: Long, val digest: String, val relay: String,
        val installedAt: Long, val attempts: Int, val lastAttempt: Long, val restartedAt: Long = 0L,
    ) {
        fun json(): JSONObject = JSONObject()
            .put("from", from).put("to", to).put("version", version).put("rescueCode", rescueCode)
            .put("size", size).put("digest", digest).put("relay", relay)
            .put("installedAt", installedAt).put("attempts", attempts).put("lastAttempt", lastAttempt).put("restartedAt", restartedAt)
    }

    fun rescueFile(context: Context): File =
        File(requireNotNull(context.getExternalFilesDir("updates")), "yorisoi-rescue.apk")

    private fun planFile(context: Context) = AtomicFile(File(context.filesDir, PLAN))

    private fun write(file: AtomicFile, text: String) {
        val output = file.startWrite()
        try {
            output.write(text.toByteArray(Charsets.UTF_8))
            file.finishWrite(output)
        } catch (error: Exception) {
            file.failWrite(output)
            throw error
        }
    }

    private fun read(file: AtomicFile): String? = runCatching {
        String(file.readFully(), Charsets.UTF_8)
    }.getOrNull()

    fun validRelay(relay: String?): String? = relay?.trimEnd('/')?.takeIf { relayPattern.matches(it) }

    /** The relay base the latest release named, for the watchdog's health checks. */
    fun saveRelay(context: Context, relay: String?) {
        val valid = validRelay(relay) ?: return
        runCatching { write(AtomicFile(File(context.filesDir, RELAY)), valid) }
    }

    /** Accepts the app's own relay address, wss://host/live, as well as https://host. */
    fun saveAppRelay(context: Context, url: String?) {
        val uri = runCatching { java.net.URI(url ?: return) }.getOrNull() ?: return
        if (uri.scheme != "wss" || uri.host.isNullOrEmpty()) return
        saveRelay(context, "https://" + uri.host + if (uri.port > 0) ":${uri.port}" else "")
    }

    private fun seenFile(context: Context) = File(context.filesDir, "relay-seen")
    private fun noticeFile(context: Context) = AtomicFile(File(context.filesDir, "recovery-notice.txt"))

    /** Something the watchdog did, for the app to tell the family once it is back. */
    fun leaveNotice(context: Context, event: String) {
        runCatching { write(noticeFile(context), event) }
    }

    fun takeNotice(context: Context): String? {
        val file = noticeFile(context)
        val event = read(file)?.trim()
        file.delete()
        return event?.takeIf { it == "restart" || it == "rollback" }
    }

    fun markRelaySeen(context: Context) {
        val file = seenFile(context)
        if (!file.exists()) runCatching { file.createNewFile() }
    }

    fun relaySeen(context: Context): Boolean = seenFile(context).exists()

    fun restarted(context: Context, plan: Plan) {
        runCatching { savePlan(context, plan.copy(restartedAt = System.currentTimeMillis())) }
    }

    fun relay(context: Context): String? = validRelay(read(AtomicFile(File(context.filesDir, RELAY)))?.trim())

    fun plan(context: Context): Plan? = runCatching {
        val json = JSONObject(read(planFile(context)) ?: return null)
        Plan(
            from = json.getLong("from"), to = json.getLong("to"), version = json.getString("version"),
            rescueCode = json.getLong("rescueCode"), size = json.getLong("size"),
            digest = json.getString("digest"), relay = json.getString("relay"),
            installedAt = json.optLong("installedAt", 0L), attempts = json.optInt("attempts", 0),
            lastAttempt = json.optLong("lastAttempt", 0L), restartedAt = json.optLong("restartedAt", 0L),
        )
    }.getOrNull()

    private fun savePlan(context: Context, plan: Plan) = write(planFile(context), plan.json().toString())

    fun discard(context: Context) {
        planFile(context).delete()
        runCatching { rescueFile(context).delete() }
    }

    @Suppress("DEPRECATION")
    fun installedCode(context: Context): Long {
        val info = context.packageManager.getPackageInfo(context.packageName, 0)
        return if (Build.VERSION.SDK_INT >= 28) info.longVersionCode else info.versionCode.toLong()
    }

    /** Only a companion keeps a rescue: a family phone can reinstall by hand. */
    fun wanted(context: Context): Boolean = CompanionStandbyService.enabled(context)

    private fun digest(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().buffered().use { input ->
            val buffer = ByteArray(128 * 1024)
            while (true) {
                val n = input.read(buffer)
                if (n < 0) break
                digest.update(buffer, 0, n)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    @Suppress("DEPRECATION")
    private fun signerFlags(): Int = if (Build.VERSION.SDK_INT >= 28)
        PackageManager.GET_SIGNING_CERTIFICATES else PackageManager.GET_SIGNATURES

    @Suppress("DEPRECATION")
    private fun signers(info: PackageInfo): Set<String> {
        val signatures = if (Build.VERSION.SDK_INT >= 28) info.signingInfo?.apkContentsSigners else info.signatures
        return signatures.orEmpty().map { signature ->
            MessageDigest.getInstance("SHA-256").digest(signature.toByteArray()).joinToString("") { "%02x".format(it) }
        }.toSet()
    }

    @Suppress("DEPRECATION")
    private fun valid(context: Context, file: File, code: Long, size: Long, sha256: String): Boolean = runCatching {
        if (!file.isFile || file.length() != size || digest(file) != sha256) return false
        val next = context.packageManager.getPackageArchiveInfo(file.path, signerFlags()) ?: return false
        val current = context.packageManager.getPackageInfo(context.packageName, signerFlags())
        val nextCode = if (Build.VERSION.SDK_INT >= 28) next.longVersionCode else next.versionCode.toLong()
        val trusted = signers(current)
        next.packageName == context.packageName && nextCode == code &&
            trusted.isNotEmpty() && trusted == signers(next)
    }.getOrDefault(false)

    enum class Fetch { READY, PENDING, FAILED }

    /**
     * Downloads the rescue APK next to the update, resuming where an earlier run
     * stopped: the update worker may only run for minutes at a time. Runs on the
     * update worker's thread and returns before [budgetMs] has passed.
     */
    fun fetch(context: Context, rescue: Rescue, budgetMs: Long = 8 * 60 * 1000L): Fetch {
        if (!wanted(context)) return Fetch.FAILED
        val file = rescueFile(context)
        if (file.isFile && valid(context, file, rescue.code, rescue.size, rescue.digest)) return Fetch.READY
        file.delete()
        val partial = File(file.parentFile, "yorisoi-rescue-${rescue.code}.part")
        file.parentFile?.listFiles { _, name -> name.startsWith("yorisoi-rescue-") && name.endsWith(".part") }
            ?.filter { it != partial }?.forEach { it.delete() }
        if (partial.length() > rescue.size) partial.delete()
        val deadline = System.currentTimeMillis() + budgetMs
        try {
            if (partial.length() < rescue.size) {
                val offset = partial.length()
                AppUpdates.recordRecovery(context, "rescue_download_started")
                val connection = URL(rescue.uri).openConnection() as HttpURLConnection
                connection.connectTimeout = 15000
                connection.readTimeout = 30000
                connection.setRequestProperty("User-Agent", "Yorisoi-Android")
                if (offset > 0) connection.setRequestProperty("Range", "bytes=$offset-")
                try {
                    val code = connection.responseCode
                    val append = offset > 0 && code == 206
                    require(code == 200 || append)
                    connection.inputStream.use { input ->
                        java.io.FileOutputStream(partial, append).use { output ->
                            val buffer = ByteArray(128 * 1024)
                            while (System.currentTimeMillis() < deadline) {
                                val n = input.read(buffer)
                                if (n < 0) break
                                output.write(buffer, 0, n)
                            }
                        }
                    }
                } finally {
                    connection.disconnect()
                }
                if (partial.length() < rescue.size) return Fetch.PENDING
            }
            require(partial.renameTo(file) && valid(context, file, rescue.code, rescue.size, rescue.digest))
            AppUpdates.recordRecovery(context, "rescue_ready")
            return Fetch.READY
        } catch (error: Exception) {
            Log.w(TAG, "Could not keep a rescue APK", error)
            if (file.isFile) {
                // A complete download that does not verify will not get better.
                file.delete()
                partial.delete()
                AppUpdates.recordRecovery(context, "rescue_download_failed")
                return Fetch.FAILED
            }
            return Fetch.PENDING
        }
    }

    /** Called just before the update is installed: start its probation. */
    fun arm(context: Context, from: Long, to: Long, version: String, rescue: Rescue?, relay: String?) {
        val base = validRelay(relay)
        if (!wanted(context) || rescue == null || base == null || rescue.code <= to ||
            !digestPattern.matches(rescue.digest) || !rescueFile(context).isFile) {
            planFile(context).delete()
            return
        }
        runCatching {
            savePlan(context, Plan(from, to, version, rescue.code, rescue.size, rescue.digest, base, 0L, 0, 0L))
        }.onFailure { Log.w(TAG, "Could not record the update probation", it) }
    }

    /** The new version just replaced the old one: the probation clock starts now. */
    fun packageReplaced(context: Context) {
        val plan = plan(context) ?: return
        val code = installedCode(context)
        if (code != plan.to || plan.installedAt > 0L) {
            // A rescue, or an unrelated update, is running: nothing to watch any more.
            discard(context)
            return
        }
        runCatching { savePlan(context, plan.copy(installedAt = System.currentTimeMillis())) }
    }

    /** The new version reached the relay: it works, so the rescue is no longer needed. */
    fun confirm(context: Context) {
        val plan = plan(context) ?: return
        if (plan.installedAt > 0L && installedCode(context) == plan.to) {
            discard(context)
            AppUpdates.recordRecovery(context, "update_confirmed")
        }
    }

    /** The update this device is still testing, if its rescue is ready to install. */
    fun probation(context: Context): Plan? {
        val plan = plan(context) ?: return null
        if (plan.installedAt <= 0L || runCatching { installedCode(context) }.getOrNull() != plan.to) return null
        return plan
    }

    fun relayHealthy(relay: String): Boolean = runCatching {
        val connection = URL("$relay/health").openConnection() as HttpURLConnection
        connection.connectTimeout = 10000
        connection.readTimeout = 10000
        connection.setRequestProperty("User-Agent", "Yorisoi-Android")
        try {
            connection.responseCode == 200 &&
                JSONObject(connection.inputStream.bufferedReader().use { it.readText() }).optBoolean("ok")
        } finally {
            connection.disconnect()
        }
    }.getOrDefault(false)

    private fun device(context: Context): String {
        val file = AtomicFile(File(context.filesDir, DEVICE))
        read(file)?.trim()?.takeIf { Regex("[0-9a-f]{16}").matches(it) }?.let { return it }
        val id = ByteArray(8).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) }
        runCatching { write(file, id) }
        return id
    }

    /** Tells the relay what the watchdog did; the relay only logs it. Blocking. */
    fun report(context: Context, relay: String, event: String, to: Long,
               reason: String? = null, from: Long? = null, rescue: Long? = null, version: String? = null) {
        runCatching {
            val body = JSONObject().put("device", device(context)).put("event", event).put("to", to)
            reason?.let { body.put("reason", it) }
            from?.let { body.put("from", it) }
            rescue?.let { body.put("rescue", it) }
            version?.let { body.put("version", it) }
            val connection = URL("$relay/update-report").openConnection() as HttpURLConnection
            connection.connectTimeout = 10000
            connection.readTimeout = 10000
            connection.requestMethod = "POST"
            connection.doOutput = true
            connection.setRequestProperty("Content-Type", "application/json")
            connection.setRequestProperty("User-Agent", "Yorisoi-Android")
            try {
                connection.outputStream.use { it.write(body.toString().toByteArray(Charsets.UTF_8)) }
                connection.responseCode
            } finally {
                connection.disconnect()
            }
        }.onFailure { Log.w(TAG, "Could not report $event", it) }
    }

    /**
     * Installs the rescue APK without asking: the update is from this app to
     * itself, which Android allows silently. Blocking; run off the main thread.
     */
    fun rollBack(context: Context, plan: Plan, reason: String): Boolean {
        val file = rescueFile(context)
        val attempt = plan.copy(attempts = plan.attempts + 1, lastAttempt = System.currentTimeMillis())
        runCatching { savePlan(context, attempt) }
        if (!valid(context, file, plan.rescueCode, plan.size, plan.digest)) {
            report(context, plan.relay, "rollback_unavailable", plan.to, reason, plan.from, plan.rescueCode, plan.version)
            discard(context)
            return false
        }
        report(context, plan.relay, "rollback_started", plan.to, reason, plan.from, plan.rescueCode, plan.version)
        leaveNotice(context, "rollback")
        val installer = context.packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL).apply {
            setAppPackageName(context.packageName)
            setSize(file.length())
            if (Build.VERSION.SDK_INT >= 31) {
                setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
            }
        }
        val id = installer.createSession(params)
        return try {
            installer.openSession(id).use { session ->
                session.openWrite("base.apk", 0, file.length()).use { stream ->
                    file.inputStream().use { it.copyTo(stream) }
                    session.fsync(stream)
                }
                val callback = Intent(context, YorisoiRescueReceiver::class.java)
                val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                    if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0
                session.commit(PendingIntent.getBroadcast(context, id, callback, flags).intentSender)
            }
            true
        } catch (error: Exception) {
            runCatching { installer.abandonSession(id) }
            Log.w(TAG, "Could not install the rescue APK", error)
            report(context, plan.relay, "rollback_failed", plan.to, reason, plan.from, plan.rescueCode, plan.version)
            false
        }
    }

    fun installResult(context: Context, intent: Intent) {
        val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)
        if (status == PackageInstaller.STATUS_SUCCESS) return
        val plan = plan(context) ?: return
        if (status == PackageInstaller.STATUS_PENDING_USER_ACTION) {
            // Android wants a tap; nobody is there to give it. Show it anyway, in case someone is.
            @Suppress("DEPRECATION")
            val next = intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)
            if (next != null) runCatching { context.startActivity(Intent(next).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
        }
        report(context, plan.relay, "rollback_failed", plan.to, null, plan.from, plan.rescueCode, plan.version)
    }
}

/** Runs in the :recovery process, so it hears the rescue install's result even if the app is broken. */
class YorisoiRescueReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val pending = goAsync()
        Thread {
            try {
                UpdateRescue.installResult(context.applicationContext, intent)
            } finally {
                pending.finish()
            }
        }.start()
    }
}
