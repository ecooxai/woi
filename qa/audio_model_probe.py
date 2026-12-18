"""Ask OpenAI which audio models a Codex login can open (no microphone, no audio kept).

Opens one short session per model id and closes it at session start.
Prints status only: never tokens, call ids or account details.
"""
import asyncio, json, pathlib, re, sys
import httpx, websockets
from aiortc import RTCPeerConnection, RTCSessionDescription

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC = (ROOT / "app/lib/core/auth/auth.dart").read_text()
VERSION = re.search(r"kCodexVersion = '([^']+)'", SRC)[1]
ORIGIN = re.search(r"kCodexOriginator = '([^']+)'", SRC)[1]
CALLS = "https://chatgpt.com/backend-api/codex/realtime/calls?intent=quicksilver&architecture=avas"


def headers():
    t = json.loads((pathlib.Path.home() / ".codex/auth.json").read_text())["tokens"]
    return {"Authorization": "Bearer " + t["access_token"], "chatgpt-account-id": t.get("account_id") or "",
            "originator": ORIGIN, "version": VERSION, "User-Agent": f"{ORIGIN}/{VERSION}"}


def clean(s):
    s = re.sub(r"eyJ[\w-]+\.[\w-]+\.[\w-]+", "<jwt>", str(s))
    return re.sub(r"\b(sk|org|user|rtc|call|sess|req)[-_][\w-]{8,}", r"\1-<id>", s)[:260]


def shape(v, key=""):
    """Event content without ids, instructions or media."""
    if isinstance(v, dict):
        return {k: shape(x, k) for k, x in v.items() if k not in ("instructions", "audio", "delta")}
    if isinstance(v, list):
        return [shape(x) for x in v][:4]
    return "<id>" if key.endswith("id") else clean(v) if isinstance(v, str) else v


async def speak(ws):
    """Request one short reply, then report the event types, models and errors."""
    await ws.send(json.dumps({"type": "session.context.append", "channel": "speakable",
                              "content": [{"type": "input_text", "text": "Say only: ready."}]}))
    seen, notes = {}, []
    try:
        async with asyncio.timeout(12):
            async for raw in ws:
                e = json.loads(raw)
                seen[e.get("type")] = seen.get(e.get("type"), 0) + 1
                if "model" in raw or e.get("type") in ("error", "session.started"):
                    notes.append(json.dumps(shape(e))[:700])
    except TimeoutError:
        pass
    return f"{seen} closed={ws.close_code} {notes[:3]}"


async def first_event(ws, want):
    async with asyncio.timeout(15):
        async for raw in ws:
            e = json.loads(raw)
            if e.get("type") in want or e.get("type") == "error":
                s = e.get("session") or {}
                return f"{e['type']} model={s.get('model')} {clean(e.get('error') or '')}"
    return "closed without session event"


async def live(model):
    h = headers() | {"openai-alpha": "quicksilver=v2"}
    pc = RTCPeerConnection()
    try:
        pc.addTransceiver("audio", direction="sendrecv")
        pc.createDataChannel("oai-events")
        await pc.setLocalDescription(await pc.createOffer())
        body = {"sdp": pc.localDescription.sdp, "session": {"model": model, "instructions": "Stay silent.",
                "audio": {"output": {"voice": "himari"}}, "delegation": {"type": "client"}}}
        async with httpx.AsyncClient(timeout=20) as c:
            r = await c.post(CALLS, headers=h, json=body)
        if r.status_code not in (200, 201):
            return f"HTTP {r.status_code} {clean(r.text)}"
        await pc.setRemoteDescription(RTCSessionDescription(r.text, "answer"))
        cid = r.headers["location"].rstrip("/").split("/")[-1]
        async with websockets.connect(f"wss://api.openai.com/v1/live/{cid}", additional_headers=h) as ws:
            return f"HTTP {r.status_code}; " + await speak(ws)
    finally:
        await pc.close()


async def realtime(model):
    async with websockets.connect(f"wss://api.openai.com/v1/realtime?model={model}", additional_headers=headers()) as ws:
        return await first_event(ws, {"session.created"})


async def main():
    gate = asyncio.Semaphore(4)

    async def one(m):
        try:
            async with gate:
                out = await (live if "live" in m else realtime)(m)
        except Exception as e:
            out = f"{type(e).__name__}: {clean(e)}"
        print(f"{m:26} {out}", flush=True)

    await asyncio.gather(*map(one, sys.argv[1:]))

asyncio.run(main())
