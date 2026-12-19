package dev.woi.woi

import android.os.Build
import android.util.Log
import com.cloudwebrtc.webrtc.FlutterWebRTCPlugin
import com.cloudwebrtc.webrtc.audio.AudioProcessingAdapter
import com.cloudwebrtc.webrtc.audio.AudioProcessingController
import java.nio.ByteBuffer

/**
 * Puts [WoiReplayLine] into WebRTC's outgoing microphone path, and tracks who
 * owns the phone's audio while the platform mic (WoiAudio) and WebRTC's own
 * recorder overlap. Main thread, except [process].
 *
 * libwebrtc calls the processor after the frequency bands are merged, with
 * channel 0's full-band 10 ms, whatever numBands says. Capture is mono (the
 * Android default), so that is all of the outgoing audio.
 */
object WoiLiveReplay : AudioProcessingAdapter.ExternalAudioFrameProcessing {
    private val line = WoiReplayLine()
    private var registered: AudioProcessingController? = null

    // A live transport exists (liveAudioConfigure .. liveAudioReleased).
    @Volatile private var callOpen = false
    // That call began with a replay, so the platform mic overlaps it.
    @Volatile private var overlaps = false

    /** The WebRTC call owns audio mode and device; AudioSwitch restores them. */
    val callOwnsAudio get() = callOpen && overlaps

    /** Other recordings are (also) WebRTC's: WoiAudio must not yield. */
    val ownsMic get() = line.active || callOwnsAudio

    fun begin(): Boolean {
        // Before Android 10 a second recorder in parallel can fail, and the
        // call's recorder must win: no replay, WoiAudio yields as ever.
        if (Build.VERSION.SDK_INT < 29) return false
        val controller = try {
            FlutterWebRTCPlugin.sharedSingleton?.audioProcessingController
        } catch (_: NullPointerException) { // the plugin has no engine
            null
        } ?: return false
        if (registered !== controller) {
            registered?.capturePostProcessing?.removeProcessor(this)
            controller.capturePostProcessing.addProcessor(this)
            registered = controller
        }
        line.begin()
        overlaps = true
        return true
    }

    fun push(pcm: ByteArray): Int = line.push(pcm)
    fun handover(keepMs: Int) = line.handover(keepMs)
    fun play() = line.play()

    fun end() {
        line.end()
        if (!callOpen) settle()
    }

    /** A new live transport is about to open its peer connection. */
    fun callOpened() {
        callOpen = true
        overlaps = line.active
    }

    /** A transport is closed and its peer disposed; [open] others remain. */
    fun callReleased(open: Int) {
        if (open > 0) return
        callOpen = false
        if (!line.active) settle()
        // AudioSwitch's stop was posted to the front of this queue by the
        // dispose call, so it has run by then.
        WoiBridge.main.post { if (!callOpen) WoiAudioRoute.finishSkippedLeave() }
    }

    /** No replay and no call: other apps' recordings count again. */
    private fun settle() {
        if (!overlaps) return
        overlaps = false
        // Not before WebRTC's recorder has left the system's list.
        WoiBridge.main.postDelayed({ if (!callOpen && !ownsMic) WoiAudio.recheckOthers() }, 500)
    }

    override fun initialize(sampleRateHz: Int, numChannels: Int) {
        if (numChannels > 1) Log.w(WoiBridge.TAG, "live replay: $numChannels capture channels, only the first is replaced")
    }

    override fun reset(newRate: Int) {}

    override fun process(numBands: Int, numFrames: Int, buffer: ByteBuffer) = line.process(buffer)
}
