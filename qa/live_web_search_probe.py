"""Web search by the live session's text model: hosted tool, or a function Woi answers with its own search?

Generated speech only; prints no keys or ids. Billed, under a minute.
Usage: live_web_search_probe.py [MODEL [EFFORT]]
"""
import asyncio, json, pathlib, subprocess, sys, time
import httpx, websockets
from aiortc import RTCPeerConnection, RTCSessionDescription

ROOT = pathlib.Path(__file__).resolve().parent.parent
MODEL, EFFORT = (sys.argv[1:] + ["gpt-6.1-terra", "none"][len(sys.argv) - 1:])[:2]
sys.argv = sys.argv[:1]
p = {"__file__": __file__, "__name__": "probe"}
exec(compile((ROOT / "qa/live_reply_latency.py").read_text().replace("asyncio.run(bench())", ""), "rl", "exec"), p)
clean, auth, Voice = p["clean"], p["auth"], p["Voice"]
FUNCTION = {"type": "function", "name": "web_search", "description": "Search the web for current facts.",
            "parameters": {"type": "object", "properties": {"query": {"type": "string"}},
                           "required": ["query"], "additionalProperties": False}}
TOOLS = {"hosted": {"type": "web_search"}, "function": FUNCTION}


def speech():
    f = pathlib.Path("/tmp/woi-questions/search.wav")
    f.parent.mkdir(exist_ok=True)
    if not f.exists():
        subprocess.run(["espeak-ng", "-v", "en-us", "-s", "150", "-w", str(f),
                        "Search the web. What is the latest stable version of Flutter?"], check=True)
    return subprocess.run(["ffmpeg", "-v", "error", "-i", str(f), "-af", "areverse,silenceremove=1:0:-45dB,areverse",
                           "-ac", "1", "-ar", "48000", "-f", "s16le", "-"], check=True, capture_output=True).stdout


async def live(mode):
    url, h = auth("key")
    res, pc, voice, tasks = {"steps": [], "errors": []}, RTCPeerConnection(), Voice(), []
    mark = lambda what: res["steps"].append(
        [round((time.time() - voice.ended) * 1000) if voice.ended else None, what])
    try:
        pc.addTrack(voice)
        pc.createDataChannel("oai-events")

        @pc.on("track")
        def on_track(track):
            async def drain():
                while True:
                    await track.recv()
            tasks.append(asyncio.create_task(drain()))
        await pc.setLocalDescription(await pc.createOffer())
        session = {"model": "gpt-live-1.2", "speech_eagerness": "high",
                   "instructions": "Delegate web questions at once, then tell the answer in one short sentence.",
                   "delegation": {"type": "responses", "responses": {
                       "model": MODEL, "service_tier": "priority", "reasoning": {"effort": EFFORT},
                       "instructions": "Search the web for current facts. Answer in one sentence.",
                       "tools": [TOOLS[mode]]}}}
        async with httpx.AsyncClient(timeout=40) as c:
            r = await c.post(url, headers=h, json={
                "transport": {"type": "webrtc", "sdp": pc.localDescription.sdp}, "session": session})
            if r.status_code not in (200, 201):
                return {"error": clean(r.text)}
            out = r.json()
            await pc.setRemoteDescription(RTCSessionDescription(out["transport"]["sdp"], "answer"))
            async with websockets.connect(f"wss://api.openai.com/v1/live/sessions/{out['session']['id']}/attach",
                                          additional_headers=h, max_size=None) as ws:
                started, said = asyncio.Event(), [""]

                async def read():
                    async for raw in ws:
                        e = json.loads(raw)
                        k, inner = e["type"], e.get("event") or {}
                        name = inner.get("type") or ""
                        if k == "session.started":
                            started.set()
                        elif k == "session.output_transcript.delta":
                            if not said[0]:
                                mark("first spoken words")
                            said[0] += e.get("delta") or ""
                        elif k == "session.delegation.created":
                            mark("handed over")
                        elif k == "error":
                            res["errors"].append(clean(e.get("error"))[:400])
                        elif "web_search_call" in name:
                            mark(name)
                        elif name == "response.output_item.done":
                            item = inner["item"]
                            mark(f"item {item['type']}")
                            if item["type"] == "web_search_call":
                                res["call"] = {x: item.get(x) for x in ("type", "status", "action")}
                            elif item["type"] == "message":
                                res["answer"] = [{"text": x.get("text"), "annotations": x.get("annotations")}
                                                 for x in item["content"]]
                            elif item["type"] == "function_call":
                                body = {"model": MODEL, "input": json.loads(item["arguments"])["query"],
                                        "service_tier": "priority", "reasoning": {"effort": EFFORT}, "store": False,
                                        "tools": [{"type": "web_search"}], "tool_choice": "required"}
                                s = (await c.post("https://api.openai.com/v1/responses", headers=h, json=body)).json()
                                text = " ".join(x.get("text", "") for o in s.get("output", [])
                                                if o["type"] == "message" for x in o["content"])
                                mark("own search done")
                                await ws.send(json.dumps({"type": "response.item.create", "item": {
                                    "type": "function_call_output", "call_id": item["call_id"],
                                    "output": text or clean(s.get("error"))}}))
                                await ws.send(json.dumps({"type": "response.create"}))
                        elif name == "response.completed":
                            res["usage"] = (inner.get("response") or {}).get("usage")
                tasks.append(asyncio.create_task(read()))
                await asyncio.wait_for(started.wait(), 10)
                await asyncio.sleep(2)
                voice.say(speech())
                end = time.time() + 28
                while time.time() < end and not ("answer" in res and said[0] and time.time() > voice.ended + 8):
                    await asyncio.sleep(.1)
                await asyncio.sleep(3)
                res["said"] = clean(said[0])
                await ws.send(json.dumps({"type": "session.close"}))
                await asyncio.sleep(.5)
    finally:
        for t in tasks:
            t.cancel()
        await pc.close()
    return res


async def main():
    speech()
    async def one(m):
        try:
            return m, await asyncio.wait_for(live(m), 60)
        except Exception as e:
            return m, {"error": f"{type(e).__name__}: {clean(e)}"}
    for f in asyncio.as_completed([one(m) for m in TOOLS]):
        m, r = await f
        print(f"== {m}\n{json.dumps(r, indent=1, ensure_ascii=False)[:6000]}", flush=True)


asyncio.run(main())
