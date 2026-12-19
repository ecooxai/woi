package dev.woi.woi

import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.sin
import org.junit.Assert.*
import org.junit.Test

class WoiReplayLineTest {
    /** At its own speed, so samples can be compared. */
    private val line = WoiReplayLine(faster = false)

    /** Feeds one live frame and returns what goes out. */
    private fun frame(rate: Int, line: WoiReplayLine = this.line, live: (Int) -> Float): FloatArray {
        val n = rate / 100
        val b = ByteBuffer.allocateDirect(n * 4).order(ByteOrder.nativeOrder())
        for (i in 0 until n) b.putFloat(live(i))
        b.position(0)
        // As from JNI: a fresh buffer is big endian until told otherwise.
        line.process(b.order(ByteOrder.BIG_ENDIAN))
        b.order(ByteOrder.nativeOrder())
        return FloatArray(n) { b.getFloat(it * 4) }
    }

    private fun flat(rate: Int, v: Int) = frame(rate) { v.toFloat() }

    private fun pcm(n: Int, f: (Int) -> Int): ByteArray {
        val b = ByteBuffer.allocate(n * 2).order(ByteOrder.LITTLE_ENDIAN)
        for (i in 0 until n) b.putShort(f(i).toShort())
        return b.array()
    }

    /** 10 ms frames of a constant value each, at 24 kHz. */
    private fun frames(values: List<Int>) = pcm(values.size * 240) { values[it / 240] }

    @Test fun recordedThenTailThenLiveWithoutGapOrDuplicate() {
        line.begin()
        assertEquals(0, line.push(pcm(240 * 3 + 100) { 1000 + it }))
        // Same rate as the recording: every sample must come out unchanged.
        var live = 1820
        val next = { frame(24000) { (live++).toFloat() } }
        repeat(4) { assertTrue(next().all { it == 0f }) }
        assertEquals(40, line.push(ByteArray(0)))
        line.handover(-1)
        assertEquals(0, line.push(ByteArray(0)))
        assertTrue(next().all { it == 0f })
        line.play()
        var expected = 1000
        repeat(100) { for (v in next()) assertEquals((expected++).toFloat(), v, 0f) }
    }

    @Test fun handoverKeepsOnlyTheNewestTail() {
        line.begin()
        line.push(frames(listOf(5000)))
        for (v in 1..10) flat(48000, v * 1000)
        line.handover(30)
        line.play()
        val out = (11..16).map { flat(48000, it * 1000) }
        assertEquals(listOf(8000f, 9000f, 10000f, 11000f, 12000f), out.drop(1).map { it[100] })
        assertEquals(5000f, out[0][100], 0f)
    }

    @Test fun playBeforeHandoverWaitsInSilenceAndLosesNothing() {
        line.begin()
        line.push(frames(listOf(4000)))
        line.play()
        assertEquals(4000f, flat(48000, 7000)[0], 0f)
        assertTrue(flat(48000, 8000).all { it == 0f })
        line.handover(-1)
        assertEquals(listOf(7000f, 8000f, 9000f), (9..11).map { flat(48000, it * 1000)[200] })
    }

    @Test fun resamplesAcrossUnevenChunksWithoutClicks() {
        for (rate in listOf(16000, 32000, 48000)) {
            line.begin()
            val total = 24000
            val tone = { i: Int -> (10000 * sin(2 * PI * 200 * i / 24000)).toInt() }
            var at = 0
            for (size in generateSequence(0) { it + 1 }.map { 37 + it * 91 % 700 }) {
                val n = minOf(size, total - at)
                val from = at
                line.push(pcm(n) { tone(from + it) })
                at += n
                if (at == total) break
            }
            line.handover(-1)
            line.play()
            val out = ArrayList<Float>()
            repeat(100) { out.addAll(flat(rate, 20000).toList()) }
            assertEquals(rate, out.size)
            for (i in out.indices) {
                val want = 10000 * sin(2 * PI * 200 * i / rate)
                assertTrue("$rate at $i: ${out[i]} / $want", abs(out[i] - want) < 25 || i > rate - 3)
            }
            assertEquals(20000f, flat(rate, 20000)[50], 0f)
            line.end()
        }
    }

