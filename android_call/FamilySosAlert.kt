package io.github.quarkli.yorisoi

import android.Manifest
import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import kotlin.math.PI
import kotlin.math.sin

internal object FamilySosAlert {
    private const val CHANNEL = "yorisoi_sos"
    private const val SOUND_CHANNEL = "yorisoi_sos_playback"
    private const val NOTIFICATION_ID = 4138
    private const val REMINDER_DELAY = 5 * 60 * 1000L
    private const val REMINDER_DURATION = 30_000L
    internal const val ID = "familyHelpId"
    internal const val OPEN_INBOX = "io.github.quarkli.yorisoi.OPEN_FAMILY_HELP"
    private const val TEXT = "familyHelpText"
    private val handler = Handler(Looper.getMainLooper())
    private val active = mutableMapOf<String, Long>()
    private var tone: AudioTrack? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var restoreVolume: (() -> Unit)? = null
    private var playback: Runnable? = null

    fun inboxIntent(context: Context, id: String): PendingIntent {
        val open = Intent(context, MainActivity::class.java)
            .setAction(OPEN_INBOX)
            .setData(Uri.fromParts("yorisoi-help", id, null))
            .putExtra(ID, id)
            .setFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        return PendingIntent.getActivity(context, 0, open, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
    }

    fun receive(context: Context, id: String, text: String) {
        pending(context).edit().putString(id, "waiting").apply()
        notify(context, id, text, reminder = false)
        play(context, id, 1_000L)
        val alarm = context.getSystemService(AlarmManager::class.java)
        val operation = reminderIntent(context, id, text, PendingIntent.FLAG_UPDATE_CURRENT) ?: return
        val deadline = SystemClock.elapsedRealtime() + REMINDER_DELAY
        try {
            if (Build.VERSION.SDK_INT < 31 || alarm.canScheduleExactAlarms()) {
                alarm.setExactAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, deadline, operation)
            } else {
                alarm.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, deadline, operation)
            }
        } catch (_: SecurityException) {
            alarm.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, deadline, operation)
        }
    }

    fun dismiss(context: Context, id: String) {
        pending(context).edit().remove(id).apply()
        reminderIntent(context, id, null, PendingIntent.FLAG_NO_CREATE)?.let {
            context.getSystemService(AlarmManager::class.java).cancel(it)
            it.cancel()
        }
        context.getSystemService(NotificationManager::class.java).cancel(id, NOTIFICATION_ID)
        stopPlayback(id)
    }

    fun remind(context: Context, intent: Intent) {
        val id = intent.getStringExtra(ID) ?: return
        val text = intent.getStringExtra(TEXT) ?: return
        val pending = pending(context)
        if (pending.getString(id, null) != "waiting") return
        pending.edit().putString(id, "ready").apply()
        notify(context, id, text, reminder = true)
        val sound = Intent(context, FamilySosSoundService::class.java).putExtra(ID, id)
        try {
            if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(sound) else context.startService(sound)
        } catch (_: IllegalStateException) {
            playReminder(context, id)
        } catch (_: SecurityException) {
            playReminder(context, id)
        }
    }

    private fun pending(context: Context) = context.getSharedPreferences("family_sos_reminders", Context.MODE_PRIVATE)

    private fun reminderIntent(context: Context, id: String, text: String?, flags: Int): PendingIntent? {
        val target = Intent(context, FamilySosReminderReceiver::class.java)
            .setData(Uri.fromParts("yorisoi-sos", id, null))
            .putExtra(ID, id)
        if (text != null) target.putExtra(TEXT, text)
        return PendingIntent.getBroadcast(context, 0, target, flags or PendingIntent.FLAG_IMMUTABLE)
    }

    @Suppress("DEPRECATION")
    private fun notify(context: Context, id: String, text: String, reminder: Boolean) {
        if (Build.VERSION.SDK_INT >= 33 &&
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) return
        val manager = context.getSystemService(NotificationManager::class.java)
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(NotificationChannel(CHANNEL, "SOS 緊急求助", NotificationManager.IMPORTANCE_HIGH).apply {
                setSound(null, null)
                enableVibration(true)
                lockscreenVisibility = Notification.VISIBILITY_PRIVATE
            })
            Notification.Builder(context, CHANNEL)
        } else Notification.Builder(context).setPriority(Notification.PRIORITY_HIGH)
        manager.notify(id, NOTIFICATION_ID, builder
            .setSmallIcon(android.R.drawable.ic_dialog_alert)
            .setContentTitle(if (reminder) "我在 · SOS 尚未讀取" else "我在 · SOS 緊急求助")
            .setContentText(text)
            .setStyle(Notification.BigTextStyle().bigText(text))
            .setCategory(Notification.CATEGORY_ALARM)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setContentIntent(inboxIntent(context, id))
            .setAutoCancel(true)
            .build())
    }

    @Suppress("DEPRECATION")
    fun foregroundNotice(context: Context, id: String): Notification {
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            context.getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(SOUND_CHANNEL, "SOS 提示音播放", NotificationManager.IMPORTANCE_LOW),
            )
            Notification.Builder(context, SOUND_CHANNEL)
        } else Notification.Builder(context)
        return builder.setSmallIcon(android.R.drawable.ic_dialog_alert)
            .setContentTitle("正在播放 SOS 提示音")
            .setContentIntent(inboxIntent(context, id))
            .setOngoing(true)
            .build()
    }

    fun playReminder(context: Context, id: String): Boolean {
        val pending = pending(context)
        if (pending.getString(id, null) != "ready") return false
        pending.edit().remove(id).apply()
        play(context, id, REMINDER_DURATION)
        return true
    }

    fun stopPlayback(id: String) {
        active.remove(id)
        if (active.isEmpty()) {
            stopSound()
        } else {
            playback?.let {
                handler.removeCallbacks(it)
                it.run()
            }
        }
    }

    private fun play(context: Context, id: String, duration: Long) {
        active[id] = SystemClock.elapsedRealtime() + duration
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = context.getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "yorisoi:family-sos").apply {
                acquire((active.values.maxOrNull() ?: 0L) - SystemClock.elapsedRealtime() + 1_000L)
            }
        if (tone != null) {
            playback?.let {
                handler.removeCallbacks(it)
                it.run()
            }
            return
        }
        val audio = context.getSystemService(AudioManager::class.java)
        val stream = AudioManager.STREAM_ALARM
        val original = audio.getStreamVolume(stream)
        val minimum = (audio.getStreamMaxVolume(stream) + 1) / 2
        if (original < minimum) {
            runCatching { audio.setStreamVolume(stream, minimum, 0) }.onSuccess {
                restoreVolume = {
                    if (audio.getStreamVolume(stream) == minimum) {
                        runCatching { audio.setStreamVolume(stream, original, 0) }
                    }
                }
            }
        }
        tone = runCatching { startAlarmTone() }.getOrNull()
        if (tone == null) {
            stopSound()
            return
        }
        val tick = object : Runnable {
            override fun run() {
                val now = SystemClock.elapsedRealtime()
                active.entries.removeAll { it.value <= now }
                val remaining = (active.values.minOrNull() ?: now) - now
                if (remaining <= 0L) {
                    stopSound()
                    return
                }
                handler.postDelayed(this, remaining)
            }
        }
        playback = tick
        tick.run()
    }

    private fun startAlarmTone(): AudioTrack {
        val sampleRate = 24_000
        val samples = ShortArray(sampleRate)
        var phase = 0.0
        for (frame in samples.indices) {
            val frequency = if (frame < sampleRate / 2) 880.0 else 1_320.0
            phase += 2.0 * PI * frequency / sampleRate
            val envelope = minOf(1.0, frame / 120.0, (samples.lastIndex - frame) / 120.0)
            samples[frame] = (sin(phase) * envelope * Short.MAX_VALUE * 0.45).toInt().toShort()
        }
        val player = AudioTrack.Builder()
            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ALARM)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build())
            .setAudioFormat(AudioFormat.Builder().setSampleRate(sampleRate)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
            .setBufferSizeInBytes(samples.size * 2)
            .setTransferMode(AudioTrack.MODE_STATIC)
            .build()
        try {
            check(player.write(samples, 0, samples.size) == samples.size)
            check(player.setLoopPoints(0, samples.size, -1) == AudioTrack.SUCCESS)
            player.play()
            return player
        } catch (error: RuntimeException) {
            player.release()
            throw error
        }
    }

    private fun stopSound() {
        active.clear()
        playback?.let { handler.removeCallbacks(it) }
        playback = null
        tone?.release()
        tone = null
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
        restoreVolume?.invoke()
        restoreVolume = null
    }
}

class FamilySosReminderReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) = FamilySosAlert.remind(context, intent)
}

class FamilySosSoundService : Service() {
    private val handler = Handler(Looper.getMainLooper())
    private val finish = Runnable { stopSelf() }
    private val playing = mutableSetOf<String>()

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val id = intent?.getStringExtra(FamilySosAlert.ID)
        if (id == null) {
            stopSelf(startId)
            return START_NOT_STICKY
        }
        startForeground(4139, FamilySosAlert.foregroundNotice(this, id))
        if (!FamilySosAlert.playReminder(this, id)) {
            if (playing.isEmpty()) stopSelf(startId)
            return START_NOT_STICKY
        }
        playing.add(id)
        handler.removeCallbacks(finish)
        handler.postDelayed(finish, 31_000L)
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        handler.removeCallbacks(finish)
        playing.forEach(FamilySosAlert::stopPlayback)
        super.onDestroy()
    }
}
