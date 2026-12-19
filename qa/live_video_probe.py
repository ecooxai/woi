"""Does GPT-Live 1.2 see a live WebRTC video track? (documented live/sessions protocol)

A generated moving card shows a random number that changes during the call; the
model is asked for it twice. Silence and generated pictures only. Billed, about
30 seconds per run. Prints no keys, ids or account details.
A handover is answered with "only you receive the video". Runs go in parallel.
Usage: live_video_probe.py [login|key][:FPSxKBITS[:TEXTPIXELS[:HEIGHT]]]
The card is drawn 1920x1080 when HEIGHT is given, then sent at that height. ...
"""
import asyncio, json, pathlib, random, sys, time
from fractions import Fraction
import av, httpx, websockets
from aiortc import RTCPeerConnection, RTCRtpSender, RTCSessionDescription, VideoStreamTrack
from aiortc.codecs import h264
from aiortc.mediastreams import AudioStreamTrack
from PIL import Image, ImageDraw, ImageFont

ARGS, sys.argv = sys.argv[1:] or ["login", "key"], sys.argv[:1]
SRC = (pathlib.Path(__file__).parent / "audio_model_probe.py").read_text().replace("asyncio.run(main())", "")
base = {"__file__": __file__, "__name__": "base"}
exec(compile(SRC, "audio_model_probe.py", "exec"), base)
clean = base["clean"]
COLORS = {"red": (190, 0, 0), "green": (0, 110, 0), "blue": (0, 0, 190), "purple": (110, 0, 140)}
W, H = 1280, 720


def auth(kind):
    if kind == "key":
        s = json.loads((pathlib.Path.home() / ".local/share/woi/settings.json").read_text())
        return "https://api.openai.com/v1/live/sessions", {"Authorization": "Bearer " + s["apiKey"]}
    return "https://chatgpt.com/backend-api/codex/live/sessions", base["headers"]()


class Cards(VideoStreamTrack):
    def __init__(self, fps, size, height=0):
        super().__init__()
        self.size, self.out = ((1920, 1080), height) if height else ((W, H), H)
        self.font = ImageFont.load_default(size)
        self.fps, self.sent, self.start = fps, 0, None
        self.change()

    def change(self):
        self.number, self.color = str(random.randint(1000, 9999)), random.choice(list(COLORS))
        self.card = Image.new("RGB", self.size, COLORS[self.color])
        ImageDraw.Draw(self.card).text((self.size[0] / 2, self.size[1] / 2), self.number, font=self.font, fill="white", anchor="mm")

    async def recv(self):
        self.start = self.start or time.time()
        await asyncio.sleep(max(0, self.start + self.sent / self.fps - time.time()))
        img = self.card.copy()
        w, h = self.size
        x = self.sent * 24 % w
        ImageDraw.Draw(img).rectangle((x, h - 60, x + 80, h - 20), fill="yellow")
        if h != self.out:
            img = img.resize((w * self.out // h, self.out), Image.LANCZOS)
        f = av.VideoFrame.from_image(img)
        f.pts, f.time_base = int(self.sent * 90000 / self.fps), Fraction(1, 90000)
        self.sent += 1
        return f


async def run(spec):
    kind, rate, size, height = (spec + ":::").split(":")[:4]
    fps, kbits = map(int, (rate or "8x500").split("x"))
    h264.DEFAULT_BITRATE = h264.MIN_BITRATE = h264.MAX_BITRATE = kbits * 1000
    url, h = auth(kind)
    res, track, pc = {"login": spec}, Cards(fps, int(size or 260), int(height or 0)), RTCPeerConnection()
    try:
        pc.addTrack(AudioStreamTrack())
        pc.createDataChannel("oai-events")
        t = pc.addTransceiver(track, direction="sendonly")
        t.setCodecPreferences([c for c in RTCRtpSender.getCapabilities("video").codecs if c.mimeType == "video/H264"])
        await pc.setLocalDescription(await pc.createOffer())
        body = {"transport": {"type": "webrtc", "sdp": pc.localDescription.sdp}, "session": {
            "model": "gpt-live-1.2", "speech_eagerness": "high", "delegation": {"type": "client"},
            "instructions": "Be concise. Answer questions about the shared screen directly and yourself; never delegate. "
            "Report only what you actually see. If you receive no video, say: no picture."}}
        async with httpx.AsyncClient(timeout=20) as c:
            r = await c.post(url, headers=h, json=body)
        res["create"] = r.status_code
        if r.status_code not in (200, 201):
            return res | {"error": clean(r.text)}
        out = r.json()
        sdp, sid = out["transport"]["sdp"], out["session"]["id"]
        part = sdp.split("m=video")[-1] if "m=video" in sdp else ""
        res["video_answer"] = [x for x in part.splitlines() if x in ("a=recvonly", "a=inactive", "a=sendrecv")] or "none"
        await pc.setRemoteDescription(RTCSessionDescription(sdp, "answer"))
        async with websockets.connect(f"wss://api.openai.com/v1/live/sessions/{sid}/attach", additional_headers=h) as ws:
            heard, errors, seen, started = [""], [], {}, asyncio.Event()

            async def read():
                async for raw in ws:
                    e = json.loads(raw)
                    k = e.get("type")
                    seen[k] = seen.get(k, 0) + 1
                    if k == "session.started":
                        started.set()
                    elif k == "session.output_transcript.delta":
                        heard[-1] += e.get("delta") or ""
                    elif k == "session.delegation.created":
                        d = e.get("delegation") or e
                        await ws.send(json.dumps({
                            "type": "session.instructions.append", "delegation_id": d.get("id") or e.get("delegation_id"),
                            "content": "No helper can see the screen. Only you receive the live video. Say now the number "
                            "and color you see in it yourself, or say: no picture."}))
                    elif k == "error":
                        errors.append(clean(e.get("error")))
                    elif k in ("session.usage.updated", "session.closed") and e.get("usage"):
                        res["usage"] = e["usage"]

            async def send(kind, text):
                await ws.send(json.dumps({"type": f"session.{kind}.append", "delegation_id": None, "content": text}))

            reader = asyncio.create_task(read())
            try:
                await asyncio.wait_for(started.wait(), 5)
            except TimeoutError:
                res["started"] = "no event"
            await send("thinking", "The user is sharing their screen as live video.")
            await asyncio.sleep(3)
            res["rounds"] = []
            for n in range(2):
                if n:
                    track.change()
                    await asyncio.sleep(3)
                heard.append("")
                await send("instructions", "The user typed: which number and which background color does my shared "
                           "screen show right now? Answer aloud now.")
                await asyncio.sleep(8)
                digits = "".join(x for x in heard[-1] if x.isdigit())
                res["rounds"].append({"shown": f"{track.number} {track.color}", "said": clean(heard[-1]),
                                      "right": track.number in digits})
            video = [s for s in (await pc.getStats()).values() if s.type == "outbound-rtp" and s.kind == "video"]
            res["frames"], res["video_kB"] = track.sent, sum(s.bytesSent for s in video) // 1000
            await ws.send(json.dumps({"type": "session.close"}))
            await asyncio.sleep(1.5)
            reader.cancel()
            res["events"], res["errors"] = seen, errors
    except Exception as e:
        res["error"] = f"{type(e).__name__}: {clean(e)}"
    finally:
        await pc.close()
    return res


async def main():
    for f in asyncio.as_completed([run(a) for a in ARGS]):
        print(json.dumps(await f, ensure_ascii=False), flush=True)

asyncio.run(main())