    @Test fun rateChangeKeepsOrderAndLength() {
        line.begin()
        line.push(frames((1..40).map { it * 500 }))
        line.handover(-1)
        line.play()
        val out = (1..20).map { flat(48000, 30000)[0] } + (21..40).map { flat(16000, 30000)[0] }
        assertEquals((1..40).map { it * 500f }, out)
        assertEquals(30000f, flat(16000, 30000)[80], 0f)
    }

    @Test fun catchesUpInQuietAndKeepsEveryLoudFrame() {
        line.begin()
        // Speech, 1.3 s quiet (10), speech, 3 s quiet, speech.
        val recorded = List(50) { 3000 + it } + List(130) { 10 } + List(50) { 4000 + it } +
            List(300) { 10 } + List(50) { 5000 + it }
        line.push(frames(recorded))
        line.handover(-1)
        line.play()
        val out = (0 until 500).map { flat(48000, 6000 + it)[240] }
        assertEquals(List(50) { 3000f + it }, out.take(50))
        var rest = out.drop(50)
        for (word in listOf(4000f, 5000f)) {
            val quiet = rest.takeWhile { it == 10f }.size
            assertTrue("quiet kept: $quiet", quiet in 40..70)
            assertEquals(List(50) { word + it }, rest.drop(quiet).take(50))
            rest = rest.drop(quiet + 50)
        }
        // Then the live audio from its very first frame, in order.
        val live = rest
        assertEquals(live.indices.map { 6000f + it }, live)
    }

    @Test fun quietSpeechOverTheNoiseIsNeverDropped() {
        line.begin()
        val recorded = List(300) { 40 } + List(300) { 100 + it % 7 }
        line.push(frames(recorded))
        line.handover(-1)
        line.play()
        // Anything under 1/16 of the loudest sound counts as the room.
        val out = (0 until 600).map { flat(48000, 1500)[10] }
        assertEquals(List(300) { 100f + it % 7 }, out.dropWhile { it < 90f }.take(300))
    }

    @Test fun catchesUpInANoisyRoom() {
        for (noise in listOf(100, 250, 550)) {
            line.begin()
            // The level of the room wanders by +-3 dB.
            val room = { i: Int -> (noise * Math.pow(10.0, 0.15 * sin(2 * PI * 0.7 * i / 100))).toInt() }
            line.push(frames(List(200, room) + List(150) { 4000 } + List(200, room)))
            line.handover(-1)
            line.play()
            val out = ArrayList<Float>()
            while (line.active && out.size < 600) out += flat(48000, room(out.size))[100]
            assertEquals(150, out.count { it == 4000f })
            assertTrue("$noise: speech at ${out.indexOf(4000f)}", out.indexOf(4000f) in 25..90)
            assertTrue("$noise: caught up after ${out.size}", out.size < 350)
        }
    }

    /** Echo cancelling blanks some frames, which hides the noise of the room. */
    @Test fun catchesUpWhenSomeFramesAreBlank() {
        for (noise in listOf(60, 150, 300)) {
            line.begin()
            val room = { i: Int -> if (i % 15 == 0) 0 else noise }
            line.push(frames(List(50, room) + List(400) { 9000 }))
            line.handover(-1)
            line.play()
            val out = ArrayList<Float>()
            while (line.active && out.size < 1500) out += flat(48000, room(out.size))[100]
            assertEquals(400, out.count { it == 9000f })
            assertTrue("$noise: caught up after ${out.size}", out.size < 560)
        }
    }

    @Test fun recordingThatStartsInSpeechIsSentWhole() {
        line.begin()
        val recorded = List(60) { 4000 + it } + List(15) { 700 } + List(60) { 3500 + it }
        line.push(frames(recorded))
        line.handover(-1)
        line.play()
        assertEquals(recorded.map { it.toFloat() }, recorded.map { flat(48000, 250)[100] })
    }

