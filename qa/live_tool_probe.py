"""Can GPT-Live 1.2 use tools by itself? Generated screen and speech only; prints no keys or ids.

refuse  every way to register tools on the voice model itself (HTTP and session.update)
told    the prompt says it owns a click function; which events arrive when asked to click?
spoken  no tools: it sees the screen video and says "click X Y", which an app could parse
self    GPT-Live named as its own backend model
luna    today's setup: the text model gets the request and calls click
direct  the Realtime API: the audio model calls click itself, from one screenshot
Billed, under a minute. Usage: live_tool_probe.py [MODE ...]
"""
import asyncio, base64, io, json, pathlib, re, subprocess, sys, time
import httpx, websockets
from aiortc import RTCPeerConnection, RTCRtpSender, RTCSessionDescription
from PIL import Image, ImageDraw, ImageFont

ROOT = pathlib.Path(__file__).resolve().parent.parent
MODES, sys.argv = sys.argv[1:] or ["refuse", "told", "spoken", "self", "luna", "direct"], sys.argv[:1]
p = {"__file__": __file__, "__name__": "probe"}
exec(compile((ROOT / "qa/live_reply_latency.py").read_text().replace("asyncio.run(bench())", ""), "rl", "exec"), p)
clean, auth, Voice = p["clean"], p["auth"], p["Voice"]
W, H = 1280, 720
BUTTONS = {"Save": (210, 150), "Cancel": (1040, 560), "Print": (700, 330)}
CLICK = {"type": "function", "name": "click", "description": "Click a screen point, in pixels of the screen picture.",
         "parameters": {"type": "object", "properties": {"x": {"type": "integer"}, "y": {"type": "integer"}},
                        "required": ["x", "y"], "additionalProperties": False}}
SCREEN = f"The screen picture is {W} wide and {H} high; x grows to the right and y down."
PROMPT = {
    "told": f"You control the user's computer. {SCREEN} You have one function of your own: click(x, y). When asked to "
            "click, call click yourself at once. Never delegate. Say nothing else.",
    "spoken": f"You control the user's computer by voice code. {SCREEN} When asked to click something, find its center "
              "in the live video and say only: click, then x, then y, as numbers, for example: click 320 480. Never "
              "delegate. Say no other word.",
    "luna": "You control the user's computer through the backend. Delegate every click request at once. Say nothing.",
    "self": "You control the user's computer through the backend. Delegate every click request at once. Say nothing.",
    "direct": f"You control the user's computer. {SCREEN} When asked to click, call click at once. Say nothing.",
}


def screen():
    img = Image.new("RGB", (W, H), "#e9ebf0")
    d, font = ImageDraw.Draw(img), ImageFont.load_default(26)
    for name, (x, y) in BUTTONS.items():
        d.rounded_rectangle((x - 80, y - 28, x + 80, y + 28), 8, fill="#2457c5")
        d.text((x, y), name, font=font, fill="white", anchor="mm")
    return img


def speech(name, rate):
    f = pathlib.Path("/tmp/woi-questions") / f"click-{name}.wav"
    f.parent.mkdir(exist_ok=True)
    if not f.exists():
        subprocess.run(["espeak-ng", "-v", "en-us", "-s", "150", "-w", str(f), f"Click the {name} button."], check=True)
    return subprocess.run(["ffmpeg", "-v", "error", "-i", str(f), "-af", "areverse,silenceremove=1:0:-45dB,areverse",
                           "-ac", "1", "-ar", str(rate), "-f", "s16le", "-"], check=True, capture_output=True).stdout


def judge(name, point, ms):
    x, y = BUTTONS[name]
    hit = bool(point) and abs(point[0] - x) <= 80 and abs(point[1] - y) <= 28
    return {"button": name, "at": BUTTONS[name], "got": point, "hit": hit, "ms_after_speech": ms}


