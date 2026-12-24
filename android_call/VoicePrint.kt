package io.github.quarkli.yorisoi

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaRecorder
import android.net.ConnectivityManager
import android.os.BatteryManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import com.cloudwebrtc.webrtc.FlutterWebRTCPlugin
import com.cloudwebrtc.webrtc.audio.AudioProcessingAdapter
import com.k2fsa.sherpa.onnx.SpeakerEmbeddingExtractor
import com.k2fsa.sherpa.onnx.SpeakerEmbeddingExtractorConfig
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.Executors
import org.json.JSONArray
import org.json.JSONObject
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

/**
 * Voiceprint stage 1: measure, never act.
 *
 * During a voice assistant session this listens to the same microphone audio the
 * assistant hears (WebRTC's capture stream after echo cancellation) and to the
 * assistant's own voice before it reaches the speaker. Each user turn becomes a
 * speaker embedding on the device; only similarity scores leave it, as
 * diagnostics, so later stages can pick thresholds from real use. Audio and
 * embeddings stay on the tablet. Learned echo voiceprints are kept per assistant
 * voice and speaker route, which is what later stages use to ignore echo.
 */
object VoicePrint {
    private const val TAG = "VoicePrint"
    private const val MODEL_URL = "https://github.com/k2-fsa/sherpa-onnx/releases/download/" +
        "speaker-recongition-models/3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx"
    private const val MODEL_SHA256 = "e6af4d4c444f3dab01d991bb9b7d5af98eb979e329f6c8880a19d5553561ed25"
    private const val MODEL_BYTES = 28_281_139L
    private const val RATE = 16_000
    private const val RING = RATE * 30
    private const val FRAME = RATE / 100
    // speech_started reaches the app after the server's own padding and the network.
    private const val PREFIX = RATE * 6 / 5
    private const val MAX_TURN = RATE * 15
    private const val MIN_SPEECH = RATE * 8 / 10
    private const val RENDER_CHUNK = RATE * 3
    private const val RENDER_ACTIVE = 0.01f
    private const val RENDER_AUDIBLE = 0.003f

    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    @Volatile private var downloading = false
    private var extractor: SpeakerEmbeddingExtractor? = null
    private var appContext: Context? = null

    // Audio written on WebRTC's audio thread, read on the main thread and the worker.
    private val capture = Ring()
    private val render = Ring()
    private val renderVoiced = FloatArray(RENDER_CHUNK)
    private var renderVoicedLength = 0
    // Time and level of the last 30 s of playback frames.
    private val renderTimes = LongArray(3000)
    private val renderLevels = FloatArray(3000)
    private var renderFrameCount = 0

    // Session state, worker thread only.
    private var voice = "question"
    private var renderSum: FloatArray? = null
    private var renderCount = 0
    private val users = ArrayList<FloatArray>()
    // Worker only: this conversation's turns of each identified person, summed.
    // The same room and distance match far better than enrollment does.
    private val sessionVoices = HashMap<String, FloatArray>()
    // Kept after labelling so the speaker can still be identified; oldest dropped first.
    private val turns = LinkedHashMap<String, Turn>()

    // Main thread only.
    private var active = false
    private val starts = HashMap<String, Pair<Long, Long>>()

    private class Turn(
        val embedding: FloatArray?,
        val spread: Float?,
        val speechMs: Int,
        val overlap: Int,
        val renderDb: Int?,
        val captureDb: Int? = null,
    ) {
        var labelled = false
    }

    private class Ring {
        val samples = FloatArray(RING)
        var written = 0L
        var frames = 0L
        private var rate = 0
        private var carry = 0.0

        @Synchronized
        fun reset() {
            written = 0
            frames = 0
            carry = 0.0
        }

        /** Appends one 10 ms WebRTC frame (int16-scaled floats), downsampled to 16 kHz. */
        @Synchronized
        fun append(buffer: ByteBuffer, count: Int, sink: ((Float) -> Unit)? = null): Float {
            val floats = buffer.order(ByteOrder.nativeOrder()).asFloatBuffer()
            val n = min(count, floats.remaining())
            if (n <= 0) return 0f
            val frameRate = n * 100
            if (frameRate != rate) {
                rate = frameRate
                carry = 0.0
            }
            frames++
            var energy = 0.0
            var produced = 0
            if (frameRate % RATE == 0) {
                val factor = frameRate / RATE
                var i = 0
                while (i + factor <= n) {
                    var sum = 0f
                    for (k in 0 until factor) sum += floats.get(i + k)
                    val value = sum / factor / 32768f
                    put(value)
                    sink?.invoke(value)
                    energy += value * value
                    produced++
                    i += factor
                }
            } else {
                val step = frameRate.toDouble() / RATE
                var position = carry
                while (position < n - 1) {
                    val index = position.toInt()
                    val fraction = (position - index).toFloat()
                    val value = (floats.get(index) * (1 - fraction) +
                        floats.get(index + 1) * fraction) / 32768f
                    put(value)
                    sink?.invoke(value)
                    energy += value * value
                    produced++
                    position += step
                }
                carry = position - n
            }
            return if (produced == 0) 0f else sqrt(energy / produced).toFloat()
        }

