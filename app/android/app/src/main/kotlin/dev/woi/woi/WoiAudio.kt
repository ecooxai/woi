package dev.woi.woi

import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.AudioRecordingConfiguration
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaPlayer
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.NoiseSuppressor
import android.util.Log
import io.flutter.plugin.common.EventChannel
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/**
 * PCM16 / 24 kHz / mono capture and playback for the direct realtime
 * backends (gpt-live uses flutter_webrtc's own audio device module).
 *
 * The route (WoiAudioRoute) picks the call path (default: call mode,
 * VOICE_COMMUNICATION capture, voice-call playback) or the media path. The
 * mic yields to other apps: while another app records, Woi's AudioRecord is
 * released and the call mode dropped; it comes back when that recording
 * ends. The player pauses its AudioTrack after a second without data so an
 * idle Woi keeps the audio HAL asleep.
 */
object WoiAudio {
    private const val RATE = 24000
    // 80 ms: each chunk costs a thread wakeup, a platform-channel hop and a
    // WebSocket message; 40 ms chunks made listening ~18% CPU, 80 ms ~12%.
    // Server VAD and the local barge-in detector see audio <= 40 ms later.
    private const val CHUNK_BYTES = RATE * 2 * 80 / 1000
    // MediaRecorder.AudioSource.HOTWORD (@SystemApi): always-on hotword
    // clients do not count as "another app using the mic".
    private const val HOTWORD_SOURCE = 1999

    // ---------------- microphone ----------------

    @Volatile private var record: AudioRecord? = null

    /** What the last mic open got, for the settings / diagnostics. */
    @Volatile var status = "not started"
        private set
    @Volatile private var micThread: Thread? = null
    @Volatile private var aec: AcousticEchoCanceler? = null
    @Volatile private var ns: NoiseSuppressor? = null
    @Volatile private var mediaEcho: WoiMediaEchoCanceller? = null

    // The Dart side's mic stream: open while [micSink] is set, even when the
    // recorder itself is released because another app is recording.
    private var micSink: EventChannel.EventSink? = null
    private var micAec = true
    @Volatile private var ourSession = 0
    private var yielded = false
    // One self-heal restart per mic open (see the dead-mic check below).
    private var healed = false
    private var healNoted = false
    @Volatile private var micZeros = false
    private var recCallback: AudioManager.AudioRecordingCallback? = null

    val micHandler = object : EventChannel.StreamHandler {
        override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
            // The early start (or its release) is still running on the audio
            // thread: take over once it is done (the chunks wait in [early]).
            if (whenIdle { listenQueued = false; onListen(arguments, events) }) {
                listenQueued = true
                return
            }
            try {
                val args = arguments as? Map<*, *>
                val aecArg = args?.get("aec") as? Boolean ?: true
                val routeArg = args?.get("route") as? String
                WoiBridge.appContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
                    .putBoolean(KEY_AEC, aecArg).putString(KEY_ROUTE, routeArg).apply()
                if (adoptEarly(events, aecArg, routeArg)) return
                // The early recorder did not match and is being released.
                if (whenIdle { onListen(arguments, events) }) return
                micAec = aecArg
                if (WoiAudioRoute.setRoute(routeArg)) playerClose()
                openMic(events)
            } catch (e: Throwable) {
                events.error("mic", e.message ?: e.toString(), null)
            }
        }

