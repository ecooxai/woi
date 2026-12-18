"""WebRTC peer for app/tool/live_app_trial_test.dart: plays one WAV, no microphone.

Usage: live_rtc_helper.py speech.wav. JSON lines: prints {"offer"}, {"state"};
reads {"answer"}, {"speak":true}, {"close":true}.
"""
import asyncio, fractions, json, sys, time, wave
import numpy as np
from aiortc import RTCPeerConnection, RTCSessionDescription
from aiortc.mediastreams import AudioStreamTrack
from av import AudioFrame

with wave.open(sys.argv[1]) as w:
    rate, pcm = w.getframerate(), np.frombuffer(w.readframes(w.getnframes()), np.int16)
pcm = np.interp(np.arange(0, len(pcm), rate / 48000), np.arange(len(pcm)), pcm).astype(np.int16)


def out(**m):
    print(json.dumps(m), flush=True)


class Speech(AudioStreamTrack):
    n, start, play = 0, None, None

    async def recv(self):
        self.start = self.start or time.time()
        i, self.n = self.n, self.n + 960
        await asyncio.sleep(max(0, self.start + i / 48000 - time.time()))
        b = np.zeros(960, np.int16)
        if self.play is not None and i >= self.play:
            c = pcm[i - self.play:i - self.play + 960]
            b[:len(c)] = c
        f = AudioFrame.from_ndarray(b.reshape(1, -1), format="s16", layout="mono")
        f.sample_rate, f.pts, f.time_base = 48000, i, fractions.Fraction(1, 48000)
        return f


async def main():
    pc, sp = RTCPeerConnection(), Speech()
    pc.addTrack(sp)
    pc.createDataChannel("oai-events")
    pc.on("connectionstatechange", lambda: out(state=pc.connectionState))
    await pc.setLocalDescription(await pc.createOffer())
    out(offer=pc.localDescription.sdp)
    while line := await asyncio.to_thread(sys.stdin.readline):
        m = json.loads(line)
        if "answer" in m:
            await pc.setRemoteDescription(RTCSessionDescription(sdp=m["answer"], type="answer"))
        elif "speak" in m:
            sp.play = sp.n
        elif "close" in m:
            break
    await pc.close()


asyncio.run(main())
