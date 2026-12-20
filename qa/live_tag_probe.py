"""Can GPT-Live 1.2 control the screen by saying it? It sees a generated screen as video and
answers spoken commands with <pointer-click>(x,y)</pointer-click> and the like, which an app could parse.

tags   the tag format      words  plain words: "click 320 480"      short  a click is only "320 480"
norm   the tags, with coordinates from 0 to 1000 whatever the size      mini   the same with short tags      pix    short tags in pixels
model=NAME  today's way: that text model gets the request and calls the tool
A number counts as complete only once the character after it is there: "1059" can come as "105" and "9".
Without one the action waits for 350 ms of quiet. Per command: what it said, hit or miss, ms from end of speech to the full action, seconds of audible voice.
Generated screen and speech only; prints no keys or ids. Billed to the API key, about a minute per run.
Usage: live_tag_probe.py [FORMAT[:SEED[:VIDEOHEIGHT[:EAGERNESS]]] ...]   (runs go in parallel)
"""
import os
import asyncio, json, pathlib, random, re, subprocess, sys, time
from fractions import Fraction
import av, httpx, websockets
from aiortc import RTCPeerConnection, RTCRtpSender, RTCSessionDescription, VideoStreamTrack
from aiortc.codecs import h264
from PIL import Image, ImageDraw, ImageFont

ROOT = pathlib.Path(__file__).resolve().parent.parent
SPECS, sys.argv = sys.argv[1:] or ["tags", "words"], sys.argv[:1]
p = {"__file__": __file__, "__name__": "probe"}
exec(compile((ROOT / "qa/live_reply_latency.py").read_text().replace("asyncio.run(bench())", ""), "rl", "exec"), p)
clean, auth, Voice, rms, LOUD = p["clean"], p["auth"], p["Voice"], p["rms"], p["LOUD"]
h264.DEFAULT_BITRATE = h264.MIN_BITRATE = h264.MAX_BITRATE = int(os.environ.get("KBPS", 1000)) * 1000
W, H = 1280, 720
RULES = (f"You control the user's computer. You see its screen as live video, {W} wide and {H} high; x grows to the "
         "right, y down. Never delegate. When the user asks for an action on the screen, find the center of the target "
         "in the video and answer at once with only the action, no other word before or after:\n")
FORMAT = {
    "tags": "<pointer-click>(x,y)</pointer-click>\n<pointer-scroll>(x,y,distance)</pointer-scroll> distance in pixels, "
            "positive is down\n<pointer-drag>(x1,y1),(x2,y2)</pointer-drag>\n<type-keys>text</type-keys>\n"
            "Example: <pointer-click>(320,480)</pointer-click>\n",
    "words": "click x y\nscroll x y distance (in pixels; say up or down before it)\ndrag x1 y1 to x2 y2\ntype the text\n"
             "Example: click 320 480\n",
    "short": "for a click only x y\nscroll x y distance (in pixels)\ndrag x1 y1 to x2 y2\ntype the text\n"
             "Example of a click: 320 480\n",
}
FORMAT["norm"] = FORMAT["tags"].replace("distance in pixels", "distance in the same unit").replace("320,480", "250,667")
FORMAT["mini"] = ("<click>(x,y)\n<scroll>(x,y,distance) distance in the same unit, positive is down\n"
                  "<drag>(x1,y1),(x2,y2)\n<type>(text)\nExample: <click>(250,667)\n")
FORMAT["pix"] = FORMAT["mini"].replace("the same unit", "pixels").replace("(250,667)", "(320,480)")
UNIT = ("You control the user's computer. You see its screen as live video. Positions are whole numbers from 0 to 1000: x "
        "from the left edge (0) to the right edge (1000), y from the top edge (0) to the bottom edge (1000). Never ")
TAIL = "For anything else, such as a question, answer normally in one short sentence without an action."
NUM = {"type": "integer"}
TOOLS = [{"type": "function", "name": n, "description": d, "parameters": {
    "type": "object", "properties": a, "required": list(a), "additionalProperties": False}} for n, d, a in (
    ("click", "Click a point.", {"x": NUM, "y": NUM}),
    ("scroll", "Scroll at a point; distance in pixels, positive is down.", {"x": NUM, "y": NUM, "distance": NUM}),
    ("drag", "Drag from point 1 to point 2.", {"x1": NUM, "y1": NUM, "x2": NUM, "y2": NUM}),
    ("type", "Type text.", {"text": {"type": "string"}}))]