async def refuse():
    url, h = auth("key")
    res = {}
    pc = RTCPeerConnection()
    pc.addTrack(Voice())
    pc.createDataChannel("oai-events")
    await pc.setLocalDescription(await pc.createOffer())
    shapes = {
        "session.tools": {"tools": [CLICK], "delegation": {"type": "client"}},
        "session.tools, no delegation": {"tools": [CLICK]},
        "session.tool_choice": {"tool_choice": "auto"},
        "delegation.tools": {"delegation": {"type": "client", "tools": [CLICK]}},
        "delegation type function": {"delegation": {"type": "function", "tools": [CLICK]}},
        "delegation type none": {"delegation": {"type": "none"}},
        "GPT-Live as its own backend": {"delegation": {"type": "responses", "responses": {
            "model": "gpt-live-1.2", "tools": [CLICK]}}},
    }
    async with httpx.AsyncClient(timeout=20) as c:
        async def post(extra):
            r = await c.post(url, headers=h, json={"transport": {"type": "webrtc", "sdp": pc.localDescription.sdp},
                                                   "session": {"model": "gpt-live-1.2"} | extra})
            return r
        for name, r in zip(shapes, await asyncio.gather(*map(post, shapes.values()))):
            if r.status_code in (200, 201):
                s = r.json()["session"]
                res[name] = {"status": r.status_code, "session keeps": {k: s.get(k) for k in ("tools", "delegation")}}
                async with websockets.connect(f"wss://api.openai.com/v1/live/sessions/{s['id']}/attach",
                                              additional_headers=h) as ws:
                    await ws.send(json.dumps({"type": "session.close"}))
            else:
                res[name] = {"status": r.status_code, "error": clean(r.text)[:300]}
    await pc.close()
    return res


async def live(mode):
    url, h = auth("key")
    res, pc, voice, tasks = {"rounds": [], "events": {}, "errors": []}, RTCPeerConnection(), Voice(), []
    try:
        pc.addTrack(voice)
        pc.createDataChannel("oai-events")
        cards = p["p"]["Cards"](8, 100)
        cards.card = screen()
        t = pc.addTransceiver(cards, direction="sendonly")
        t.setCodecPreferences([c for c in RTCRtpSender.getCapabilities("video").codecs if c.mimeType == "video/H264"])

        @pc.on("track")
        def on_track(track):
            async def drain():
                while True:
                    await track.recv()
            tasks.append(asyncio.create_task(drain()))
        await pc.setLocalDescription(await pc.createOffer())
        session = {"model": "gpt-live-1.2", "speech_eagerness": "high", "instructions": PROMPT[mode],
                   "delegation": {"type": "client"} if mode not in ("luna", "self") else {"type": "responses", "responses": {
                       **({"model": "gpt-live-1.2"} if mode == "self" else {
                           "model": "gpt-6-luna", "service_tier": "priority", "reasoning": {"effort": "none"}}),
                       "instructions": f"{SCREEN} Call click for every click request.", "tools": [CLICK]}}}
        async with httpx.AsyncClient(timeout=20) as c:
            r = await c.post(url, headers=h, json={
                "transport": {"type": "webrtc", "sdp": pc.localDescription.sdp}, "session": session})
        if r.status_code not in (200, 201):
            return {"error": clean(r.text)}
        out = r.json()
        await pc.setRemoteDescription(RTCSessionDescription(out["transport"]["sdp"], "answer"))
        async with websockets.connect(f"wss://api.openai.com/v1/live/sessions/{out['session']['id']}/attach",
                                      additional_headers=h, max_size=None) as ws:
            started, st = asyncio.Event(), {"said": "", "point": None, "at": None, "handed": None}

            async def read():
                async for raw in ws:
                    e = json.loads(raw)
                    k = e["type"]
                    inner = e.get("event") or {}
                    name = k + (":" + inner["type"] if inner.get("type") else "")
                    res["events"][name] = res["events"].get(name, 0) + 1
                    if k == "session.started":
                        started.set()
                    elif k == "session.output_transcript.delta":
                        st["said"] += e.get("delta") or ""
                        m = re.search(r"(\d{1,4})\D+(\d{1,4})(?=\D)", st["said"] + " ")
                        if m and mode in ("told", "spoken"):
                            st["point"], st["at"] = [int(m[1]), int(m[2])], time.time()
                    elif k == "session.delegation.created":
                        st["handed"] = st["handed"] or time.time()
                    elif inner.get("type") == "response.output_item.done" and inner["item"]["type"] == "function_call":
                        a = json.loads(inner["item"]["arguments"])
                        if not st["point"]:
                            st["point"], st["at"] = [a["x"], a["y"]], time.time()
                        await ws.send(json.dumps({"type": "response.item.create", "item": {
                            "type": "function_call_output", "call_id": inner["item"]["call_id"], "output": "clicked"}}))
                        await ws.send(json.dumps({"type": "response.create"}))
                    elif k == "error":
                        res["errors"].append(clean(e.get("error"))[:300])
            tasks.append(asyncio.create_task(read()))
            await asyncio.wait_for(started.wait(), 10)
            if mode == "told":
                await ws.send(json.dumps({"type": "session.update", "session": {"tools": [CLICK]}}))
            await asyncio.sleep(3)
            for name in BUTTONS:
                st.update(said="", point=None, at=None, handed=None)
                voice.say(speech(name, 48000))
                end = time.time() + 9
                while time.time() < end and not (st["at"] and time.time() > st["at"] + 1.2):
                    await asyncio.sleep(.05)
                ms = lambda t: round((t - voice.ended) * 1000) if t and voice.ended else None
                res["rounds"].append(judge(name, st["point"], ms(st["at"])) | {
                    "said": clean(st["said"]), "handed_over_ms": ms(st["handed"])})
                await asyncio.sleep(1.5)
            await ws.send(json.dumps({"type": "session.close"}))
            await asyncio.sleep(.5)
    finally:
        for t in tasks:
            t.cancel()
        await pc.close()
    return res


