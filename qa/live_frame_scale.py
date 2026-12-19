"""In which pixel scale does the text model of a GPT-Live 1.2 session see video frames?

Streams a picture with a yellow button at 70 % / 30 % and asks, by voice, to click
it; no screenshot is sent, so the x/y of the click show the scale. Billed (API key),
about 25 s. Usage: live_frame_scale.py 1920x1080 1280x720 ...
"""
import asyncio, json, pathlib, subprocess, sys, time
from fractions import Fraction
import av, httpx, websockets
from aiortc import RTCPeerConnection, RTCRtpSender, RTCSessionDescription
from aiortc.codecs import h264
from aiortc.mediastreams import VideoStreamTrack
from PIL import Image, ImageDraw

SIZES, sys.argv = sys.argv[1:], sys.argv[:1]
SRC = (pathlib.Path(__file__).parent / "live_reply_latency.py").read_text().split("\nasync def bench")[0]
q = {"__file__": __file__, "__name__": "probe"}
exec(compile(SRC, "live_reply_latency.py", "exec"), q)
q["TEXTS"][:] = ["Click the yellow button.", "Click the yellow button again."]
h264.DEFAULT_BITRATE = h264.MIN_BITRATE = h264.MAX_BITRATE = 500_000


class Picture(VideoStreamTrack):
    def __init__(self, w, h):
        super().__init__()
        self.img = Image.new("RGB", (w, h), "navy")
        ImageDraw.Draw(self.img).rectangle((w * .7 - 60, h * .3 - 20, w * .7 + 60, h * .3 + 20), fill="yellow")
        self.n, self.t0 = 0, None

    async def recv(self):
        self.t0 = self.t0 or time.time()
        await asyncio.sleep(max(0, self.t0 + self.n / 8 - time.time()))
        f = av.VideoFrame.from_image(self.img)
        f.pts, f.time_base = int(self.n * 90000 / 8), Fraction(1, 90000)
        self.n += 1
        return f


def calls(x, found):
    if isinstance(x, dict):
        if x.get("type") == "function_call" and x.get("arguments") and x.get("call_id"):
            found[x["call_id"]] = x["arguments"]
        for v in x.values():
            calls(v, found)
    elif isinstance(x, list):
        for v in x:
            calls(v, found)


async def run(size):
    w, h = map(int, size.split("x"))
    url, head = q["auth"]("key")
    pc, voice, found, text = RTCPeerConnection(), q["Voice"](), {}, {}
    pc.addTrack(voice)
    pc.createDataChannel("oai-events")
    t = pc.addTransceiver(Picture(w, h), direction="sendonly")
    t.setCodecPreferences([c for c in RTCRtpSender.getCapabilities("video").codecs if c.mimeType == "video/H264"])
    await pc.setLocalDescription(await pc.createOffer())
    tool = {"type": "function", "name": "click_screen", "description": "Click a point, in pixels of the image.",
            "parameters": {"type": "object", "properties": {"x": {"type": "integer"}, "y": {"type": "integer"},
                           "image_width": {"type": "integer"}, "image_height": {"type": "integer"}},
                           "required": ["x", "y", "image_width", "image_height"]}}
    async with httpx.AsyncClient(timeout=20) as c:
        r = await c.post(url, headers=head, json={
            "transport": {"type": "webrtc", "sdp": pc.localDescription.sdp},
            "session": {"model": "gpt-live-1.2", "speech_eagerness": "high",
                        "instructions": "Your backend sees the user's screen and can click on it. Delegate every "
                        "request to click at once, as your first output, without a word. You cannot click yourself.",
                        "delegation": {"type": "responses", "responses": {
                            "model": "gpt-6-luna", "reasoning": {"effort": "low"}, "tools": [tool],
                            "instructions": "Click what the user asks for, at once, in the newest image you have."}}}})
    if r.status_code not in (200, 201):
        print(size, q["clean"](r.text)[:200])
        return
    out = r.json()
    await pc.setRemoteDescription(RTCSessionDescription(out["transport"]["sdp"], "answer"))
    async with websockets.connect(f"wss://api.openai.com/v1/live/sessions/{out['session']['id']}/attach",
                                  additional_headers=head) as ws:
        async def read():
            async for raw in ws:
                e = json.loads(raw)
                if "transcript" in str(e.get("type")):
                    text[e["type"]] = text.get(e["type"], "") + str(e.get("delta") or "")
                calls(e, found)
        task = asyncio.create_task(read())
        await asyncio.sleep(4)
        for i in range(2):
            voice.say(q["pcm"](i, 48000))
            await asyncio.sleep(7)
        await ws.send(json.dumps({"type": "session.close"}))
        await asyncio.sleep(.3)
        task.cancel()
    print(f"sent {size}: button at {w * .7:.0f},{h * .3:.0f}; clicks:", *found.values() or [f"none; {text}"])
    await pc.close()


async def main():
    await asyncio.gather(*map(run, SIZES))

asyncio.run(main())