        override fun onCancel(arguments: Any?) {
            if (whenIdle { closeMic() }) {
                listenQueued = false
                return
            }
            closeMic()
        }
    }

    // ---------------- audio thread ----------------
    //
    // The early start runs here so the panel and the engine never wait on it
    // (entering call mode took 4.9 s on a MI 8 while another app played
    // media). Everything else of the mic stays on the main thread. While a
    // job runs ([busy]) the main thread leaves the recorder and the call mode
    // alone: Dart's mic open/close wait in [afterBusy] and run, in order,
    // once it is done. So no recorder is touched from two threads at once.

    private val audio: Handler by lazy { Handler(HandlerThread("woi-audio").apply { start() }.looper) }
    private var busy = false
    // Dart's mic open waits in [afterBusy]: it takes the early recorder over
    // when the start is done, so the panel going meanwhile leaves it alone.
    private var listenQueued = false
    private val afterBusy = java.util.ArrayDeque<() -> Unit>()

    /** Runs [work] on the audio thread, then [done] on the main thread. */
    private fun offMain(work: () -> Unit, done: (Throwable?) -> Unit) {
        busy = true
        audio.post {
            val err = try { work(); null } catch (e: Throwable) { e }
            WoiBridge.main.post {
                busy = false
                try { done(err) } catch (e: Throwable) { Log.w(WoiBridge.TAG, "audio job", e) }
                while (!busy && afterBusy.isNotEmpty()) afterBusy.removeFirst()()
            }
        }
    }

    /** Defers [f] while an audio-thread job runs; false: run it now. Main thread. */
    private fun whenIdle(f: () -> Unit): Boolean {
        if (!busy) return false
        afterBusy.addLast(f)
        return true
    }

    private fun am(): AudioManager = WoiBridge.appContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager

    private fun openMic(events: EventChannel.EventSink) {
        closeMic()
        micSink = events
        healed = false
        healNoted = false
        val cb = object : AudioManager.AudioRecordingCallback() {
            override fun onRecordingConfigChanged(configs: MutableList<AudioRecordingConfiguration>) = evaluate(configs)
        }
        recCallback = cb
        am().registerAudioRecordingCallback(cb, WoiBridge.main)
        if (!WoiLiveReplay.ownsMic && othersRecording(am().activeRecordingConfigurations)) {
            yield()
        } else {
            startRecord()
        }
    }

    // ---------------- early capture (assist activation) ----------------
    //
    // The assist gesture starts recording right away, before Dart (cold start:
    // engine + controller init, ~1-2 s) opens its mic stream. The chunks wait
    // here; the Dart mic open adopts the running recorder and gets them first,
    // in order, then the live chunks: no gap, no duplicate. Dart buffers them
    // until the voice session is up (PreConnectBuffer) and trims leading
    // silence. Nobody adopting it within [EARLY_TIMEOUT_MS] drops it.

    private const val PREFS = "woi_audio"
    private const val KEY_AEC = "aec"
    private const val KEY_ROUTE = "route"
    private const val EARLY_TIMEOUT_MS = 10_000L
    private const val EARLY_MAX_BYTES = RATE * 2 * 15
    private var early: java.util.ArrayDeque<ByteArray>? = null
    private var earlyBytes = 0
    private var earlyAt = 0L
    private val earlyTimeout = Runnable {
        if (early != null && micSink == null) {
            Log.i(WoiBridge.TAG, "early mic: not adopted in ${EARLY_TIMEOUT_MS} ms, closing")
            dropEarly()
        }
    }

    // The running early start: [cancelled] when the panel went (or the
    // timeout hit) before it finished; its end then releases the recorder.
    private class EarlyStart { @Volatile var cancelled = false }
    private var starting: EarlyStart? = null

    /** Assist activation: starts the recorder on the audio thread and returns
     *  at once. No-op while Dart's mic is open, already early, an audio job
     *  runs, or without the permission. Main thread. */
    fun startEarly(ctx: Context) {
        try {
            if (busy || micSink != null || early != null || record != null) return
            WoiBridge.ensureContext(ctx)
            if (!WoiBridge.hasPermission(ctx, android.Manifest.permission.RECORD_AUDIO)) return
            if (othersRecording(am().activeRecordingConfigurations)) return
            val prefs = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            micAec = prefs.getBoolean(KEY_AEC, true)
            if (WoiAudioRoute.setRoute(prefs.getString(KEY_ROUTE, null))) playerClose()
            early = java.util.ArrayDeque()
            earlyBytes = 0
            earlyAt = SystemClock.elapsedRealtime()
            WoiBridge.main.postDelayed(earlyTimeout, EARLY_TIMEOUT_MS)
            val s = EarlyStart()
            starting = s
            offMain({
                // Hidden before the job began: nothing to start.
                if (!s.cancelled) startRecord(onAudioThread = true)
            }) { err ->
                starting = null
                val ms = SystemClock.elapsedRealtime() - earlyAt
                when {
                    s.cancelled -> {
                        Log.i(WoiBridge.TAG, "early mic: start finished after $ms ms but cancelled, releasing")
                        releaseOffMain()
                    }
                    err != null -> {
                        Log.w(WoiBridge.TAG, "early mic failed after $ms ms", err)
                        dropEarly()
                    }
                    else -> {
                        syncPlayerRoute()
                        Log.i(WoiBridge.TAG, "early mic: recording from activation (start took $ms ms, off the main thread)")
                    }
                }
            }
            Log.i(WoiBridge.TAG, "early mic: starting on the audio thread")
        } catch (e: Throwable) {
            Log.w(WoiBridge.TAG, "early mic failed", e)
            dropEarly()
        }
    }

    /** Stops the early recorder and leaves the call mode on the audio thread
     *  (restoring the mode can be as slow as entering it). Main thread. */
    private fun releaseOffMain() {
        offMain({
            stopRecord()
            WoiAudioRoute.leaveCommunication()
        }) { syncPlayerRoute() }
    }

    /** Dart opens its mic: takes over the early recorder when its settings
     *  match, sending the buffered chunks first. */
    private fun adoptEarly(events: EventChannel.EventSink, aecArg: Boolean, routeArg: String?): Boolean {
        val q = early ?: return false
        val routeSame = (if (routeArg == WoiAudioRoute.MEDIA) WoiAudioRoute.MEDIA else WoiAudioRoute.PHONE) == WoiAudioRoute.route
        if (record == null || aecArg != micAec || !routeSame) {
            dropEarly()
            return false
        }
        WoiBridge.main.removeCallbacks(earlyTimeout)
        early = null
        micSink = events
        healed = false
        healNoted = false
        val cb = object : AudioManager.AudioRecordingCallback() {
            override fun onRecordingConfigChanged(configs: MutableList<AudioRecordingConfiguration>) = evaluate(configs)
        }
        recCallback = cb
        am().registerAudioRecordingCallback(cb, WoiBridge.main)
        Log.i(
            WoiBridge.TAG,
            "early mic: adopted after ${SystemClock.elapsedRealtime() - earlyAt} ms, " +
                "flushing ${q.size} chunks (${earlyBytes * 1000L / (RATE * 2)} ms)"
        )
        for (c in q) events.success(c)
        return true
    }

    /** The panel went before Dart took the early recorder. */
    fun cancelEarly() {
        if (listenQueued) return
        dropEarly()
    }

    private fun dropEarly() {
        WoiBridge.main.removeCallbacks(earlyTimeout)
        if (early == null) return
        early = null
        earlyBytes = 0
        if (micSink != null) return
        val s = starting
        if (s != null) {
            // Still starting on the audio thread: its end releases it.
            s.cancelled = true
            return
        }
        if (busy) return
        releaseOffMain()
    }

    private fun deliver(chunk: ByteArray) {
        val sink = micSink
        if (sink != null) return sink.success(chunk)
        val q = early ?: return
        q.addLast(chunk)
        earlyBytes += chunk.size
        while (earlyBytes > EARLY_MAX_BYTES && q.size > 1) earlyBytes -= q.removeFirst().size
    }

    private fun closeMic() {
        if (early != null) {
            WoiBridge.main.removeCallbacks(earlyTimeout)
            early = null
            earlyBytes = 0
        }
        recCallback?.let { am().unregisterAudioRecordingCallback(it) }
        recCallback = null
        val wasYielded = yielded
        yielded = false
        micSink = null
        stopRecord()
        WoiAudioRoute.leaveCommunication()
        syncPlayerRoute()
        if (wasYielded) emitMicState(false)
    }

    /** Another app's capture (any source but hotword), silenced or not. */
    private fun othersRecording(configs: List<AudioRecordingConfiguration>): Boolean = configs.any {
        it.clientAudioSessionId != ourSession && it.clientAudioSource != HOTWORD_SOURCE
    }

    private fun evaluate(configs: List<AudioRecordingConfiguration>) {
        val sink = micSink ?: return
        // The live call's own recorder runs beside this one during a replay.
        if (WoiLiveReplay.ownsMic && !yielded) return
        val others = othersRecording(configs)
        if (others && !yielded) {
            yield()
        } else if (!others && yielded) {
            // Let the other app finish releasing the input first.
            WoiBridge.main.postDelayed({
                if (micSink === sink && yielded && !othersRecording(am().activeRecordingConfigurations)) {
                    yielded = false
                    Log.i(WoiBridge.TAG, "mic free again: resuming")
                    try {
                        startRecord()
                        emitMicState(false)
                    } catch (e: Throwable) {
                        sink.error("mic", e.message ?: e.toString(), null)
                    }
                }
            }, 400)
        } else if (!others && !yielded && Build.VERSION.SDK_INT >= 29) {
            val mine = configs.firstOrNull { it.clientAudioSessionId == ourSession }
            if (mine?.isClientSilenced == true) Log.w(WoiBridge.TAG, "mic silenced by the system")
        }
    }

    /** The live call no longer shares the mic: yield if an app records now. */
    fun recheckOthers() {
        if (!busy && micSink != null) evaluate(am().activeRecordingConfigurations)
    }

    /** Releases the recorder (and the call mode) while another app records. */
    private fun yield() {
        yielded = true
        Log.i(WoiBridge.TAG, "another app is recording: pausing Woi's mic")
        stopRecord()
        WoiAudioRoute.leaveCommunication()
        syncPlayerRoute()
        emitMicState(true)
    }

    private fun emitMicState(paused: Boolean) {
        WoiBridge.emit(
            mapOf(
                "type" to "micState",
                "paused" to paused,
                "reason" to if (paused) "Mic paused: another app is using it" else null,
            )
        )
    }

    /**
     * Main thread, or the audio thread for the early start ([onAudioThread]:
     * the main thread leaves the recorder alone meanwhile, and the player
     * route is synced by the caller afterwards on the main thread).
     */
    @SuppressLint("MissingPermission")
    private fun startRecord(keepFocus: Boolean = false, onAudioThread: Boolean = false) {
        stopRecord(keepFocus)
        val t0 = SystemClock.elapsedRealtime()
        WoiAudioRoute.enterCommunication()
        val tMode = SystemClock.elapsedRealtime()
        if (!onAudioThread) syncPlayerRoute()
        val min = AudioRecord.getMinBufferSize(RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val phone = WoiAudioRoute.isPhone
        // Media playback has no dependable platform AEC render reference in
        // MODE_NORMAL. Use the raw recognition path and our timestamp-aligned
        // software canceller. The phone route keeps the HAL communication path.
        val softwareAec = micAec && !phone
        val source = when {
            softwareAec -> MediaRecorder.AudioSource.VOICE_RECOGNITION
            micAec -> MediaRecorder.AudioSource.VOICE_COMMUNICATION
            else -> MediaRecorder.AudioSource.MIC
        }
        val rec = AudioRecord(
            source, RATE,
            AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, maxOf(min, CHUNK_BYTES * 4)
        )
        if (rec.state != AudioRecord.STATE_INITIALIZED) {
            rec.release()
            WoiAudioRoute.leaveCommunication()
            throw IllegalStateException("AudioRecord not initialized (RECORD_AUDIO granted?)")
        }
        ourSession = rec.audioSessionId
        micZeros = false
        val route = if (phone) "phone route" else "media route"
        try {
            if (softwareAec) {
                mediaEcho = WoiMediaEchoCanceller()
                status = "active (media route: continuous-reference SpeexDSP software AEC + residual suppression)"
            } else if (micAec) {
                if (AcousticEchoCanceler.isAvailable()) aec = AcousticEchoCanceler.create(rec.audioSessionId)?.apply { enabled = true }
                if (NoiseSuppressor.isAvailable()) ns = NoiseSuppressor.create(rec.audioSessionId)?.apply { enabled = true }
                status = if (aec?.enabled == true) {
                    "active ($route: VOICE_COMMUNICATION, call mode + platform AEC${if (ns?.enabled == true) " + NS" else ""})"
                } else "active ($route: VOICE_COMMUNICATION, call mode; platform communication processing)"
            } else status = "off (MIC source, $route)"
        } catch (e: Throwable) {
            mediaEcho?.close(); mediaEcho = null
            aec?.release(); aec = null
            ns?.release(); ns = null
            rec.release()
            WoiAudioRoute.leaveCommunication()
            throw e
        }
        try {
            rec.startRecording()
        } catch (e: Throwable) {
            mediaEcho?.close(); mediaEcho = null
            aec?.release(); aec = null
            ns?.release(); ns = null
            rec.release()
            WoiAudioRoute.leaveCommunication()
            throw e
        }
        record = rec
        if (!onAudioThread) syncPlayerRoute()
        if (!phone) WoiAudioRoute.requestListenFocus()
        micThread = Thread({
            val buf = ByteArray(CHUNK_BYTES)
            // Residual-echo diagnostics: mean mic RMS while Woi's track plays.
            var echoSum = 0.0
            var echoN = 0
            // Start-up diagnostics: rms + silenced flag once a second for 5 s.
            val t0 = System.nanoTime()
            var diagSum = 0.0
            var diagN = 0
            var diagSec = 1
            // Dead-mic check: a live mic never delivers exact digital zeros
            // (even AEC/NS leave a noise floor); seen on a MI 8 after a
            // relaunch with the capture reported as not silenced.
            var zeroSince = 0L
            var zeroReported = false
            // Idle (Woi silent) mic level, every 10 s.
            var idleSum = 0.0
            var idleN = 0
            var idleZero = 0
            while (record === rec) {
                var off = 0
                var readError = 0
                while (off < buf.size && record === rec) {
                    val n = rec.read(buf, off, buf.size - off)
                    if (n <= 0) { readError = n; break }
                    off += n
                }
                if (record !== rec) break
                // Blocking AudioRecord reads either fill this 80 ms block or
                // terminate with an error. Never forward a terminating partial
                // block as undelayed PCM or leave the DSP history discontinuous.
                if (off != buf.size) {
                    WoiBridge.main.post { failRecord(rec, "AudioRecord read failed ($readError; $off/${buf.size} bytes)") }
                    break
                }
                val raw = buf.copyOf()
                val chunk = try {
                    mediaEcho?.capture(rec, raw) ?: raw
                } catch (e: Throwable) {
                    WoiBridge.main.post { failRecord(rec, "Media AEC failed: ${e.message ?: e}") }
                    break
                }
                val rawRms = rms(raw)
                val r = if (chunk === raw) rawRms else rms(chunk)
                val now = System.nanoTime()
                if (diagSec <= 5) {
                    diagSum += r; diagN++
                    if (now - t0 >= diagSec * 1_000_000_000L) {
                        val silenced = if (Build.VERSION.SDK_INT >= 29) {
                            try { rec.activeRecordingConfiguration?.isClientSilenced } catch (_: Exception) { null }
                        } else null
                        Log.i(WoiBridge.TAG, "mic start +%ds: rms %.4f silenced=%s".format(diagSec, diagSum / diagN, silenced))
                        diagSum = 0.0; diagN = 0; diagSec++
                    }
                }
                // Software cancellation is allowed to produce digital silence;
                // only raw capture zeros indicate the hardware's dead-mic bug.
                if (rawRms == 0.0) {
                    if (zeroSince == 0L) zeroSince = now
                    else if (!zeroReported && now - zeroSince > 2_000_000_000L) {
                        zeroReported = true
                        micZeros = true
                        WoiBridge.main.post { onDeadMic(rec) }
                    }
                } else {
                    zeroSince = 0L
                    zeroReported = false
                    micZeros = false
                }
                if (!paused) {
                    echoSum += r; echoN++
                    if (echoN == 25) {
                        val lag = mediaEcho?.alignmentFrames()
                        Log.i(WoiBridge.TAG, "mic rms while playing (2 s): %.4f".format(echoSum / echoN) +
                            if (lag == null) "" else ", media AEC echo lag $lag frames")
                        echoSum = 0.0; echoN = 0
                    }
                } else {
                    if (echoN > 0) { echoSum = 0.0; echoN = 0 }
                    idleSum += r; idleN++
                    if (r == 0.0) idleZero++
                    if (idleN == 125) {
                        Log.i(WoiBridge.TAG, "mic rms idle (10 s): %.4f, all-zero chunks %d/125".format(idleSum / idleN, idleZero))
                        idleSum = 0.0; idleN = 0; idleZero = 0
                    }
                }
                WoiBridge.main.post { if (record === rec) deliver(chunk) }
            }
        }, "woi-mic").apply {
            priority = Thread.MAX_PRIORITY
            start()
        }
        val tRec = SystemClock.elapsedRealtime()
        WoiAudioRoute.selectCommunicationDevice()
        Log.i(
            WoiBridge.TAG,
            "mic started: $status (call mode ${tMode - t0} ms, recorder ${tRec - tMode} ms, " +
                "device ${SystemClock.elapsedRealtime() - tRec} ms" +
                "${if (onAudioThread) ", audio thread" else ""})"
        )
        // The system silences capture (zeros, no error) for apps that are
        // neither in front nor running a microphone foreground service.
        WoiBridge.main.postDelayed({
            if (record === rec) {
                val silenced = rec.activeRecordingConfiguration?.isClientSilenced
                if (silenced == true) Log.w(WoiBridge.TAG, "mic is silenced by the system (background without a microphone FGS?)")
                else Log.i(WoiBridge.TAG, "mic capturing (silenced=$silenced)")
            }
        }, 1500)
    }

    /**
     * The recorder delivered exact zeros for over 2 s while active. On a
     * MI 8 this is also what VOICE_COMMUNICATION + NS deliver in a quiet
     * room (the HAL input is live, -95..-70 dBFS; the effects gate it to 0),
     * so this is a cheap one-shot safety net, not proof of a dead mic. Restarts
     * it once per mic open. Main thread. While Woi speaks the restart waits
     * for the reply to end: a new recorder means a new session, and the
     * media track (bound to the old session) would be rebuilt mid-reply.
     */
    private fun onDeadMic(rec: AudioRecord) {
        val sink = micSink
        if (record !== rec || sink == null || yielded || !micZeros) return
        val silenced = if (Build.VERSION.SDK_INT >= 29) rec.activeRecordingConfiguration?.isClientSilenced else null
        // Zeros with silenced=false are the platform AEC/NS gating a quiet
        // room (measured on the MI 8: HAL input live, app gets 0): normal, so
        // no restart. Only a client Android really silenced is restarted.
        if (silenced != true) {
            if (!healNoted) {
                healNoted = true
                Log.i(WoiBridge.TAG, "mic quiet (exact zeros, not silenced): effects gating a quiet room")
            }
            return
        }
        if (healed) {
            if (healNoted) return
            healNoted = true
            Log.w(WoiBridge.TAG, "mic delivers only zeros (silenced=$silenced); already restarted once, not again")
            return
        }
        if (!paused) {
            Log.w(WoiBridge.TAG, "mic delivers only zeros (silenced=$silenced); restart after Woi's reply")
            WoiBridge.main.postDelayed({ onDeadMic(rec) }, 500)
            return
        }
        healed = true
        Log.w(WoiBridge.TAG, "mic delivered only zeros for 2 s (silenced=$silenced): restarting the recorder (self-heal)")
        try {
            // Keeps the media route's listen focus: no resume blip for the
            // paused app.
            startRecord(keepFocus = true)
        } catch (e: Throwable) {
            sink.error("mic", e.message ?: e.toString(), null)
        }
    }

    /** A terminating capture error closes the stream instead of leaking raw
     *  partial audio or spinning on a dead recorder. Main thread only. */
    private fun failRecord(rec: AudioRecord, message: String) {
        if (record !== rec) return
        val sink = micSink
        Log.w(WoiBridge.TAG, message)
        closeMic()
        status = "failed: $message"
        sink?.error("mic", message, null)
        sink?.endOfStream()
    }

    private fun rms(pcm: ByteArray): Double {
        var sum = 0.0
        var i = 0
        while (i + 1 < pcm.size) {
            val v = ((pcm[i].toInt() and 0xff) or (pcm[i + 1].toInt() shl 8)) / 32768.0
            sum += v * v
            i += 2
        }
        return Math.sqrt(sum / maxOf(1, pcm.size / 2))
    }

    private fun stopRecord(keepFocus: Boolean = false) {
        if (!keepFocus) WoiAudioRoute.abandonListenFocus()
        val rec = record ?: return
        record = null
        try { rec.stop() } catch (_: Exception) {}
        micThread?.join(200)
        micThread = null
        mediaEcho?.close(); mediaEcho = null
        aec?.release(); aec = null
        ns?.release(); ns = null
        rec.release()
    }

    // ---------------- streaming player ----------------

    @Volatile private var track: AudioTrack? = null
    private var writer: Thread? = null
    private val queue = LinkedBlockingQueue<ByteArray>()
    @Volatile private var generation = 0
    @Volatile private var paused = true
    private val trackLock = Object()
    // Whether [track] was built for the call path (USAGE_VOICE_COMMUNICATION).
    private var trackCall = false
    // The record session [track] shares (0: none).
    private var trackSession = 0

    private fun wantCallTrack() = WoiAudioRoute.isPhone && WoiAudioRoute.inCommunication

    /** Rebuilds the track when the call mode changed under it. Main thread. */
    private fun syncPlayerRoute() {
        if (track != null && (trackCall != wantCallTrack() || trackSession != wantSession())) playerClose()
    }

    /** Only the phone route shares its hardware-effect session. Media AEC
     *  consumes the rendered PCM directly and needs no platform session tie. */
    private fun wantSession() = if (record != null && micAec && WoiAudioRoute.isPhone) ourSession else 0

    fun playerOpen(): Boolean {
        if (track != null) return true
        val min = AudioTrack.getMinBufferSize(RATE, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT)
        // Phone route in call mode: a voice-call stream (same session as the
        // recorder, so session-bound effects see both). Otherwise media.
        trackCall = wantCallTrack()
        val attrs = if (trackCall) WoiAudioRoute.playbackAttributes()
        else AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build()
        val b = AudioTrack.Builder()
        trackSession = wantSession()
        if (trackSession != 0) b.setSessionId(trackSession)
        val t = b
            .setAudioAttributes(attrs)
            .setAudioFormat(
                AudioFormat.Builder().setSampleRate(RATE).setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build()
            )
            .setBufferSizeInBytes(maxOf(min, RATE * 2 / 10))
            .setTransferMode(AudioTrack.MODE_STREAM)
            .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
            .build()
        track = t
        mediaEcho?.beginOutput()
        paused = true
        writer = Thread({
            var lastData = System.nanoTime()
            var writtenFrames = 0L
            var writerGeneration = generation
            while (track === t) {
                val chunk = queue.poll(250, TimeUnit.MILLISECONDS)
                if (chunk == null) {
                    if (!paused && System.nanoTime() - lastData > 1_000_000_000L) {
                        synchronized(trackLock) {
                            if (track === t) {
                                mediaEcho?.stopOutput(t)
                                t.pause()
                                paused = true
                            }
                        }
                        WoiAudioRoute.abandonSpeechFocus()
                    }
                    continue
                }
                val gen = generation
                if (writerGeneration != gen) {
                    writerGeneration = gen
                    writtenFrames = 0L
                    mediaEcho?.beginOutput()
                }
                synchronized(trackLock) {
                    if (track !== t) return@Thread
                    if (paused) { t.play(); paused = false; WoiAudioRoute.requestSpeechFocus() }
                }
                var off = 0
                // 20 ms slices so a stop() lands quickly.
                while (off < chunk.size && gen == generation && track === t) {
                    val n = t.write(chunk, off, minOf(960, chunk.size - off))
                    if (n <= 0) break
                    if (gen == generation && track === t) mediaEcho?.rendered(t, chunk, off, n, writtenFrames)
                    writtenFrames += n / 2
                    off += n
                }
                lastData = System.nanoTime()
            }
        }, "woi-player").apply { start() }
        return true
    }

    fun playerWrite(pcm: ByteArray) {
        if (track == null) playerOpen()
        queue.offer(pcm)
    }

    fun playerStop() {
        generation++
        queue.clear()
        val t = track ?: return
        synchronized(trackLock) {
            try {
                mediaEcho?.stopOutput(t)
                t.pause()
                t.flush()
                paused = true
            } catch (_: Exception) {}
        }
        WoiAudioRoute.abandonSpeechFocus()
    }

    fun playerClose() {
        val t = track ?: return
        mediaEcho?.stopOutput(t)
        track = null
        generation++
        queue.clear()
        writer?.join(300)
        writer = null
        synchronized(trackLock) {
            try { t.stop() } catch (_: Exception) {}
            t.release()
        }
        WoiAudioRoute.abandonSpeechFocus()
    }

    // ---------------- clips (wav files) ----------------

    private val clips = HashMap<Int, MediaPlayer>()
    private var nextClip = 1

    fun clipPlay(path: String): Int {
        val id = nextClip++
        val mp = MediaPlayer()
        // While the voice session holds the call path (phone route,
        // MODE_IN_COMMUNICATION) a media stream is muted or sent to the
        // earpiece on many phones: play on the call path like Woi's voice.
        val call = wantCallTrack()
        mp.setAudioAttributes(
            if (call) WoiAudioRoute.playbackAttributes()
            else AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build()
        )
        mp.setVolume(1f, 1f)
        Log.i(WoiBridge.TAG, "clip play (${if (call) "call path" else "media"}): $path")
        mp.setDataSource(path)
        mp.setOnCompletionListener { finishClip(id) }
        mp.setOnErrorListener { _, _, _ -> finishClip(id); true }
        mp.prepare()
        mp.start()
        clips[id] = mp
        return id
    }

    fun clipStop(id: Int) = finishClip(id)

    private fun finishClip(id: Int) {
        val mp = clips.remove(id) ?: return
        try { mp.stop() } catch (_: Exception) {}
        mp.release()
        WoiBridge.emit(mapOf("type" to "clipDone", "id" to id))
    }
}