        private fun put(value: Float) {
            samples[(written % RING).toInt()] = value
            written++
        }

        @Synchronized
        fun copy(from: Long, to: Long): FloatArray {
            val start = max(max(from, to - MAX_TURN), max(0L, written - RING + FRAME))
            val end = min(to, written)
            if (end <= start) return FloatArray(0)
            return FloatArray((end - start).toInt()) { samples[((start + it) % RING).toInt()] }
        }
    }

    private val captureProcessor = object : AudioProcessingAdapter.ExternalAudioFrameProcessing {
        override fun initialize(sampleRateHz: Int, numChannels: Int) {}
        override fun reset(newRate: Int) {}
        override fun process(numBands: Int, numFrames: Int, buffer: ByteBuffer) {
            try {
                detect(capture.append(buffer, numFrames))
            } catch (error: Throwable) {
                Log.w(TAG, "capture", error)
            }
        }
    }

    private val renderProcessor = object : AudioProcessingAdapter.ExternalAudioFrameProcessing {
        override fun initialize(sampleRateHz: Int, numChannels: Int) {}
        override fun reset(newRate: Int) {}
        override fun process(numBands: Int, numFrames: Int, buffer: ByteBuffer) {
            try {
                val start = renderVoicedLength
                val level = render.append(buffer, numFrames) { value ->
                    if (renderVoicedLength < RENDER_CHUNK) renderVoiced[renderVoicedLength++] = value
                }
                synchronized(renderTimes) {
                    val slot = renderFrameCount % renderTimes.size
                    renderTimes[slot] = SystemClock.elapsedRealtime()
                    renderLevels[slot] = level
                    renderFrameCount++
                }
                if (level < RENDER_ACTIVE) {
                    renderVoicedLength = start // Keep only the assistant's voiced frames.
                    return
                }
                if (renderVoicedLength >= RENDER_CHUNK) {
                    val chunk = renderVoiced.copyOf()
                    renderVoicedLength = 0
                    worker.execute { learnAssistant(chunk) }
                }
            } catch (error: Throwable) {
                Log.w(TAG, "render", error)
            }
        }
    }

    // Local speech detection while the assistant talks (audio thread). The server's
    // detector cuts playback the moment it hears anything, its own echo included, so
    // during playback the app listens for itself and decides.
    private const val SPEECH_LEVEL = 0.006f // about -44 dBFS after echo cancellation
    private const val SPEECH_START_FRAMES = 20 // 200 ms of the last 300 ms
    private const val SPEECH_END_FRAMES = 60 // 600 ms of quiet
    @Volatile private var listening = false
    private var speaking = false
    private val recent = BooleanArray(30)
    private var recentIndex = 0
    private var recentLoud = 0
    private var quiet = 0
    private var speechPeak = 0f
    private var channel: MethodChannel? = null

    private fun detect(level: Float) {
        if (!listening) return
        val loud = level >= SPEECH_LEVEL
        if (recent[recentIndex]) recentLoud--
        recent[recentIndex] = loud
        if (loud) recentLoud++
        recentIndex = (recentIndex + 1) % recent.size
        if (!speaking) {
            if (recentLoud >= SPEECH_START_FRAMES) {
                speaking = true
                quiet = 0
                speechPeak = level
                main.post { channel?.invokeMethod("speech", mapOf("state" to "start")) }
            }
            return
        }
        speechPeak = max(speechPeak, level)
        quiet = if (loud) 0 else quiet + 1
        if (quiet >= SPEECH_END_FRAMES) {
            speaking = false
            val db = Math.round(20 * Math.log10(max(speechPeak, 1e-5f).toDouble())).toInt()
            main.post { channel?.invokeMethod("speech", mapOf("state" to "stop", "db" to db)) }
        }
    }

    private fun listen(on: Boolean) {
        if (on && !listening) {
            speaking = false
            recent.fill(false)
            recentLoud = 0
        }
        listening = on && active
    }

