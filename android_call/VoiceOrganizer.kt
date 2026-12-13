package io.github.quarkli.yorisoi

import android.Manifest
import android.app.Activity
import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID
import java.util.concurrent.Executors

internal object VoiceOrganizer {
    private const val CHANNEL = "yorisoi_voice_reminders"
    private const val ALARM = "io.github.quarkli.yorisoi.VOICE_REMINDER"
    private const val DAY = 86_400_000L
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    fun handle(activity: Activity, call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "notificationSettings" -> {
                notificationManager(activity)
                if (Build.VERSION.SDK_INT >= 33 &&
                    activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
                    !prefs(activity).getBoolean("asked-notification", false)) {
                    prefs(activity).edit().putBoolean("asked-notification", true).apply()
                    activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 4143)
                } else {
                    activity.startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                        .putExtra(Settings.EXTRA_APP_PACKAGE, activity.packageName))
                }
                result.success(null)
            }
            "alarmSettings" -> {
                if (Build.VERSION.SDK_INT >= 31) {
                    activity.startActivity(Intent(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM,
                        Uri.parse("package:${activity.packageName}")))
                }
                result.success(null)
            }
            "openSource" -> {
                val uri = (call.arguments as? String)?.let(Uri::parse)
                if (uri?.scheme != "https" || uri.host.isNullOrBlank() || uri.userInfo != null) {
                    result.success(false)
                } else {
                    result.success(runCatching { activity.startActivity(Intent(Intent.ACTION_VIEW, uri)) }.isSuccess)
                }
            }
            "saveMemo", "listMemos", "setReminder" -> {
                val context = activity.applicationContext
                val text = call.argument<String>("text")?.trim()
                val id = call.argument<String>("id")
                val time = call.argument<Number>("time")?.toLong()
                worker.execute {
                    val output = runCatching {
                        when (call.method) {
                            "saveMemo" -> saveMemo(context, id, text)
                            "setReminder" -> setReminder(context, id, text, time)
                            else -> mapOf("status" to "ok", "memos" to memos(context).map { it.getString("text") })
                        }
                    }.getOrElse { mapOf("status" to "unavailable") }
                    main.post { result.success(output) }
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun prefs(context: Context) =
        context.getSharedPreferences("yorisoi.voice_organizer", Context.MODE_PRIVATE)

    private fun read(context: Context, key: String): List<JSONObject> {
        val records = JSONArray(prefs(context).getString(key, "[]") ?: "[]")
        return (0 until records.length()).mapNotNull(records::optJSONObject)
    }

    private fun save(context: Context, key: String, records: List<JSONObject>) {
        check(prefs(context).edit().putString(key, JSONArray(records).toString()).commit())
    }

    private fun memos(context: Context) = read(context, "memos").takeLast(5).asReversed()

    private fun valid(id: String?, text: String?) =
        id != null && id.matches(Regex("[A-Za-z0-9_-]{1,96}")) && !text.isNullOrBlank() &&
            text.codePointCount(0, text.length) <= 120

    private fun saveMemo(context: Context, id: String?, text: String?): Map<String, Any?> {
        if (!valid(id, text)) return mapOf("status" to "invalid")
        val records = read(context, "memos")
        if (records.none { it.optString("id") == id }) {
            if (records.size >= 100) return mapOf("status" to "limit")
            save(context, "memos", records + JSONObject().put("id", id).put("text", text))
        }
        return mapOf("status" to "ok", "text" to text)
    }

    private fun notificationManager(context: Context): NotificationManager {
        val manager = context.getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(NotificationChannel(CHANNEL, "語音提醒", NotificationManager.IMPORTANCE_HIGH))
        }
        return manager
    }

    private fun canNotify(manager: NotificationManager): Boolean = manager.areNotificationsEnabled() &&
        (Build.VERSION.SDK_INT < 26 || manager.getNotificationChannel(CHANNEL)?.importance != NotificationManager.IMPORTANCE_NONE)

    private fun setReminder(context: Context, id: String?, text: String?, time: Long?): Map<String, Any?> {
        val now = System.currentTimeMillis()
        if (!valid(id, text) || time == null || time <= now || time - now > DAY * 366) {
            return mapOf("status" to "invalid_time")
        }
        if (!canNotify(notificationManager(context))) return mapOf("status" to "notifications_disabled")
        val records = read(context, "reminders")
        val previous = records.firstOrNull { it.optString("id") == id }
        if (previous == null && records.size >= 100) return mapOf("status" to "limit")
        val entry = previous ?: JSONObject().put("id", id).put("text", text).put("time", time)
        if (previous == null) save(context, "reminders", records + entry)
        val exact = try {
            schedule(context, entry)
        } catch (error: RuntimeException) {
            if (previous == null) save(context, "reminders", records)
            throw error
        }
        return mapOf("status" to "ok", "exact" to exact, "text" to entry.getString("text"), "time" to entry.getLong("time"))
    }

    private fun schedule(context: Context, entry: JSONObject): Boolean {
        val manager = context.getSystemService(AlarmManager::class.java)
        val id = entry.getString("id")
        val intent = Intent(context, VoiceReminderReceiver::class.java).setAction(ALARM)
            .setData(Uri.Builder().scheme("yorisoi-reminder").authority("local").appendPath(id).build())
        val pending = PendingIntent.getBroadcast(context, 0, intent, PendingIntent.FLAG_IMMUTABLE)
        val time = entry.getLong("time")
        if (Build.VERSION.SDK_INT < 31 || manager.canScheduleExactAlarms()) {
            try {
                manager.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, time, pending)
                return true
            } catch (_: SecurityException) {
                // Permission can change while scheduling.
            }
        }
        manager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, time, pending)
        return false
    }

    fun receive(context: Context, intent: Intent, finished: BroadcastReceiver.PendingResult) {
        worker.execute {
            try {
                val records = read(context, "reminders")
                if (intent.action == ALARM) {
                    val id = intent.data?.lastPathSegment ?: return@execute
                    val entry = records.firstOrNull { it.optString("id") == id } ?: return@execute
                    val manager = notificationManager(context)
                    if (canNotify(manager)) {
                        val open = PendingIntent.getActivity(context, 0, Intent(context, MainActivity::class.java),
                            PendingIntent.FLAG_IMMUTABLE)
                        @Suppress("DEPRECATION")
                        val builder = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(context, CHANNEL)
                            else Notification.Builder(context).setPriority(Notification.PRIORITY_HIGH)
                                .setDefaults(Notification.DEFAULT_ALL)
                        val text = entry.getString("text")
                        manager.notify(id, 1, builder.setSmallIcon(android.R.drawable.ic_dialog_info)
                            .setContentTitle("我在 · 語音提醒").setContentText(text)
                            .setStyle(Notification.BigTextStyle().bigText(text)).setContentIntent(open)
                            .setVisibility(Notification.VISIBILITY_PRIVATE).setAutoCancel(true).build())
                    }
                    save(context, "reminders", records.filterNot { it.optString("id") == id })
                } else {
                    val recent = records.filter { it.optLong("time") >= System.currentTimeMillis() - DAY }
                    for (entry in recent) runCatching { schedule(context, entry) }
                    if (recent.size != records.size) save(context, "reminders", recent)
                }
            } catch (_: Exception) {
                // A corrupt record or unavailable system service cannot crash Home.
            } finally {
                finished.finish()
            }
        }
    }
}

class VoiceReminderReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        VoiceOrganizer.receive(context.applicationContext, intent, goAsync())
    }
}
