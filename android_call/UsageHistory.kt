package io.github.quarkli.yorisoi

import android.app.AppOpsManager
import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.LauncherApps
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.os.Process
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import java.util.Calendar
import java.util.concurrent.TimeUnit

/**
 * Keeps up to a year of companion use as per-day totals: how often and how long
 * each app or 我在 feature was used, and video calls.
 *
 * Other apps come from Android's usage events, read in the background, so the
 * history does not depend on 我在 being on screen. 我在's own features and calls
 * are reported by the Flutter side. Remote assistance, settings opened by family
 * and update maintenance are recorded as exclusions and never counted.
 */
internal object UsageHistory {
    private const val PREFS = "usage_history"
    private const val ENABLED = "enabled"
    private const val SCANNED = "scanned_through"
    private const val OPEN_KEY = "open_key"
    private const val OPEN_PACKAGE = "open_package"
    private const val OPEN_CLASS = "open_class"
    private const val OPEN_SINCE = "open_since"
    private const val LAST_KEY = "last_key"
    private const val LAST_END = "last_end"
    private const val EXCLUDED_SINCE = "excluded_since"
    private const val RETENTION_DAYS = 366
    private const val MAX_SCAN = 3L * 86_400_000
    private const val CONTINUATION = 3_000L
    private const val WORK = "yorisoi-usage-history"
    private const val SCREEN_NON_INTERACTIVE = 16
    private const val KEYGUARD_SHOWN = 17
    private const val ACTIVITY_STOPPED = 23
    private const val DEVICE_SHUTDOWN = 26
    private val lock = Any()

    /** Packages that are part of using or maintaining the tablet, not "using an app". */
    private val ignoredPackages = setOf(
        "android", "com.android.systemui", "com.android.settings",
        "com.google.android.permissioncontroller", "com.android.permissioncontroller",
        "com.google.android.packageinstaller", "com.android.packageinstaller",
        "com.google.android.apps.nexuslauncher", "com.android.launcher3",
    )

    private class Store(context: Context) : SQLiteOpenHelper(context, "usage_history.db", null, 1) {
        override fun onCreate(db: SQLiteDatabase) {
            db.execSQL("""CREATE TABLE usage (
                day INTEGER NOT NULL, key TEXT NOT NULL, kind TEXT NOT NULL,
                count INTEGER NOT NULL DEFAULT 0, ms INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (day, key))""")
            db.execSQL("CREATE TABLE exclusions (start INTEGER NOT NULL, finish INTEGER NOT NULL)")
            db.execSQL("CREATE TABLE launches (time INTEGER NOT NULL, id TEXT NOT NULL, package TEXT NOT NULL)")
            db.execSQL("CREATE TABLE attribution (package TEXT NOT NULL, class TEXT NOT NULL, id TEXT NOT NULL, " +
                "time INTEGER NOT NULL, PRIMARY KEY (package, class))")
        }