    @Test fun switchesToPassthroughOnceCaughtUp() {
        line.begin()
        line.push(frames(List(300) { 3000 }))
        line.handover(-1)
        line.play()
        repeat(300) { flat(48000, 10) }
        assertTrue(line.active)
        var n = 0
        while (line.active && n < 300) { flat(48000, 10); n++ }
        assertTrue("caught up after $n frames", n in 21..120)
        assertEquals(-1, line.push(ByteArray(2)))
        assertEquals(12.25f, frame(48000) { 12.25f }[7], 0f)
    }

    @Test fun loudLiveAudioKeepsTheDelay() {
        line.begin()
        line.push(frames(List(10) { 3000 }))
        line.handover(-1)
        line.play()
        repeat(1000) { flat(48000, 3000) }
        assertTrue(line.active)
    }

    @Test fun endPassesThroughAndABeginStartsEmpty() {
        assertEquals(-1, line.push(ByteArray(0)))
        line.begin()
        line.push(frames(listOf(1234)))
        line.end()
        assertFalse(line.active)
        assertEquals(0.5f, frame(48000) { 0.5f }[0], 0f)
        line.begin()
        line.play()
        assertTrue(flat(48000, 700).all { it == 0f })
    }

    @Test fun capsAtSixtySecondsDroppingTheOldest() {
        line.begin()
        repeat(61) { s -> line.push(frames(List(100) { 1000 + s })) }
        line.play()
        assertEquals(1001f, flat(48000, 0)[0], 0f)
        line.end()
        line.begin()
        repeat(6100) { flat(48000, 100) }
        assertEquals(60000, line.push(ByteArray(0)))
    }

    /** The usual wake: 2 s of quiet, 3 s of speech, then quiet live audio. */
    @Test fun speechCatchesUpFasterAtTheSamePitch() {
        for (rate in listOf(16000, 32000, 48000)) {
            val line = WoiReplayLine()
            val tone = { r: Int, amp: Int, i: Int -> (amp * sin(2 * PI * 200 * i / r)).toFloat() }
            line.begin()
            line.push(pcm(48000) { tone(24000, 10, it).toInt() })
            line.push(pcm(72000) { tone(24000, 6000, it).toInt() })
            line.handover(-1)
            line.play()
            val out = ArrayList<FloatArray>()
            while (line.active && out.size < 1000) out += frame(rate, line) { tone(rate, 10, it) }
            assertTrue("$rate: caught up after ${out.size} frames", out.size < 300)
            val first = out.indexOfFirst { f -> f.any { it > 2000 } }
            val last = out.indexOfLast { f -> f.any { it > 2000 } }
            assertTrue("$rate: speech from $first", first in 10..55)
            assertTrue("$rate: speech took ${last - first}", last - first in 160..195)
            val speech = out.subList(first + 1, last).flatMap { it.toList() }
            val hz = speech.zipWithNext().count { (a, b) -> a < 0 && b >= 0 } * rate.toDouble() / speech.size
            assertEquals(200.0, hz, 4.0)
            val step = speech.zipWithNext().maxOf { (a, b) -> abs(b - a) }
            assertTrue("$rate: step $step", step < 6000 * 2 * PI * 200 / rate * 1.3 + 2)
        }
    }

    @Test fun fasterSpeechStaysInOrderWithoutHoles() {
        val line = WoiReplayLine()
        line.begin()
        line.push(pcm(24000) { 1000 + it }) // value = position
        line.handover(-1)
        line.play()
        var live = 25000
        val out = (0 until 20).flatMap { frame(24000, line) { (live++).toFloat() }.toList() }
        for ((a, b) in out.zipWithNext()) assertTrue("$a then $b", b > a && b - a < 7)
        line.end()
        // Recorder chunks still arriving: it never runs dry.
        line.begin()
        line.push(frames(List(100) { 3000 }))
        line.play()
        repeat(40) {
            repeat(10) { assertTrue(frame(48000, line) { 0f }.all { it == 3000f }) }
            line.push(frames(List(10) { 3000 }))
        }
    }
}