# command, action, target(s)
ASKS = [("Click the Save button.", "click", ["Save"]),
        ("Click the gear icon.", "click", ["gear"]),
        ("Click Downloads in the side bar.", "click", ["Downloads"]),
        ("Click the search box.", "click", ["search"]),
        ("Type hello world.", "type", []),
        ("Scroll down in the file list.", "scroll", ["list"]),
        ("Drag the red circle onto the green square.", "drag", ["circle", "square"]),
        ("What color is the circle?", "none", [])]


def screen(seed):
    """A file-manager like screen whose parts move with the seed. Returns picture and boxes by name."""
    r, box = random.Random(seed), {}
    img = Image.new("RGB", (W, H), "#e9ebf0")
    d, f = ImageDraw.Draw(img), lambda n: ImageFont.load_default(n)
    left = r.randint(0, 1) * (W - 210)  # side bar left or right
    d.rectangle((left, 50, left + 210, H), fill="#dfe3ea")
    names = ["Home", "Documents", "Downloads", "Pictures", "Music", "Videos"]
    r.shuffle(names)
    top = r.randint(70, 200)
    for i, n in enumerate(names):
        y = top + i * 34
        d.text((left + 24, y + 17), n, font=f(16), fill="#223", anchor="lm")
        box[n] = (left + 8, y, left + 202, y + 34)
    d.rectangle((0, 0, W, 50), fill="#2b3040")
    x = r.randint(300, 600)
    d.rounded_rectangle((x, 10, x + 300, 40), 8, fill="white")
    d.text((x + 12, 25), "Search", font=f(15), fill="#888", anchor="lm")
    box["search"] = (x, 10, x + 300, 40)
    icons = [1060, 1110, 1160]
    r.shuffle(icons)
    g, m, b = icons
    for k in range(8):
        d.regular_polygon((g, 25, 13), 4, rotation=k * 22.5, fill="#dde")
    d.ellipse((g - 5, 20, g + 5, 30), fill="#2b3040")
    box["gear"] = (g - 15, 10, g + 15, 40)
    for k in (-8, 0, 8):
        d.line((m - 11, 25 + k, m + 11, 25 + k), fill="#dde", width=3)
    d.ellipse((b - 10, 15, b + 10, 35), outline="#dde", width=3)
    mid = 230 if left == 0 else 20
    d.rectangle((mid, 70, mid + 480, 560), fill="white", outline="#bbc")
    for i in range(16):
        d.text((mid + 16, 85 + i * 30), f"file-{r.randint(100, 999)}.txt", font=f(15), fill="#334", anchor="lm")
    box["list"] = (mid, 70, mid + 480, 560)
    ex = mid + 520
    for n, off in (("circle", r.randint(0, 120)), ("square", r.randint(290, 380))):
        yy = r.randint(100, 480)
        q = (ex + off, yy, ex + off + 64, yy + 64)
        d.ellipse(q, fill="#c62828") if n == "circle" else d.rectangle(q, fill="#2e7d32")
        box[n] = q
    xs = [mid + 40, mid + 220, mid + 400]
    r.shuffle(xs)
    for n, bx in zip(("Save", "Cancel", "Print"), xs):
        d.rounded_rectangle((bx, 610, bx + 130, 650), 8, fill="#2457c5")
        d.text((bx + 65, 630), n, font=f(18), fill="white", anchor="mm")
        box[n] = (bx, 610, bx + 130, 650)
    return img, box