        override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) = Unit
    }

    @Volatile private var store: Store? = null

    private fun db(context: Context): SQLiteDatabase =
        (store ?: synchronized(lock) { store ?: Store(context.applicationContext).also { store = it } })
            .writableDatabase

    private fun prefs(context: Context) = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun enabled(context: Context): Boolean = prefs(context).getBoolean(ENABLED, false)

    /** Turning history off also erases it: it is only kept while family can see it. */
    fun setEnabled(context: Context, enabled: Boolean) = synchronized(lock) {
        val prefs = prefs(context)
        if (prefs.getBoolean(ENABLED, false) == enabled) {
            if (enabled) schedule(context)
            return@synchronized
        }
        if (enabled) {
            prefs.edit().clear().putBoolean(ENABLED, true)
                .putLong(SCANNED, System.currentTimeMillis()).apply()
            schedule(context)
        } else {
            prefs.edit().clear().putBoolean(ENABLED, false).apply()
            db(context).apply {
                delete("usage", null, null)
                delete("exclusions", null, null)
                delete("launches", null, null)
                delete("attribution", null, null)
            }
            WorkManager.getInstance(context).cancelUniqueWork(WORK)
        }
    }

    private fun schedule(context: Context) {
        WorkManager.getInstance(context).enqueueUniquePeriodicWork(
            WORK, ExistingPeriodicWorkPolicy.KEEP,
            PeriodicWorkRequestBuilder<UsageHistoryWorker>(1, TimeUnit.HOURS).build(),
        )
    }

    /** Remembers which home shortcut opened an app, so its alias can be used later. */
    fun recordLaunch(context: Context, id: String, pkg: String) {
        // Opening an app must never fail because history could not be written.
        runCatching {
            synchronized(lock) {
                if (!enabled(context)) return@synchronized
                db(context).insert("launches", null, ContentValues().apply {
                    put("time", System.currentTimeMillis())
                    put("id", id)
                    put("package", pkg)
                })
            }
        }
    }

    fun beginExclusion(context: Context) = synchronized(lock) {
        if (!enabled(context)) return@synchronized
        val prefs = prefs(context)
        if (prefs.getLong(EXCLUDED_SINCE, 0L) == 0L) {
            prefs.edit().putLong(EXCLUDED_SINCE, System.currentTimeMillis()).apply()
        }
    }

    fun endExclusion(context: Context) = synchronized(lock) {
        val prefs = prefs(context)
        val since = prefs.getLong(EXCLUDED_SINCE, 0L)
        if (since == 0L) return@synchronized
        prefs.edit().remove(EXCLUDED_SINCE).apply()
        if (!enabled(context)) return@synchronized
        // Usage up to now must see this window before it is closed.
        ingestLocked(context)
        db(context).insert("exclusions", null, ContentValues().apply {
            put("start", since)
            put("finish", System.currentTimeMillis())
        })
    }

    /** A 我在 feature or a call that ran from [start] to [end]. */
    fun recordSpan(context: Context, key: String, kind: String, start: Long, end: Long) = synchronized(lock) {
        if (!enabled(context) || end <= start || start < end - 86_400_000L) return@synchronized
        add(context, key, kind, start, end, countStart = true)
    }

    fun ingest(context: Context) = synchronized(lock) { ingestLocked(context) }

    /** Totals for local days [fromDay, toDay] (yyyymmdd), plus labels Android knows. */
    fun report(context: Context, fromDay: Int, toDay: Int): Map<String, Any?> = synchronized(lock) {
        if (!enabled(context)) return@synchronized mapOf("enabled" to false)
        ingestLocked(context)
        val rows = mutableListOf<Map<String, Any?>>()
        db(context).rawQuery(
            "SELECT key, kind, SUM(count), SUM(ms) FROM usage WHERE day BETWEEN ? AND ? GROUP BY key, kind",
            arrayOf(fromDay.toString(), toDay.toString()),
        ).use { cursor ->
            while (cursor.moveToNext()) {
                val key = cursor.getString(0)
                rows += mapOf(
                    "key" to key, "kind" to cursor.getString(1),
                    "count" to cursor.getLong(2), "ms" to cursor.getLong(3),
                    "label" to systemLabel(context, key),
                )
            }
        }
        val since = db(context).rawQuery("SELECT MIN(day) FROM usage", null).use {
            if (it.moveToFirst() && !it.isNull(0)) it.getInt(0) else null
        }
        mapOf("enabled" to true, "rows" to rows, "since" to since, "usageAllowed" to usageAllowed(context))
    }

    private fun usageAllowed(context: Context): Boolean = runCatching {
        @Suppress("DEPRECATION")
        context.getSystemService(AppOpsManager::class.java)?.checkOpNoThrow(
            AppOpsManager.OPSTR_GET_USAGE_STATS, Process.myUid(), context.packageName,
        ) == AppOpsManager.MODE_ALLOWED
    }.getOrDefault(false)

    private fun systemLabel(context: Context, key: String): String? = runCatching {
        if (key.startsWith(BRAVE_PWA_PREFIX)) {
            val id = key.removePrefix(BRAVE_PWA_PREFIX)
            val launcher = context.getSystemService(LauncherApps::class.java)
            return@runCatching launcher?.takeIf { it.hasShortcutHostPermission() }?.getShortcuts(
                LauncherApps.ShortcutQuery().setPackage(BRAVE).setShortcutIds(listOf(id))
                    .setQueryFlags(LauncherApps.ShortcutQuery.FLAG_MATCH_PINNED),
                Process.myUserHandle(),
            )?.firstOrNull()?.shortLabel?.toString()
        }
        if (key.contains(':')) return@runCatching null
        val pm = context.packageManager
        pm.getApplicationLabel(pm.getApplicationInfo(key, 0)).toString().trim().take(64)
    }.getOrNull()

    private fun homePackages(context: Context): Set<String> = runCatching {
        context.packageManager.queryIntentActivities(
            Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME), PackageManager.MATCH_DEFAULT_ONLY,
        ).mapNotNull { it.activityInfo?.packageName }.toSet()
    }.getOrDefault(emptySet())

    private fun ingestLocked(context: Context) {
        if (!enabled(context) || !usageAllowed(context)) return
        val manager = context.getSystemService(UsageStatsManager::class.java) ?: return
        val prefs = prefs(context)
        val now = System.currentTimeMillis()
        var from = prefs.getLong(SCANNED, now)
        if (from > now) from = now
        if (now - from > MAX_SCAN) {
            // Android only keeps detailed events for a few days; start fresh after a long gap.
            closeOpen(context, from)
            from = now - MAX_SCAN
        }
        val ignored = ignoredPackages + homePackages(context) + context.packageName
        val events = runCatching { manager.queryEvents(from, now) }.getOrNull() ?: return
        val event = UsageEvents.Event()
        while (events.hasNextEvent() && events.getNextEvent(event)) {
            val pkg = event.packageName ?: continue
            val time = event.timeStamp
            when (event.eventType) {
                UsageEvents.Event.ACTIVITY_RESUMED -> {
                    val openPackage = prefs.getString(OPEN_PACKAGE, null)
                    if (pkg == openPackage) {
                        prefs.edit().putString(OPEN_CLASS, event.className).apply()
                        continue
                    }
                    closeOpen(context, time)
                    if (pkg in ignored) continue
                    open(context, pkg, event.className, time)
                }
                UsageEvents.Event.ACTIVITY_PAUSED, ACTIVITY_STOPPED -> {
                    if (pkg == prefs.getString(OPEN_PACKAGE, null) &&
                        event.className == prefs.getString(OPEN_CLASS, null)) closeOpen(context, time)
                }
                SCREEN_NON_INTERACTIVE, KEYGUARD_SHOWN, DEVICE_SHUTDOWN -> closeOpen(context, time)
            }
        }
        // Count the open session up to now, then continue it from here next time.
        val openKey = prefs.getString(OPEN_KEY, null)
        val since = prefs.getLong(OPEN_SINCE, 0L)
        if (openKey != null && since in 1 until now) {
            add(context, openKey, "app", since, now, countStart = false)
            prefs.edit().putLong(OPEN_SINCE, now).apply()
        }
        prefs.edit().putLong(SCANNED, now).apply()
        prune(context, now)
    }

    private fun open(context: Context, pkg: String, cls: String?, time: Long) {
        val key = attribute(context, pkg, cls.orEmpty(), time)
        val prefs = prefs(context)
        // Returning to the same app within a moment is the same visit, not a new one.
        val continued = prefs.getString(LAST_KEY, null) == key &&
            time - prefs.getLong(LAST_END, 0L) in 0..CONTINUATION
        prefs.edit().putString(OPEN_KEY, key).putString(OPEN_PACKAGE, pkg)
            .putString(OPEN_CLASS, cls).putLong(OPEN_SINCE, time).apply()
        if (!continued) add(context, key, "app", time, time, countStart = true)
    }

    private fun closeOpen(context: Context, time: Long) {
        val prefs = prefs(context)
        val key = prefs.getString(OPEN_KEY, null) ?: return
        val since = prefs.getLong(OPEN_SINCE, 0L)
        if (since in 1 until time) add(context, key, "app", since, time, countStart = false)
        prefs.edit().remove(OPEN_KEY).remove(OPEN_PACKAGE).remove(OPEN_CLASS).remove(OPEN_SINCE)
            .putString(LAST_KEY, key).putLong(LAST_END, time).apply()
    }

    /**
     * A Brave web app opened from the home screen keeps its shortcut identity for
     * as long as the same Brave activity returns, so its alias can be shown.
     */
    private fun attribute(context: Context, pkg: String, cls: String, time: Long): String {
        val db = db(context)
        val launched = db.rawQuery(
            "SELECT id FROM launches WHERE package = ? AND time BETWEEN ? AND ? ORDER BY time DESC LIMIT 1",
            arrayOf(pkg, (time - 10_000).toString(), (time + 2_000).toString()),
        ).use { if (it.moveToFirst()) it.getString(0) else null }
        if (launched != null) {
            db.insertWithOnConflict("attribution", null, ContentValues().apply {
                put("package", pkg)
                put("class", cls)
                put("id", launched)
                put("time", time)
            }, SQLiteDatabase.CONFLICT_REPLACE)
            return launched
        }
        val remembered = db.rawQuery(
            "SELECT id FROM attribution WHERE package = ? AND class = ? AND time > ?",
            arrayOf(pkg, cls, (time - 86_400_000L).toString()),
        ).use { if (it.moveToFirst()) it.getString(0) else null }
        // Only a web app keeps a remembered identity; a plain app is its package.
        return if (remembered != null && remembered.startsWith(BRAVE_PWA_PREFIX)) remembered else pkg
    }

    private fun excluded(context: Context, start: Long, end: Long): List<LongArray> {
        val windows = mutableListOf<LongArray>()
        db(context).rawQuery(
            "SELECT start, finish FROM exclusions WHERE finish > ? AND start < ?",
            arrayOf(start.toString(), end.toString()),
        ).use { while (it.moveToNext()) windows += longArrayOf(it.getLong(0), it.getLong(1)) }
        val open = prefs(context).getLong(EXCLUDED_SINCE, 0L)
        if (open in 1 until end) windows += longArrayOf(open, Long.MAX_VALUE)
        return windows
    }

    /** Adds [start, end) minus exclusions, split at local midnight. */
    private fun add(context: Context, key: String, kind: String, start: Long, end: Long, countStart: Boolean) {
        val windows = excluded(context, start, maxOf(end, start + 1))
        val countable = countStart && windows.none { start >= it[0] && start < it[1] }
        if (countable) bump(context, day(start), key, kind, 1, 0)
        var pieces = listOf(longArrayOf(start, end))
        for (window in windows) {
            pieces = pieces.flatMap { piece ->
                if (window[1] <= piece[0] || window[0] >= piece[1]) listOf(piece)
                else listOfNotNull(
                    longArrayOf(piece[0], window[0]).takeIf { it[1] > it[0] },
                    longArrayOf(window[1], piece[1]).takeIf { it[1] > it[0] },
                )
            }
        }
        for (piece in pieces) {
            var from = piece[0]
            while (from < piece[1]) {
                val midnight = nextMidnight(from)
                val until = minOf(piece[1], midnight)
                bump(context, day(from), key, kind, 0, until - from)
                from = until
            }
        }
    }

    private fun bump(context: Context, day: Int, key: String, kind: String, count: Long, ms: Long) {
        if (count == 0L && ms <= 0L) return
        val db = db(context)
        val id = key.take(200)
        // UPDATE first, then INSERT: upsert syntax needs a newer SQLite than older tablets ship.
        val updated = db.compileStatement(
            "UPDATE usage SET count = count + ?, ms = ms + ? WHERE day = ? AND key = ?",
        ).use {
            it.bindLong(1, count)
            it.bindLong(2, ms)
            it.bindLong(3, day.toLong())
            it.bindString(4, id)
            it.executeUpdateDelete()
        }
        if (updated == 0) {
            db.insert("usage", null, ContentValues().apply {
                put("day", day)
                put("key", id)
                put("kind", kind)
                put("count", count)
                put("ms", ms)
            })
        }
    }

    private fun prune(context: Context, now: Long) {
        val cutoff = Calendar.getInstance().apply {
            timeInMillis = now
            add(Calendar.DAY_OF_YEAR, -RETENTION_DAYS)
        }
        val db = db(context)
        db.delete("usage", "day < ?", arrayOf(day(cutoff.timeInMillis).toString()))
        db.delete("exclusions", "finish < ?", arrayOf((now - MAX_SCAN - 86_400_000L).toString()))
        db.delete("launches", "time < ?", arrayOf((now - 86_400_000L).toString()))
        db.delete("attribution", "time < ?", arrayOf((now - 30L * 86_400_000L).toString()))
    }

    private fun day(time: Long): Int = Calendar.getInstance().run {
        timeInMillis = time
        get(Calendar.YEAR) * 10_000 + (get(Calendar.MONTH) + 1) * 100 + get(Calendar.DAY_OF_MONTH)
    }

    private fun nextMidnight(time: Long): Long = Calendar.getInstance().run {
        timeInMillis = time
        set(Calendar.HOUR_OF_DAY, 0)
        set(Calendar.MINUTE, 0)
        set(Calendar.SECOND, 0)
        set(Calendar.MILLISECOND, 0)
        add(Calendar.DAY_OF_YEAR, 1)
        timeInMillis
    }

    private const val BRAVE = "com.brave.browser"
    private const val BRAVE_PWA_PREFIX = "brave-pwa:"
}

class UsageHistoryWorker(context: Context, parameters: WorkerParameters) : Worker(context, parameters) {
    override fun doWork(): Result {
        runCatching { UsageHistory.ingest(applicationContext) }
        return Result.success()
    }
}