async def direct(_):
    _, h = auth("key")
    res, st = {"rounds": [], "errors": []}, {"buf": b"", "ended": None, "point": None, "at": None}
    png = io.BytesIO()
    screen().save(png, "PNG")
    async with websockets.connect("wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1", additional_headers=h,
                                  max_size=None) as ws:
        send = lambda o: ws.send(json.dumps(o))
        await send({"type": "session.update", "session": {
            "type": "realtime", "instructions": PROMPT["direct"], "output_modalities": ["audio"], "tools": [CLICK],
            "tool_choice": "auto", "audio": {"input": {"format": {"type": "audio/pcm", "rate": 24000}, "turn_detection": {
                "type": "server_vad", "threshold": .5, "prefix_padding_ms": 300, "silence_duration_ms": 200}}}}})
        await send({"type": "conversation.item.create", "item": {"type": "message", "role": "user", "content": [{
            "type": "input_image", "image_url": "data:image/png;base64," + base64.b64encode(png.getvalue()).decode()}]}})

        async def feed():
            t0, n = time.time(), 0
            while True:
                await asyncio.sleep(max(0, t0 + n * .02 - time.time()))
                chunk, st["buf"] = st["buf"][:960], st["buf"][960:]
                if chunk and not st["buf"]:
                    st["ended"] = time.time()
                await send({"type": "input_audio_buffer.append",
                            "audio": base64.b64encode(chunk.ljust(960, b"\0")).decode()})
                n += 1

        async def read():
            async for raw in ws:
                e = json.loads(raw)
                if e["type"] == "response.function_call_arguments.done":
                    a = json.loads(e["arguments"])
                    st["point"], st["at"] = [a["x"], a["y"]], time.time()
                    await send({"type": "conversation.item.create", "item": {
                        "type": "function_call_output", "call_id": e["call_id"], "output": "clicked"}})
                elif e["type"] == "error":
                    res["errors"].append(clean(e.get("error"))[:300])
        tasks = [asyncio.create_task(feed()), asyncio.create_task(read())]
        try:
            await asyncio.sleep(2)
            for name in BUTTONS:
                st.update(buf=speech(name, 24000), ended=None, point=None, at=None)
                end = time.time() + 9
                while time.time() < end and not st["at"]:
                    await asyncio.sleep(.05)
                res["rounds"].append(judge(name, st["point"], round((st["at"] - st["ended"]) * 1000)
                                           if st["at"] and st["ended"] else None))
                await asyncio.sleep(1.5)
        finally:
            for t in tasks:
                t.cancel()
    return res


async def main():
    async def one(m):
        try:
            return m, await asyncio.wait_for(refuse() if m == "refuse" else direct(m) if m == "direct" else live(m), 60)
        except Exception as e:
            return m, {"error": f"{type(e).__name__}: {clean(e)}"}
    for b in BUTTONS:
        speech(b, 48000)
    for f in asyncio.as_completed([one(m) for m in MODES]):
        m, r = await f
        print(f"== {m}\n{json.dumps(r, indent=1, ensure_ascii=False)}", flush=True)


asyncio.run(main())
