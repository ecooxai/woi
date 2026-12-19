package dev.woi.woi

import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.sqrt

/**
 * The delay line for a live call's outgoing microphone: earlier recorded PCM
 * first, then the live capture behind it, nothing lost. No Android imports.
 *
 * [process] runs on the WebRTC audio thread, everything else on the main
 * thread. Audio is kept as 16-bit segments at the rate it came in and is only
 * converted when played, so live frames at the call's own rate are exact and
 * the rate need not be known when [push] is called.
 *
 * The delay shrinks in pauses, also the one before the first word: quiet beyond
 * [QUIET_RUN] frames is skipped, except the [PREROLL] frames before sound.
 * When the delay is gone, the line switches itself off.
 */
class WoiReplayLine {
    private class Segment(val data: ShortArray, val rate: Int) {
        /** Next sample to play (fractional while converting rates). */
        var pos = 0.0
        /** Length in [UNITS] per second. */
        val units = data.size.toLong() * UNITS / rate
    }

    private class Queue {
        val segments = ArrayDeque<Segment>()
        var units = 0L

        fun add(s: Segment) {
            if (s.data.isEmpty()) return
            segments.addLast(s)
            units += s.units
        }

        fun clear() {
            segments.clear()
            units = 0
        }

        /** Drops the oldest audio until at most [keep] units are left. */
        fun trim(keep: Long) {
            while (units > keep) {
                val head = segments.firstOrNull() ?: run { units = 0; return }
                val left = ((head.data.size - head.pos) * UNITS / head.rate).toLong().coerceAtLeast(0)
                val excess = units - keep
                if (left <= excess) {
                    segments.removeFirst()
                    units -= left
                    if (segments.isEmpty()) units = 0
                } else {
                    head.pos += excess.toDouble() * head.rate / UNITS
                    units = keep
                }
            }
        }
    }

    private val lock = Any()
    private val main = Queue()
    private val tail = Queue()
    private var hold = false
    private var handedOver = false

    // Frames taken from [main] but not yet sent: the look-ahead that keeps the
    // quiet right before speech. A ring of preallocated 10 ms frames.
    private var rate = 0
    private var look = Array(0) { FloatArray(0) }
    private val lookQuiet = BooleanArray(LOOK)
    private var lookStart = 0
    private var lookSize = 0
    private var lookLoud = 0

    private var floor = Float.MAX_VALUE
    /** Loudest 10 ms that came in. */
    private var peak = 0f
    private var quietRun = 0

    @Volatile var active = false
        private set

    /** A fresh replay in HOLD: silence goes out, live frames wait in the tail. */
    fun begin() = synchronized(lock) {
        reset()
        hold = true
        active = true
    }

    /** Passthrough; all queued audio is dropped. */
    fun end() = synchronized(lock) {
        active = false
        reset()
    }

    private fun reset() {
        main.clear()
        tail.clear()
        hold = false
        handedOver = false
        lookStart = 0
        lookSize = 0
        lookLoud = 0
        floor = Float.MAX_VALUE
        peak = 0f
        quietRun = 0
    }

    /** Queues 24 kHz mono PCM16 LE. Returns the ms of live audio waiting in
     *  the tail, or -1 when no replay is active. */
    fun push(pcm: ByteArray): Int {
        val samples = ShortArray(pcm.size / 2)
        ByteBuffer.wrap(pcm).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer().get(samples)
        val step = PUSH_RATE / 100
        var loudest = 0f
        for (start in 0..samples.size - step step step) loudest = maxOf(loudest, rms(samples, start, step))
        synchronized(lock) {
            if (!active) return -1
            peak = maxOf(peak, loudest)
            main.add(Segment(samples, PUSH_RATE))
            cap()
            return (tail.units * 1000 / UNITS).toInt()
        }
    }

    /** The newest [keepMs] of the tail (-1: all) join the main queue; live
     *  frames follow them directly from now on. */
    fun handover(keepMs: Int) = synchronized(lock) {
        if (!active || handedOver) return@synchronized
        if (keepMs >= 0) tail.trim(keepMs.toLong() * UNITS / 1000)
        main.segments.addAll(tail.segments)
        main.units += tail.units
        tail.clear()
        handedOver = true
    }

    /** Ends HOLD. */
    fun play() = synchronized(lock) { hold = false }

    /** One captured 10 ms frame (native-order floats, S16 range): taken in,
     *  then overwritten with what the call should hear. */
    fun process(buffer: ByteBuffer) {
        if (!active) return
        val view = buffer.duplicate()
        view.clear()
        val io = view.order(ByteOrder.nativeOrder()).asFloatBuffer()
        val n = io.capacity()
        if (n == 0) return
        synchronized(lock) {
            if (!active) return
            if (n * 100 != rate) changeRate(n * 100)
            val live = ShortArray(n)
            for (i in 0 until n) live[i] = toShort(io.get(i))
            peak = maxOf(peak, rms(live, 0, n))
            (if (handedOver) main else tail).add(Segment(live, rate))
            cap()
            val out = if (hold) null else next()
            if (out == null) {
                for (i in 0 until n) io.put(i, 0f)
            } else {
                io.put(out, 0, n)
            }
        }
    }