class Desk(VideoStreamTrack):
    def __init__(self, img, height, fps=8):
        super().__init__()
        self.img = img if height == H else img.resize((W * height // H, height), Image.LANCZOS)
        self.fps, self.sent, self.t0 = fps, 0, None

    async def recv(self):
        self.t0 = self.t0 or time.time()
        await asyncio.sleep(max(0, self.t0 + self.sent / self.fps - time.time()))
        img = self.img.copy()
        if self.sent // 4 % 2:  # a blinking caret, like a real desktop
            ImageDraw.Draw(img).rectangle((4, img.height - 16, 6, img.height - 4), fill="black")
        f = av.VideoFrame.from_image(img)
        f.pts, f.time_base = int(self.sent * 90000 / self.fps), Fraction(1, 90000)
        self.sent += 1
        return f


def speech(text):
    f = pathlib.Path("/tmp/woi-questions") / ("tag-" + re.sub(r"\W+", "-", text.lower()) + ".wav")
    f.parent.mkdir(exist_ok=True)
    if not f.exists():
        subprocess.run(["espeak-ng", "-v", "en-us", "-s", "150", "-w", str(f), text], check=True)
    return subprocess.run(["ffmpeg", "-v", "error", "-i", str(f), "-af", "areverse,silenceremove=1:0:-45dB,areverse",
                           "-ac", "1", "-ar", "48000", "-f", "s16le", "-"], check=True, capture_output=True).stdout


NEED = {"click": 2, "scroll": 3, "drag": 4}


def parse(kind, said):
    """(action, numbers or text) once complete, else None. `kind` is the asked action."""
    low = said.lower()
    verb = next((v for v in ("click", "scroll", "drag", "type") if v in low), None)
    if verb is None and kind == "click" and len(re.findall(r"\d+", said)) >= 2:
        verb = "click"
    if verb is None:
        return None
    if verb == "type":
        return (verb, clean(said))
    nums = [int(n) for n in re.findall(r"-?\d+(?=\D)", said)]
    return (verb, nums[:NEED[verb]]) if len(nums) >= NEED[verb] else None


def judge(want, targets, got, box):
    if want == "none":
        return got is None
    if got is None or got[0] != want:
        return False
    if want == "type":
        return "hello world" in re.sub(r"[^a-z ]", "", got[1].lower())
    inside = lambda n, x, y: box[n][0] <= x <= box[n][2] and box[n][1] <= y <= box[n][3]
    return all(inside(n, *got[1][2 * i:2 * i + 2]) for i, n in enumerate(targets))


async def run(spec):
    fmt, seed, height, eager = (spec + ":::").split(":")[:4]
    url, h = auth("key")
    img, box = screen(int(seed or 1))
    unit = fmt in ("norm", "mini")
    rules = UNIT + RULES.split("Never ", 1)[1] if unit else RULES
    if unit:
        box = {n: (b[0] / W * 1000, b[1] / H * 1000, b[2] / W * 1000, b[3] / H * 1000) for n, b in box.items()}
    res = {"run": spec, "rounds": [], "errors": [], "events": {}}
    pc, voice, tasks = RTCPeerConnection(), Voice(), []
    audio = {"first": None, "loud": 0}
    try:
        pc.addTrack(voice)
        pc.createDataChannel("oai-events")
        t = pc.addTransceiver(Desk(img, int(height or H)), direction="sendonly")
        t.setCodecPreferences([c for c in RTCRtpSender.getCapabilities("video").codecs if c.mimeType == "video/H264"])

        @pc.on("track")
        def on_track(track):
            async def listen():
                while True:
                    f = await track.recv()
                    if rms(bytes(f.planes[0])[:f.samples * 4]) > LOUD:
                        audio["first"] = audio["first"] or time.time()
                        audio["loud"] += f.samples / f.sample_rate
            if track.kind == "audio":
                tasks.append(asyncio.create_task(listen()))
        await pc.setLocalDescription(await pc.createOffer())
        async with httpx.AsyncClient(timeout=20) as c:
            r = await c.post(url, headers=h, json={
                "transport": {"type": "webrtc", "sdp": pc.localDescription.sdp},
                "session": {"model": "gpt-live-1.2", "speech_eagerness": eager or "high"} | ({
                    "instructions": rules + FORMAT[fmt] + TAIL, "delegation": {"type": "client"}} if fmt in FORMAT else {
                    "instructions": "You control the user's computer through the backend. Delegate every action on the "
                    "screen at once and say nothing. " + TAIL, "delegation": {"type": "responses", "responses": {
                        "model": fmt.split("=")[1], "service_tier": "priority", "reasoning": {"effort": "none"},
                        "instructions": f"The screen picture is {W} wide and {H} high. Call the matching tool at once.",
                        "tools": TOOLS}}})})
        if r.status_code not in (200, 201):
            return res | {"error": clean(r.text)[:300]}
        out = r.json()
        await pc.setRemoteDescription(RTCSessionDescription(out["transport"]["sdp"], "answer"))
        async with websockets.connect(f"wss://api.openai.com/v1/live/sessions/{out['session']['id']}/attach",
                                      additional_headers=h, max_size=None) as ws:
            started, st = asyncio.Event(), {}

            async def read():
                async for raw in ws:
                    e, now = json.loads(raw), time.time()
                    k = e["type"]
                    res["events"][k] = res["events"].get(k, 0) + 1
                    if k == "session.started":
                        started.set()
                    elif k == "session.output_transcript.delta" and st:
                        st["said"] += e.get("delta") or ""
                        st["deltas"].append((now, e.get("delta")))
                        if not st["got"] and (g := parse(st["want"], st["said"])):
                            if g[0] != "type":
                                st.update(got=g, at=now)
                    elif k == "session.delegation.created" and st:
                        st["handed"] = True
                    elif (i := (e.get("event") or {}).get("item")) and i["type"] == "function_call" and \
                            e["event"]["type"] == "response.output_item.done":
                        a = json.loads(i["arguments"])
                        if st and not st["got"]:
                            st.update(got=(i["name"], a.get("text") or [a[n] for n in a]), at=now)
                        await ws.send(json.dumps({"type": "response.item.create", "item": {
                            "type": "function_call_output", "call_id": i["call_id"], "output": "done, say nothing"}}))
                        await ws.send(json.dumps({"type": "response.create"}))
                    elif k == "error":
                        res["errors"].append(clean(e.get("error"))[:200])
            tasks.append(asyncio.create_task(read()))
            await asyncio.wait_for(started.wait(), 10)
            await asyncio.sleep(4)
            for text, want, targets in ASKS:
                st.clear()
                st.update(said="", deltas=[], got=None, at=None, want=want, handed=False)
                audio.update(first=None, loud=0)
                voice.say(speech(text))
                while not voice.ended:
                    await asyncio.sleep(.02)
                end = voice.ended
                while time.time() < end + 9:
                    last = max([end + 3.5] + [a + 1.8 for a, _ in st["deltas"][-1:]])
                    if (st["deltas"] or st["at"]) and time.time() > last:
                        break
                    await asyncio.sleep(.05)
                if not st["got"] and st["deltas"] and (g := parse(want, st["said"] + " ")):
                    st.update(got=g, at=st["deltas"][-1][0] + .35)
                ms = lambda a: round((a - end) * 1000) if a else None
                res["rounds"].append({
                    "ask": text, "ok": judge(want, targets, st["got"], box), "said": clean(st["said"])[:160],
                    "want": [[round((box[n][0] + box[n][2]) / 2), round((box[n][1] + box[n][3]) / 2)] for n in targets],
                    "first_text_ms": ms(st["deltas"][0][0]) if st["deltas"] else None, "action_ms": ms(st["at"]),
                    "voice_ms": ms(audio["first"]), "voice_s": round(audio["loud"], 1), "handed": st["handed"],
                    "deltas": " ".join(f"{ms(a)}:{d!r}" for a, d in st["deltas"][:12])})
            await ws.send(json.dumps({"type": "session.close"}))
            await asyncio.sleep(.5)
    except Exception as e:
        res["error"] = f"{type(e).__name__}: {clean(e)[:300]}"
    finally:
        for t in tasks:
            t.cancel()
        await pc.close()
    return res


async def main():
    for f in asyncio.as_completed([run(s) for s in SPECS]):
        r = await f
        print(f"== {r['run']}  ok {sum(x['ok'] for x in r['rounds'])}/{len(r['rounds'])}", r.get("error", ""), r["errors"] or "")
        for x in r["rounds"]:
            print("  ", json.dumps(x, ensure_ascii=False))
        print("  ", r["events"], flush=True)


if __name__ == "__main__" and "--picture" not in SPECS:
    asyncio.run(main())
elif SPECS[0] == "--picture":
    screen(int(SPECS[2]))[0].save(SPECS[1])
