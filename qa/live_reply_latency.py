"""How fast do the voice APIs answer? End of speech -> first audible reply sound.

Plays short recorded questions at real speed (no microphone) into one session per
option, all at the same time. Billed, under a minute. Prints no keys or ids.
Usage: live_reply_latency.py OPTION ...
  live options: login|key[,model=gpt-live-1.1][,eager=medium][,client][,video][,tools=MODEL][,long]
  direct:       direct[,login][,vad=0|semantic][,model=gpt-realtime-2.1][,effort=low]
"""
import array, asyncio, base64, json, math, os, pathlib, statistics, subprocess, sys, time
from fractions import Fraction
import av, httpx, websockets
from aiortc import RTCPeerConnection, RTCRtpSender, RTCSessionDescription
from aiortc.mediastreams import MediaStreamTrack

ROOT = pathlib.Path(__file__).resolve().parent.parent
ARGS, sys.argv = sys.argv[1:], sys.argv[:1]
SRC = (ROOT / "qa/live_video_probe.py").read_text().replace("asyncio.run(main())", "")
p = {"__file__": __file__, "__name__": "probe"}
exec(compile(SRC, "live_video_probe.py", "exec"), p)
clean, auth = p["clean"], p["auth"]
TEXTS = ["Hello, can you hear me?", "What is seven plus five?", "What color is the sky on a clear day?",
         "Which day comes after Monday?", "What is the capital of France?"]
LOUD = 250
RULES = "You are a voice assistant. Reply in English, at once, with one short sentence. Never delegate these questions."


def pcm(i, rate):
    """Question i as 16-bit mono without silence at either end."""
    f = pathlib.Path(os.environ.get("QUESTIONS", "/tmp/woi-questions")) / f"{i}.wav"
    if not f.exists():
        f.parent.mkdir(exist_ok=True)
        subprocess.run(["espeak-ng", "-v", "en-us", "-s", "150", "-w", str(f), TEXTS[i]], check=True)
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", str(f), "-ac", "1", "-ar", str(rate), "-f", "s16le", "-"],
                         check=True, capture_output=True).stdout
    a = array.array("h", raw)
    keep = [n for n, v in enumerate(a) if abs(v) > LOUD]
    return a[keep[0]:keep[-1]].tobytes()


def rms(b):
    a = array.array("h", b)
    return math.sqrt(sum(v * v for v in a) / max(1, len(a)))


class Voice(MediaStreamTrack):
    kind = "audio"

    def __init__(self):
        super().__init__()
        self.buf, self.n, self.t0, self.ended = b"", 0, None, None

    def say(self, data):
        self.buf, self.ended = data, None

    async def recv(self):
        self.t0 = self.t0 or time.time()
        await asyncio.sleep(max(0, self.t0 + self.n * .02 - time.time()))
        chunk, self.buf = self.buf[:1920], self.buf[1920:]
        if chunk and not self.buf:
            self.ended = time.time()
        f = av.AudioFrame(format="s16", layout="mono", samples=960)
        f.planes[0].update(chunk.ljust(1920, b"\0"))
        f.sample_rate, f.pts, f.time_base = 48000, self.n * 960, Fraction(1, 48000)
        self.n += 1
        return f


def summary(spec, waits, said, extra):
    ok = [w for w in waits if w is not None]
    return {"option": spec, "reply_ms": waits, "median_ms": round(statistics.median(ok)) if ok else None,
            "said": said} | extra


async def ask_all(say, ended, heard):
    """Asks every question; ms from end of speech to the first loud reply sound."""
    waits = []
    for i in range(len(TEXTS)):
        heard["first"] = None
        say(i)
        while not ended():
            await asyncio.sleep(.01)
        end = ended()
        while heard["first"] is None and time.time() < end + 6:
            await asyncio.sleep(.01)
        waits.append(None if heard["first"] is None else round((heard["first"] - end) * 1000))
        while time.time() < max(end + 1.5, (heard["last"] or 0) + .9) and time.time() < end + 8:
            await asyncio.sleep(.05)
    return waits