    /** The next frame to send; null when there is none. */
    private fun next(): FloatArray? {
        while (lookSize < LOOK && pull()) { /* fill the look-ahead */ }
        if (quietRun >= QUIET_RUN) {
            var budget = MAX_DROPS
            while (budget-- > 0 && lookSize == LOOK && lookLoud == 0) {
                dropHead()
                if (!pull()) break
            }
            // At the live edge the look-ahead itself is the delay: give it up
            // one frame per call, only while all of it is quiet.
            if (handedOver && lookSize in 2 until LOOK && lookLoud == 0 && main.units < FRAME) dropHead()
        }
        if (lookSize == 0) return null
        val out = look[lookStart]
        val quiet = lookQuiet[lookStart]
        dropHead()
        quietRun = if (quiet) minOf(quietRun + 1, QUIET_RUN) else 0
        if (handedOver && quiet && lookLoud == 0 && lookSize * FRAME + main.units <= 2 * FRAME) {
            // Caught up: what is skipped here is at most 20 ms of quiet. [out]
            // stays valid, only the bookkeeping is cleared.
            active = false
            reset()
        }
        return out
    }

    private fun dropHead() {
        if (!lookQuiet[lookStart]) lookLoud--
        lookStart = (lookStart + 1) % LOOK
        lookSize--
    }

    /** Moves one 10 ms frame from [main] into the look-ahead, at [rate]. */
    private fun pull(): Boolean {
        if (main.units < FRAME) return false
        val slot = (lookStart + lookSize) % LOOK
        val frame = look[slot]
        var energy = 0.0
        for (i in frame.indices) {
            val v = sample()
            frame[i] = v
            energy += v * v
        }
        main.units -= FRAME
        val rms = sqrt(energy / frame.size).toFloat()
        floor = minOf(rms, if (floor == Float.MAX_VALUE) rms else maxOf(floor, 1f) * FLOOR_RISE)
        // Near the room's noise, or far below the loudest speech so far: a
        // fixed limit would take a noisy room for speech and never catch up.
        // The noise alone is not enough: echo cancelling blanks some frames,
        // and the floor then says nothing about the room.
        val quiet = rms < maxOf(2 * floor, peak / 16).coerceIn(QUIET_MIN, maxOf(QUIET_MAX, peak / 5))
        lookQuiet[slot] = quiet
        if (!quiet) lookLoud++
        lookSize++
        return true
    }

    /** Linear interpolation across segment borders. */
    private fun sample(): Float {
        var head = main.segments.firstOrNull() ?: return 0f
        while (head.pos >= head.data.size) {
            val over = (head.pos - head.data.size) / head.rate
            main.segments.removeFirst()
            head = main.segments.firstOrNull() ?: return 0f
            head.pos += over * head.rate
        }
        val i = head.pos.toInt()
        val f = (head.pos - i).toFloat()
        val a = head.data[i].toFloat()
        head.pos += head.rate.toDouble() / rate
        if (f == 0f) return a
        val b = if (i + 1 < head.data.size) head.data[i + 1]
        else if (main.segments.size > 1) main.segments[1].let { it.data[it.pos.toInt().coerceAtMost(it.data.size - 1)] }
        else return a
        return a + (b - a) * f
    }

    private fun changeRate(next: Int) {
        // The look-ahead goes back in front of the queue at its old rate.
        for (k in lookSize - 1 downTo 0) {
            val frame = look[(lookStart + k) % LOOK]
            val s = Segment(ShortArray(frame.size) { toShort(frame[it]) }, rate)
            main.segments.addFirst(s)
            main.units += s.units
        }
        lookStart = 0
        lookSize = 0
        lookLoud = 0
        rate = next
        look = Array(LOOK) { FloatArray(next / 100) }
    }

    private fun cap() {
        val over = main.units + tail.units - MAX
        if (over <= 0) return
        val fromMain = minOf(over, main.units)
        main.trim(main.units - fromMain)
        if (over > fromMain) tail.trim(tail.units - (over - fromMain))
    }

    private fun rms(data: ShortArray, start: Int, n: Int): Float {
        var energy = 0.0
        for (i in start until start + n) energy += data[i].toDouble() * data[i]
        return sqrt(energy / n).toFloat()
    }

    private fun toShort(v: Float): Short = Math.round(v).coerceIn(-32768, 32767).toShort()

    companion object {
        const val PUSH_RATE = 24000
        /** Divisible by every WebRTC processing rate (8/16/32/48 kHz). */
        private const val UNITS = 96000L
        private const val FRAME = UNITS / 100
        private const val MAX = 60 * UNITS
        private const val QUIET_RUN = 21
        private const val PREROLL = 25
        private const val LOOK = PREROLL + 1
        private const val MAX_DROPS = 20
        private const val QUIET_MIN = 30f
        private const val QUIET_MAX = 327f
        /** Per 10 ms frame: the noise floor doubles in about 7 s. */
        private const val FLOOR_RISE = 1.001f
    }
}
