"""Can a GPT-Live model see a picture over the Codex login route?

Each session gets its own random number on a coloured card, sent as an unmoving
video track, then is asked to read it. It also tries the picture as an image
item. Generated pictures and silence only; no camera, microphone or screen.
Usage: live_image_probe.py MODEL[:novideo|:responses] ...
"""
import asyncio, base64, json, random, subprocess, sys
import av, httpx, websockets
from aiortc import RTCPeerConnection, RTCRtpSender, RTCSessionDescription, VideoStreamTrack
from aiortc.mediastreams import AudioStreamTrack
sys.argv, MODELS = sys.argv[:1], sys.argv[1:]
import pathlib
SRC = (pathlib.Path(__file__).parent / "audio_model_probe.py").read_text().replace("asyncio.run(main())", "")
base = {"__file__": __file__, "__name__": "base"}
exec(compile(SRC, "audio_model_probe.py", "exec"), base)

COLORS = {"red": "0xC00000", "green": "0x007000", "blue": "0x0000C0", "purple": "0x700090"}
W = H = 640


def card(number, color, fmt):
    out = ["-f", "rawvideo", "-pix_fmt", "yuv420p"] if fmt == "raw" else ["-f", "image2", "-c:v", "png"]
    return subprocess.run(
        ["ffmpeg", "-v", "error", "-f", "lavfi", "-i", f"color={COLORS[color]}:s={W}x{H}", "-vf",
         f"drawtext=text={number}:fontsize=220:fontcolor=white:x=(w-tw)/2:y=(h-th)/2", "-frames:v", "1", *out, "-"],
        check=True, capture_output=True).stdout


class Card(VideoStreamTrack):
    def __init__(self, raw):
        super().__init__()
        self.raw, self.sent = raw, 0

    async def recv(self):
        pts, tb = await self.next_timestamp()
        f = av.VideoFrame(W, H, "yuv420p")
        o = 0
        for p, (w, h) in zip(f.planes, [(W, H), (W // 2, H // 2), (W // 2, H // 2)]):
            p.update(b"".join(self.raw[o + y * w:o + y * w + w].ljust(p.line_size, b"\0") for y in range(h)))
            o += w * h
        f.pts, f.time_base = pts, tb
        self.sent += 1
        return f


async def run(spec):
    model, _, opt = spec.partition(":")
    number, color = str(random.randint(1000, 9999)), random.choice(list(COLORS))
    res = {"model": spec, "shown": f"{number} {color}"}
    h = base["headers"]() | {"openai-alpha": "quicksilver=v2"}
    pc = RTCPeerConnection()
    track = Card(card(number, color, "raw"))
    try:
        pc.addTrack(AudioStreamTrack())
        pc.createDataChannel("oai-events")
        if opt != "novideo":
            t = pc.addTransceiver(track, direction="sendonly")
            t.setCodecPreferences([c for c in RTCRtpSender.getCapabilities("video").codecs if c.mimeType == "video/H264"])
        await pc.setLocalDescription(await pc.createOffer())
        body = {"sdp": pc.localDescription.sdp, "session": {
            "model": model, "instructions": "Answer in English, briefly, yourself. Never delegate. "
            "Describe only what you actually see. If you receive no picture or video, say: no picture.",
            "audio": {"output": {"voice": "himari"}}, "delegation": {"type": "responses", "responses": {
                "model": "gpt-6-luna", "instructions": "Describe the attached camera frames."}}
            if opt == "responses" else {"type": "client"}}}
        async with httpx.AsyncClient(timeout=20) as c:
            r = await c.post(base["CALLS"], headers=h, json=body)
        res["call"] = r.status_code
        if r.status_code not in (200, 201):
            return res | {"error": base["clean"](r.text)}
        res["answer_video"] = [l for l in r.text.splitlines() if l.startswith("m=video")] + [
            l for l in r.text.split("m=video")[-1].splitlines() if l in ("a=recvonly", "a=inactive", "a=sendrecv")
        ] if "m=video" in r.text else None
        await pc.setRemoteDescription(RTCSessionDescription(r.text, "answer"))
        cid = r.headers["location"].rstrip("/").split("/")[-1]
        async with websockets.connect(f"wss://api.openai.com/v1/live/{cid}", additional_headers=h) as ws:
            said, errors, seen, jobs = [], [], {}, []

            async def read():
                async for raw in ws:
                    e = json.loads(raw)
                    k = e.get("type")
                    seen[k] = seen.get(k, 0) + 1
                    if k == "session.usage.updated":
                        res["usage"] = e.get("usage") or {x: v for x, v in e.items() if x != "type"}
                    if k == "error":
                        errors.append(base["clean"](e["error"].get("message")))
                    if k == "delegation.created":
                        # No helper exists: hand the question back to the model's own view.
                        jobs.append(1)
                        await ws.send(json.dumps({
                            "type": "delegation.context.append", "delegation_item_id": e["item"]["id"],
                            "content": [{"type": "input_text", "text": "No helper can see the picture. Only you receive "
                                         "the live video. Say now the number and color you see in it, or say: no picture."}]}))
                    if k == "turn.done" and e["turn"].get("role") == "assistant":
                        said.append(e["turn"].get("transcript"))

            reader = asyncio.create_task(read())

            async def ask(text, wait, extra=None):
                n = len(said)
                content = [{"type": "input_text", "text": text} | (extra or {})]
                await ws.send(json.dumps({"type": "session.context.append", "content": content}))
                for _ in range(wait * 10):
                    await asyncio.sleep(.1)
                    if len(said) > n + (1 if jobs else 0):
                        return

            await asyncio.sleep(5)
            await ask("The user typed (instead of speaking): What number and background color "
                      "do you see in my live video right now?", 12)
            await asyncio.sleep(1)
            jobs.clear()
            await ask("The user typed (instead of speaking): Read me the digits on the card in the video.", 12)
            jobs.clear()
            await ask("Say only this, as digits: click x 1187, y 342.", 8)
            res["said"], res["frames_sent"] = list(said), track.sent
            url = "data:image/png;base64," + base64.b64encode(card(number, color, "png")).decode()
            errors.clear()
            for item in ({"type": "input_image", "image_url": url}, {"type": "input_text", "text": "Picture", "image_url": url}):
                await ws.send(json.dumps({"type": "session.context.append", "content": [item]}))
            await asyncio.sleep(3)
            res["image_item_errors"], res["events"] = list(errors), seen
            await ws.send(json.dumps({"type": "session.close"}))
            reader.cancel()
        ok = any(number in "".join(ch for ch in (s or "") if ch.isalnum()) for s in res["said"])
        res["read_number"] = ok
    except Exception as e:
        res["error"] = f"{type(e).__name__}: {base['clean'](e)}"
    finally:
        await pc.close()
    return res


async def main():
    for f in asyncio.as_completed([run(m) for m in MODELS]):
        print(json.dumps(await f, ensure_ascii=False), flush=True)

asyncio.run(main())