async def live(spec, opts):
    url, h = auth(opts["kind"])
    pc, voice, said = RTCPeerConnection(), Voice(), [""]
    heard = {"first": None, "last": None}
    tasks = []
    try:
        pc.addTrack(voice)
        pc.createDataChannel("oai-events")
        if "video" in opts:
            t = pc.addTransceiver(p["Cards"](8, 200), direction="sendonly")
            t.setCodecPreferences(
                [c for c in RTCRtpSender.getCapabilities("video").codecs if c.mimeType == "video/H264"])

        @pc.on("track")
        def on_track(track):
            async def listen():
                while True:
                    f = await track.recv()
                    if rms(bytes(f.planes[0])[:f.samples * 4]) > LOUD:
                        heard["last"] = time.time()
                        heard["first"] = heard["first"] or heard["last"]
            if track.kind == "audio":
                tasks.append(asyncio.create_task(listen()))

        await pc.setLocalDescription(await pc.createOffer())
        tools = [{"type": "function", "name": "click_screen", "description": "Click a screen point.", "parameters": {
            "type": "object", "properties": {"x": {"type": "integer"}, "y": {"type": "integer"}}, "required": ["x", "y"]}}]
        session = {
            "model": opts.get("model", "gpt-live-1.2"), "speech_eagerness": opts.get("eager", "high"),
            "instructions": RULES + ("\nBackground: " + "The user works on a Linux desktop with many apps. " * 400
                                     if "long" in opts else ""),
            "delegation": {"type": "client"} if "client" in opts else {"type": "responses", "responses": {
                "model": opts.get("tools", "gpt-6-luna"), "instructions": "Click when asked.", "tools": tools}}}
        t0 = time.time()
        async with httpx.AsyncClient(timeout=20) as c:
            r = await c.post(url, headers=h, json={
                "transport": {"type": "webrtc", "sdp": pc.localDescription.sdp}, "session": session})
        if r.status_code not in (200, 201):
            return summary(spec, [], "", {"error": clean(r.text)})
        out = r.json()
        await pc.setRemoteDescription(RTCSessionDescription(out["transport"]["sdp"], "answer"))
        extra = {"delegated": 0}
        async with websockets.connect(f"wss://api.openai.com/v1/live/sessions/{out['session']['id']}/attach",
                                      additional_headers=h) as ws:
            started = asyncio.Event()

            async def read():
                async for raw in ws:
                    e = json.loads(raw)
                    k = e.get("type")
                    if k == "session.started":
                        extra["eagerness"] = e["session"].get("speech_eagerness")
                        extra["connect_ms"] = round((time.time() - t0) * 1000)
                        started.set()
                    elif k == "session.output_transcript.delta":
                        said[0] += e.get("delta") or ""
                    elif k == "session.delegation.created":
                        extra["delegated"] += 1
                    elif k == "error":
                        extra["error"] = clean(e.get("error"))
            tasks.append(asyncio.create_task(read()))
            await asyncio.wait_for(started.wait(), 10)
            await asyncio.sleep(1.5)
            waits = await ask_all(lambda i: voice.say(pcm(i, 48000)), lambda: voice.ended, heard)
            await ws.send(json.dumps({"type": "session.close"}))
            await asyncio.sleep(.5)
        return summary(spec, waits, clean(said[0]), extra)
    finally:
        for t in tasks:
            t.cancel()
        await pc.close()


async def direct(spec, opts):
    _, h = auth("login" if "login" in opts else "key")
    heard, state, said = {"first": None, "last": None}, {"buf": b"", "ended": None}, [""]
    vad = opts.get("vad", "0")
    turn = {"type": "semantic_vad", "eagerness": "high"} if vad == "semantic" else {
        "type": "server_vad", "threshold": .5, "prefix_padding_ms": 300, "silence_duration_ms": int(vad)}
    async with websockets.connect("wss://api.openai.com/v1/realtime?model=" + opts.get("model", "gpt-realtime-2.1"),
                                  additional_headers=h) as ws:
        session = {"type": "realtime", "instructions": RULES, "output_modalities": ["audio"],
                   "audio": {"input": {"format": {"type": "audio/pcm", "rate": 24000}, "turn_detection": turn},
                             "output": {"format": {"type": "audio/pcm", "rate": 24000}}}}
        if "effort" in opts:
            session["reasoning"] = {"effort": opts["effort"]}
        await ws.send(json.dumps({"type": "session.update", "session": session}))
        extra = {}

        async def send():
            t0, n = time.time(), 0
            while True:
                await asyncio.sleep(max(0, t0 + n * .02 - time.time()))
                chunk, state["buf"] = state["buf"][:960], state["buf"][960:]
                if chunk and not state["buf"]:
                    state["ended"] = time.time()
                await ws.send(json.dumps({"type": "input_audio_buffer.append",
                                          "audio": base64.b64encode(chunk.ljust(960, b"\0")).decode()}))
                n += 1

        async def read():
            async for raw in ws:
                e = json.loads(raw)
                k = e.get("type")
                if k == "response.output_audio.delta":
                    b = base64.b64decode(e["delta"])
                    if rms(b) > LOUD:
                        now = time.time()
                        heard["first"] = heard["first"] or now
                        heard["last"] = max(heard["last"] or 0, now) + len(b) / 48000
                elif k == "response.output_audio_transcript.delta":
                    said[0] += e.get("delta") or ""
                elif k == "error":
                    extra["error"] = clean(e.get("error"))
        tasks = [asyncio.create_task(send()), asyncio.create_task(read())]
        await asyncio.sleep(1.5)

        def say(i):
            state.update(buf=pcm(i, 24000), ended=None)
        try:
            waits = await ask_all(say, lambda: state["ended"], heard)
        finally:
            for t in tasks:
                t.cancel()
    return summary(spec, waits, clean(said[0]), extra)


async def one(spec):
    kind, *rest = spec.split(",")
    opts = {"kind": kind} | {k: v for k, _, v in (r.partition("=") for r in rest)}
    try:
        return await asyncio.wait_for((direct if kind == "direct" else live)(spec, opts), 75)
    except Exception as e:
        return {"option": spec, "error": f"{type(e).__name__}: {clean(e)}"}


async def bench():
    for i in range(len(TEXTS)):
        pcm(i, 48000)
    for f in asyncio.as_completed([one(a) for a in ARGS]):
        print(json.dumps(await f, ensure_ascii=False), flush=True)

asyncio.run(bench())