    fun bind(context: Context, messenger: BinaryMessenger) {
        appContext = context.applicationContext
        val voiceChannel = MethodChannel(messenger, "yorisoi/voiceprint")
        channel = voiceChannel
        voiceChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> result.success(start(context.applicationContext,
                    call.argument<String>("voice") ?: "question"))
                "listen" -> {
                    listen(call.argument<Boolean>("on") == true)
                    result.success(listening)
                }
                "stop" -> result.success(stop())
                "identify" -> {
                    // Who said the turn [item]: the closest enrolled person, without
                    // learning from it. Waits for the turn's analysis on the worker.
                    val item = call.argument<String>("item")
                    if (item == null || !active) {
                        result.success(null)
                    } else {
                        val context = context.applicationContext
                        val mode = if (route(context).docked) "docked" else "handheld"
                        worker.execute {
                            val answer = try {
                                identify(context, item, mode)
                            } catch (error: Throwable) {
                                Log.w(TAG, "identify", error)
                                null
                            }
                            main.post { result.success(answer) }
                        }
                    }
                }
                "share" -> {
                    prefs(context.applicationContext).edit()
                        .putBoolean("share", call.argument<Boolean>("on") != false).apply()
                    result.success(null)
                }
                "mark" -> {
                    mark(call.argument<String>("event"), call.argument<String>("item"))
                    result.success(null)
                }
                "people" -> result.success(peopleStatus(context.applicationContext))
                "prepare" -> {
                    // Fetch the model for enrollment, over any network: someone asked for it.
                    if (supported() && !modelReady(context.applicationContext)) {
                        download(context.applicationContext, anyNetwork = true)
                    }
                    result.success(peopleStatus(context.applicationContext))
                }
                "recordStart" -> result.success(recordStart(context.applicationContext))
                "recordStop" -> recordStop(context.applicationContext, result)
                "enrollSave" -> {
                    val name = call.argument<String>("name")?.trim().orEmpty()
                    val role = call.argument<String>("role")
                    val id = call.argument<String>("id")
                    val mode = if (route(context.applicationContext).docked) "docked" else "handheld"
                    worker.execute {
                        val saved = if (name.isEmpty() || (role != "elder" && role != "family")) false
                            else saveEnrollment(context.applicationContext, name, role, id, mode)
                        main.post { result.success(saved) }
                    }
                }
                "enrollCancel" -> {
                    worker.execute { enrollment.clear(); releaseIfIdle() }
                    result.success(null)
                }
                "remove" -> {
                    val id = call.argument<String>("id")
                    worker.execute {
                        val people = loadPeople(context.applicationContext)
                        people.removeAll { it.id == id }
                        savePeople(context.applicationContext, people)
                        main.post { result.success(null) }
                    }
                }
                "calibrate" -> {
                    prefs(context.applicationContext).edit()
                        .putBoolean("calibrate", call.argument<Boolean>("on") != false).apply()
                    result.success(null)
                }
                "probe" -> {
                    // How much the voice heard so far sounds like this session's
                    // speakers and like the assistant (null without the model).
                    val item = call.argument<String>("item")
                    val start = item?.let { starts[it] }
                    if (start == null || !active) {
                        result.success(null)
                    } else {
                        val samples = capture.copy(start.first, capture.written)
                        worker.execute {
                            val scores = try {
                                probe(samples)
                            } catch (error: Throwable) {
                                Log.w(TAG, "probe", error)
                                null
                            }
                            main.post { result.success(scores) }
                        }
                    }
                }
                "label" -> {
                    val item = call.argument<String>("item")
                    val label = call.argument<String>("label")
                    if (item == null || label == null || !active) {
                        result.success(null)
                    } else {
                        val route = route(context.applicationContext)
                        worker.execute {
                            val scores = try {
                                score(item, label, route)
                            } catch (error: Throwable) {
                                Log.w(TAG, "score", error)
                                null
                            }
                            main.post { result.success(scores) }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun supported() = Build.SUPPORTED_ABIS.firstOrNull() == "arm64-v8a"

    private fun modelFile(context: Context) = File(context.noBackupFilesDir, "voiceprint/campplus.onnx")

    private fun modelReady(context: Context) = modelFile(context).let { it.isFile && it.length() == MODEL_BYTES }

    private fun prefs(context: Context) = context.getSharedPreferences("voiceprint", Context.MODE_PRIVATE)

    // ---- Enrollment: people read a few sentences on this tablet. The voiceprints
    // stay here (private app storage, excluded from backup); nothing is uploaded.

    /** One enrolled person: the enrollment voiceprint and, learned in conversation, how they sound docked and handheld. */
    private class Person(
        val id: String,
        val name: String,
        val role: String,
        var base: FloatArray,
        val adapted: HashMap<String, Pair<FloatArray, Float>>,
        // Modes read aloud in enrollment (docked, handheld), and how many readings.
        val trained: MutableSet<String> = HashSet(),
        var readings: Int = 1,
    ) {
        fun similarity(embedding: FloatArray, mode: String): Float {
            var best = cosine(embedding, base)
            adapted[mode]?.let { best = max(best, cosine(embedding, normalize(it.first.copyOf()))) }
            return best
        }
    }

    private var people: MutableList<Person>? = null
    private val enrollment = ArrayList<FloatArray>()
    @Volatile private var recorder: AudioRecord? = null
    private var recording: Thread? = null
    private val recorded = FloatArray(RATE * 10)
    @Volatile private var recordedLength = 0

    private fun loadPeople(context: Context): MutableList<Person> {
        people?.let { return it }
        val loaded = ArrayList<Person>()
        try {
            val array = JSONArray(prefs(context).getString("people", "[]"))
            for (i in 0 until array.length()) {
                val item = array.getJSONObject(i)
                val adapted = HashMap<String, Pair<FloatArray, Float>>()
                item.optJSONObject("adapted")?.let { modes ->
                    for (mode in modes.keys()) {
                        val entry = modes.getJSONObject(mode)
                        adapted[mode] = Pair(floats(entry.getJSONArray("v")), entry.getDouble("w").toFloat())
                    }
                }
                val trained = HashSet<String>()
                item.optJSONArray("trained")?.let { modes ->
                    for (m in 0 until modes.length()) trained.add(modes.getString(m))
                }
                loaded.add(Person(item.getString("id"), item.getString("name"), item.getString("role"),
                    floats(item.getJSONArray("base")), adapted, trained, item.optInt("readings", 1)))
            }
        } catch (error: Throwable) {
            Log.w(TAG, "people", error)
        }
        people = loaded
        return loaded
    }

    private fun savePeople(context: Context, list: MutableList<Person>) {
        people = list
        val array = JSONArray()
        for (person in list) {
            val adapted = JSONObject()
            for ((mode, entry) in person.adapted) {
                adapted.put(mode, JSONObject().put("v", JSONArray(entry.first.map { it.toDouble() }))
                    .put("w", entry.second.toDouble()))
            }
            array.put(JSONObject().put("id", person.id).put("name", person.name).put("role", person.role)
                .put("base", JSONArray(person.base.map { it.toDouble() })).put("adapted", adapted)
                .put("trained", JSONArray(person.trained.toList())).put("readings", person.readings))
        }
        prefs(context).edit().putString("people", array.toString()).apply()
    }

    private fun floats(array: JSONArray) = FloatArray(array.length()) { array.getDouble(it).toFloat() }

    private fun shareSpeakers(context: Context) = prefs(context).getBoolean("share", true)

    /** The closest enrolled person to the turn [item], with similarity and margin in percent. */
    private fun identify(context: Context, item: String, mode: String): Map<String, Any>? {
        val turn = turns[item] ?: return null
        val answer = HashMap<String, Any>()
        answer["speechMs"] = turn.speechMs
        val embedding = turn.embedding ?: return answer
        val list = synchronized(this) { loadPeople(context).toList() }
        if (list.isEmpty()) return answer
        val ranked = list.map { Pair(it, it.similarity(embedding, mode)) }.sortedByDescending { it.second }
        val (best, similarity) = ranked[0]
        val margin = if (ranked.size > 1) similarity - ranked[1].second else similarity
        // How much it sounds like each person identified earlier in this conversation.
        val session = list.mapNotNull { person ->
            sessionVoices[person.id]?.let { Pair(person, cosine(embedding, normalize(it.copyOf()))) }
        }.sortedByDescending { it.second }
        val heard = session.firstOrNull()
        val heardMargin = heard?.let { (first, score) ->
            score - (session.getOrNull(1)?.second ?: 0f)
        } ?: 0f
        val byEnrollment = (similarity >= 0.45f && margin >= 0.10f) || (similarity >= 0.38f && margin >= 0.20f)
        val bySession = heard != null && heard.second >= 0.60f && heardMargin >= 0.10f
        val person = when {
            byEnrollment -> best
            bySession -> heard!!.first
            else -> best
        }
        answer["id"] = person.id
        answer["name"] = person.name
        answer["role"] = person.role
        answer["similarity"] = percent(similarity)
        answer["margin"] = percent(margin.coerceIn(0f, 1f))
        heard?.let { answer["session"] = percent(it.second) }
        answer["matched"] = byEnrollment || bySession
        if (byEnrollment || bySession) {
            val sum = sessionVoices.getOrPut(person.id) { FloatArray(embedding.size) }
            for (i in sum.indices) sum[i] += embedding[i]
        }
        return answer
    }

    private fun peopleStatus(context: Context): Map<String, Any> {
        val model = when {
            !supported() -> "unsupported"
            modelReady(context) -> "ready"
            downloading -> "downloading"
            else -> "missing"
        }
        val list = synchronized(this) { loadPeople(context).toList() }
        return mapOf(
            "model" to model,
            "calibrate" to prefs(context).getBoolean("calibrate", true),
            "share" to shareSpeakers(context),
            "docked" to route(context).docked,
            "people" to list.map { mapOf("id" to it.id, "name" to it.name, "role" to it.role,
                "adapted" to it.adapted.keys.toList(), "trained" to it.trained.toList()) },
        )
    }

    private fun recordStart(context: Context): Boolean {
        if (recorder != null || active || !modelReady(context)) return false
        val size = max(AudioRecord.getMinBufferSize(RATE, AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT), RATE / 5)
        val record = try {
            // The same voice processing as conversations, so the voiceprints match.
            AudioRecord(MediaRecorder.AudioSource.VOICE_COMMUNICATION, RATE,
                AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, size)
        } catch (error: Throwable) {
            Log.w(TAG, "record", error)
            return false
        }
        if (record.state != AudioRecord.STATE_INITIALIZED) {
            record.release()
            return false
        }
        recordedLength = 0
        record.startRecording()
        recorder = record
        recording = Thread {
            val buffer = ShortArray(RATE / 10)
            while (recorder === record) {
                val read = record.read(buffer, 0, buffer.size)
                if (read <= 0) continue
                val room = min(read, recorded.size - recordedLength)
                for (i in 0 until room) recorded[recordedLength + i] = buffer[i] / 32768f
                recordedLength += room
            }
        }.also { it.start() }
        return true
    }

    /** Stops recording one sentence; answers how much speech it held and whether it counts. */
    private fun recordStop(context: Context, result: MethodChannel.Result) {
        val record = recorder
        if (record == null) {
            result.success(null)
            return
        }
        recorder = null
        recording?.join(500)
        recording = null
        try {
            record.stop()
        } catch (_: Throwable) {
        }
        record.release()
        val samples = recorded.copyOf(recordedLength)
        worker.execute {
            val speech = voiced(samples)
            var embedding: FloatArray? = null
            if (speech.size >= RATE * 3 / 2) {
                load(modelFile(context))
                embedding = embed(speech)
                embedding?.let { enrollment.add(it) }
            }
            val outcome = mapOf("speechMs" to speech.size * 1000 / RATE, "ok" to (embedding != null),
                "count" to enrollment.size)
            main.post { result.success(outcome) }
        }
    }

    /**
     * Saves four readings: a new person, or with [id] more training for someone
     * enrolled, added (not replacing) to how they sound in [mode].
     */
    private fun saveEnrollment(context: Context, name: String, role: String, id: String?, mode: String): Boolean {
        if (enrollment.size < 3) return false
        val reading = FloatArray(enrollment[0].size)
        for (embedding in enrollment) for (i in reading.indices) reading[i] += embedding[i]
        normalize(reading)
        enrollment.clear()
        // A reading weighs as much as ten clear turns of auto-calibration.
        val readingWeight = 10f
        synchronized(this) {
            val list = loadPeople(context)
            val person = id?.let { wanted -> list.firstOrNull { it.id == wanted } }
            if (person == null) {
                list.removeAll { it.name == name && it.role == role }
                list.add(Person(UUID.randomUUID().toString(), name, role, reading.copyOf(),
                    hashMapOf(mode to Pair(reading, readingWeight)), hashSetOf(mode)))
            } else {
                val n = person.readings.toFloat()
                person.base = normalize(FloatArray(reading.size) { (person.base[it] * n + reading[it]) / (n + 1) })
                person.readings++
                val (old, weight) = person.adapted[mode] ?: Pair(FloatArray(reading.size), 0f)
                person.adapted[mode] = Pair(FloatArray(reading.size) {
                    (old[it] * weight + reading[it] * readingWeight) / (weight + readingWeight)
                }, min(weight + readingWeight, 40f))
                person.trained.add(mode)
            }
            savePeople(context, list)
        }
        releaseIfIdle()
        return true
    }

    private fun releaseIfIdle() {
        if (!active) {
            extractor?.release()
            extractor = null
        }
    }

    /** Best and runner-up enrolled match for a turn; learns from clear matches. */
    private fun matchPeople(embedding: FloatArray, mode: String, learn: Boolean,
                            scores: HashMap<String, Any>) {
        val context = appContext ?: return
        val list = synchronized(this) { loadPeople(context) }
        if (list.isEmpty()) return
        val ranked = list.map { Pair(it, it.similarity(embedding, mode)) }.sortedByDescending { it.second }
        val (best, similarity) = ranked[0]
        val margin = if (ranked.size > 1) similarity - ranked[1].second else similarity
        scores["enrolled"] = percent(similarity)
        scores["margin"] = percent(margin.coerceIn(0f, 1f))
        scores["role"] = if (similarity >= 0.45f) best.role else "unknown"
        // Auto-calibration: a clear match teaches how this person sounds here.
        if (learn && similarity >= 0.55f && margin >= 0.10f && prefs(context).getBoolean("calibrate", true)) {
            val (old, weight) = best.adapted[mode] ?: Pair(FloatArray(embedding.size), 0f)
            val w = min(weight, 39f)
            best.adapted[mode] = Pair(FloatArray(embedding.size) { (old[it] * w + embedding[it]) / (w + 1) }, w + 1)
            synchronized(this) { savePeople(context, list) }
            scores["adapted"] = true
        }
    }

    /** Starts listening; the status says whether speaker embeddings are available too. */
    private fun start(context: Context, voiceName: String): Map<String, Any> {
        val controller = FlutterWebRTCPlugin.sharedSingleton?.audioProcessingController
            ?: return mapOf("status" to "no_webrtc", "listen" to false)
        val model = modelFile(context)
        val status = when {
            !supported() -> "unsupported"
            !model.isFile || model.length() != MODEL_BYTES -> {
                download(context)
                "downloading"
            }
            else -> "ready"
        }
        if (!active) {
            active = true
            starts.clear()
            capture.reset()
            render.reset()
            renderVoicedLength = 0
            synchronized(renderTimes) { renderFrameCount = 0 }
            worker.execute {
                voice = voiceName
                renderSum = null
                renderCount = 0
                users.clear()
                turns.clear()
                sessionVoices.clear()
                if (status == "ready") load(model)
            }
            controller.capturePostProcessing.addProcessor(captureProcessor)
            controller.renderPreProcessing.addProcessor(renderProcessor)
        }
        return mapOf("status" to status, "listen" to true, "share" to shareSpeakers(context),
            "people" to synchronized(this) { loadPeople(context).size })
    }

    private fun stop(): Map<String, Any> {
        val stats = mapOf("capture" to capture.frames, "render" to render.frames)
        if (!active) return stats
        active = false
        listening = false
        starts.clear()
        FlutterWebRTCPlugin.sharedSingleton?.audioProcessingController?.let {
            it.capturePostProcessing.removeProcessor(captureProcessor)
            it.renderPreProcessing.removeProcessor(renderProcessor)
        }
        worker.execute {
            turns.clear()
            users.clear()
            extractor?.release()
            extractor = null
        }
        return stats
    }

    private fun load(model: File) {
        if (extractor != null) return
        extractor = try {
            SpeakerEmbeddingExtractor(SpeakerEmbeddingExtractorConfig(
                model = model.absolutePath, numThreads = 1))
        } catch (error: Throwable) {
            Log.w(TAG, "load", error)
            null
        }
    }

    private fun mark(event: String?, item: String?) {
        if (!active || item == null) return
        val now = SystemClock.elapsedRealtime()
        when (event) {
            "start" -> {
                if (starts.size > 20) starts.clear()
                starts[item] = Pair(capture.written - PREFIX, now)
            }
            "stop" -> {
                val (from, startedAt) = starts.remove(item) ?: return
                val samples = withoutPlayback(capture.copy(from, capture.written), now)
                val (overlap, renderDb) = renderDuring(startedAt, now)
                worker.execute {
                    turns[item] = analyze(samples, overlap, renderDb)
                    while (turns.size > 24) turns.remove(turns.keys.first())
                }
            }
        }
    }

    /**
     * The turn's audio without the 10 ms frames heard while the assistant was
     * audible (within 60 ms): the lead-in before someone starts often holds the
     * end of the assistant's reply, which pulls the voiceprint towards its voice.
     * Kept whole if too little would be left.
     */
    private fun withoutPlayback(samples: FloatArray, endedAt: Long): FloatArray {
        val frames = samples.size / FRAME
        if (frames == 0) return samples
        val loud = ArrayList<Long>()
        synchronized(renderTimes) {
            val count = min(renderFrameCount, renderTimes.size)
            val from = endedAt - frames * 10L - 60
            for (i in 0 until count) {
                if (renderTimes[i] >= from && renderLevels[i] >= RENDER_AUDIBLE) loud.add(renderTimes[i])
            }
        }
        if (loud.isEmpty()) return samples
        loud.sort()
        val keep = (0 until frames).filter { frame ->
            val time = endedAt - (frames - frame) * 10L
            val index = loud.binarySearch(time).let { if (it < 0) -it - 1 else it }
            val near = (index < loud.size && loud[index] - time <= 60) ||
                (index > 0 && time - loud[index - 1] <= 60)
            !near
        }
        if (keep.size * FRAME < RATE / 2 || keep.size == frames) return samples
        val out = FloatArray(keep.size * FRAME)
        keep.forEachIndexed { index, frame -> System.arraycopy(samples, frame * FRAME, out, index * FRAME, FRAME) }
        return out
    }

    /**
     * Percent of the turn's 10 ms frames during which the assistant was audible,
     * and the loudest playback level then, in dBFS (null when nothing played).
     */
    private fun renderDuring(from: Long, to: Long): Pair<Int, Int?> {
        val total = ((to - from) / 10).toInt()
        if (total <= 0) return Pair(0, null)
        var audible = 0
        var peak = 0f
        synchronized(renderTimes) {
            val count = min(renderFrameCount, renderTimes.size)
            for (i in 0 until count) {
                if (renderTimes[i] !in from..to) continue
                val level = renderLevels[i]
                if (level >= RENDER_AUDIBLE) audible++
                peak = max(peak, level)
            }
        }
        val db = if (peak > 0f) max(-100, Math.round(20 * Math.log10(peak.toDouble())).toInt()) else null
        return Pair(min(100, audible * 100 / total), db)
    }

    private fun analyze(samples: FloatArray, overlap: Int, renderDb: Int?): Turn {
        val speech = voiced(samples)
        val speechMs = speech.size * 1000 / RATE
        var peak = 0f
        for (frame in 0 until speech.size / FRAME) {
            var sum = 0f
            for (i in frame * FRAME until (frame + 1) * FRAME) sum += speech[i] * speech[i]
            peak = max(peak, sqrt(sum / FRAME))
        }
        val captureDb = if (peak > 0f) max(-100, Math.round(20 * Math.log10(peak.toDouble())).toInt()) else null
        if (speech.size < MIN_SPEECH) return Turn(null, null, speechMs, overlap, renderDb, captureDb)
        val embedding = embed(speech)
        var spread: Float? = null
        if (embedding != null && speech.size >= RATE * 3) {
            // Embeddings of 1.5 s pieces disagree when two people talk in one turn.
            val window = RATE * 3 / 2
            val pieces = (0 until min(6, speech.size / window)).mapNotNull {
                embed(speech.copyOfRange(it * window, (it + 1) * window))
            }
            for (i in pieces.indices) for (j in i + 1 until pieces.size) {
                val similarity = cosine(pieces[i], pieces[j])
                spread = min(spread ?: similarity, similarity)
            }
        }
        return Turn(embedding, spread, speechMs, overlap, renderDb, captureDb)
    }

    /** Keeps the 10 ms frames loud enough to be speech. */
    private fun voiced(samples: FloatArray): FloatArray {
        val count = samples.size / FRAME
        if (count == 0) return FloatArray(0)
        val levels = FloatArray(count) { frame ->
            var sum = 0f
            for (i in frame * FRAME until (frame + 1) * FRAME) sum += samples[i] * samples[i]
            sqrt(sum / FRAME)
        }
        val floor = max(0.004f, (levels.maxOrNull() ?: 0f) * 0.03f)
        val kept = (0 until count).filter { levels[it] >= floor }
        val out = FloatArray(kept.size * FRAME)
        kept.forEachIndexed { index, frame ->
            System.arraycopy(samples, frame * FRAME, out, index * FRAME, FRAME)
        }
        return out
    }

    private fun embed(samples: FloatArray): FloatArray? {
        val extractor = extractor ?: return null
        val stream = extractor.createStream()
        return try {
            stream.acceptWaveform(samples, RATE)
            stream.inputFinished()
            if (extractor.isReady(stream)) normalize(extractor.compute(stream)) else null
        } finally {
            stream.release()
        }
    }

    private fun probe(samples: FloatArray): Map<String, Any>? {
        val speech = voiced(samples)
        if (speech.size < RATE / 2) return null
        val embedding = embed(speech) ?: return null
        val scores = HashMap<String, Any>()
        scores["speechMs"] = speech.size * 1000 / RATE
        users.maxOfOrNull { cosine(embedding, it) }?.let { scores["user"] = percent(it) }
        renderSum?.let { scores["render"] = percent(cosine(embedding, normalize(it.copyOf()))) }
        appContext?.let { matchPeople(embedding, if (route(it).docked) "docked" else "handheld", false, scores) }
        return scores
    }

    private fun learnAssistant(chunk: FloatArray) {
        val embedding = embed(chunk) ?: return
        val sum = renderSum ?: FloatArray(embedding.size).also { renderSum = it }
        for (i in sum.indices) sum[i] += embedding[i]
        renderCount++
    }

    private fun score(item: String, label: String, route: Route): Map<String, Any>? {
        val turn = turns[item] ?: return null
        if (turn.labelled) return null
        turn.labelled = true
        val scores = HashMap<String, Any>()
        scores["speechMs"] = turn.speechMs
        scores["overlap"] = turn.overlap
        scores["route"] = route.name
        scores["docked"] = route.docked
        turn.renderDb?.let { scores["renderDb"] = it }
        turn.captureDb?.let { scores["captureDb"] = it }
        if (extractor == null) scores["model"] = false
        val embedding = turn.embedding ?: return scores
        turn.spread?.let { scores["spread"] = percent(it) }
        renderSum?.let { scores["render"] = percent(cosine(embedding, normalize(it.copyOf()))) }
        // Docked and handheld sound different even when both report the built-in speaker.
        val key = "echo_${voice}_${route.name}_${if (route.docked) "docked" else "handheld"}"
        val prefs = appContext?.getSharedPreferences("voiceprint", Context.MODE_PRIVATE)
        val echo = prefs?.getString(key, null)?.split(',')?.mapNotNull { it.toFloatOrNull() }
        if (echo != null && echo.size == embedding.size + 1) {
            val centroid = normalize(FloatArray(embedding.size) { echo[it + 1] })
            scores["echo"] = percent(cosine(embedding, centroid))
        }
        users.maxOfOrNull { cosine(embedding, it) }?.let { scores["user"] = percent(it) }
        matchPeople(embedding, if (route.docked) "docked" else "handheld",
            learn = (label == "turn" || label == "interrupt") && turn.speechMs >= 1500, scores = scores)
        when (label) {
            "echo" -> {
                // Learn how the assistant sounds through this speaker, as a running mean.
                val weight = min(echo?.firstOrNull() ?: 0f, 49f)
                val mean = FloatArray(embedding.size) {
                    val old = if (echo != null && echo.size == embedding.size + 1) echo[it + 1] else 0f
                    (old * weight + embedding[it]) / (weight + 1)
                }
                prefs?.edit()?.putString(key,
                    (listOf(weight + 1) + mean.toList()).joinToString(","))?.apply()
            }
            "turn", "interrupt" -> {
                users.add(embedding)
                if (users.size > 20) users.removeAt(0)
            }
        }
        return scores
    }

    class Route(val name: String, val docked: Boolean)

    private fun route(context: Context): Route {
        val audio = context.getSystemService(AudioManager::class.java)
        val outputs = audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        val device = if (Build.VERSION.SDK_INT >= 31) audio.communicationDevice else null
        val type = device?.type ?: outputs.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }?.type
        val name = when (type) {
            AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "speaker"
            AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> "earpiece"
            AudioDeviceInfo.TYPE_DOCK -> "dock"
            AudioDeviceInfo.TYPE_USB_DEVICE, AudioDeviceInfo.TYPE_USB_HEADSET,
            AudioDeviceInfo.TYPE_USB_ACCESSORY -> "usb"
            AudioDeviceInfo.TYPE_BLUETOOTH_SCO, AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> "bluetooth"
            AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_WIRED_HEADPHONES -> "wired"
            else -> "other"
        }
        val dockDevice = outputs.any {
            it.type == AudioDeviceInfo.TYPE_DOCK || (Build.VERSION.SDK_INT >= 33 && it.type == 31)
        }
        val battery = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val plugged = battery?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0
        return Route(name, dockDevice || plugged == 8 /* BATTERY_PLUGGED_DOCK */)
    }

    private fun download(context: Context, anyNetwork: Boolean = false) {
        if (downloading) return
        val connectivity = context.getSystemService(ConnectivityManager::class.java)
        if (!anyNetwork && connectivity?.isActiveNetworkMetered != false) return
        downloading = true
        Thread {
            val target = modelFile(context)
            val part = File(target.parentFile, "campplus.onnx.part")
            try {
                target.parentFile?.mkdirs()
                val digest = MessageDigest.getInstance("SHA-256")
                val connection = URL(MODEL_URL).openConnection() as HttpURLConnection
                connection.connectTimeout = 20_000
                connection.readTimeout = 30_000
                connection.inputStream.use { input ->
                    part.outputStream().use { output ->
                        val buffer = ByteArray(64 * 1024)
                        var total = 0L
                        while (true) {
                            val read = input.read(buffer)
                            if (read < 0) break
                            total += read
                            if (total > MODEL_BYTES) error("model too large")
                            digest.update(buffer, 0, read)
                            output.write(buffer, 0, read)
                        }
                    }
                }
                val hash = digest.digest().joinToString("") { "%02x".format(it) }
                if (hash != MODEL_SHA256) error("model hash mismatch")
                if (!part.renameTo(target)) error("model rename failed")
            } catch (error: Throwable) {
                Log.w(TAG, "download", error)
                part.delete()
            } finally {
                downloading = false
            }
        }.start()
    }

    private fun normalize(vector: FloatArray): FloatArray {
        var sum = 0f
        for (value in vector) sum += value * value
        val norm = sqrt(sum)
        if (norm > 0f) for (i in vector.indices) vector[i] /= norm
        return vector
    }

    private fun cosine(a: FloatArray, b: FloatArray): Float {
        var dot = 0f
        for (i in 0 until min(a.size, b.size)) dot += a[i] * b[i]
        return dot
    }

    private fun percent(value: Float) = Math.round(value.coerceIn(-1f, 1f) * 100)
}
