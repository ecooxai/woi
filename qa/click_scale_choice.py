"""Which way of giving a click point survives screenshots and smaller video frames in one context?

The text model gets a 1280x800 screenshot with an earlier click, then video frames of the changed
screen (1152x720 or 576x360) and, in every other trial, a new screenshot too; it is asked for a button.
  width : x/y in pixels plus image_width (pixels of which image)
  mille : x/y in thousandths of the image, the same for every size
Prints how many clicks land on the button. Text model only, API key, about a minute.
Usage: click_scale_choice.py [trials per variant]
"""
import asyncio, base64, io, json, os, random, sys
import httpx
from PIL import Image, ImageDraw, ImageFont

KEY = json.load(open(os.path.expanduser("~/.local/share/woi/settings.json")))["apiKey"].strip()
N = int(sys.argv[1]) if len(sys.argv) > 1 else 20
W, H = 1280, 800
LABELS = ["Save", "Open", "Send", "Print", "Close", "Help", "Next", "Back", "Undo", "Share"]
FONT = ImageFont.load_default(18)
COMMON = ("The session is a voice assistant that controls the user's computer. Do what the user asks for at once with "
          "the tools. Video frames of the screen may also arrive, often smaller than the screenshots. ")
VARIANTS = {
    "width": (COMMON + "Read points from the newest screenshot where you can, and give image_width with every point: the "
              "width in pixels of the very image you read it from.",
              "in pixels of the image", {"image_width": {"type": "integer", "description":
              "Width in pixels of the image (screenshot or video frame) the point was read from"}}),
    "mille": (COMMON + "Points are never pixels: x and y are thousandths of the image, 0 to 1000 from its left to its "
              "right edge and from its top to its bottom edge, the same for an image of any size.",
              "in thousandths of the image (0 to 1000), not pixels", {}),
}


def screen(rng):
    img, at = Image.new("RGB", (W, H), rng.choice(["white", "#dde6f0", "#203040"])), {}
    d = ImageDraw.Draw(img)
    cells = rng.sample([(c, r) for c in range(6) for r in range(8)], len(LABELS))
    for name, (c, r) in zip(LABELS, cells):
        x, y = 110 + c * 205 + rng.randint(-40, 40), 60 + r * 95 + rng.randint(-20, 20)
        d.rectangle((x - 36, y - 14, x + 36, y + 14), fill="#e8e8e8", outline="#606060")
        d.text((x, y), name, fill="black", font=FONT, anchor="mm")
        at[name] = (x, y)
    return img, at


def image(img, size=None):
    b = io.BytesIO()
    (img.resize(size) if size else img).save(b, "JPEG", quality=80)
    return {"type": "input_image", "detail": "high", "image_url": "data:image/jpeg;base64," + base64.b64encode(b.getvalue()).decode()}


async def trial(c, sem, variant, seed):
    rng = random.Random(seed)
    (a, at_a), (b, at_b) = screen(rng), screen(rng)
    first, want = rng.sample(LABELS, 2)
    note, unit, extra = VARIANTS[variant]
    x, y = at_a[first]
    old = {"x": x, "y": y, "image_width": W} if variant == "width" else {"x": round(x / W * 1000), "y": round(y / H * 1000)}
    frames = (1152, 720) if seed % 4 < 2 else (576, 360)
    shot = [{"type": "input_text", "text": "Screenshot"}, image(b)] if seed % 2 else []
    user = lambda *parts: {"type": "message", "role": "user", "content": list(parts)}
    tool = {"type": "function", "name": "click_screen", "description": "Click a point on the screen, " + unit + ".",
            "parameters": {"type": "object", "properties": {"x": {"type": "integer", "description": "X " + unit},
                           "y": {"type": "integer", "description": "Y " + unit}, **extra},
                           "required": ["x", "y", *extra]}}
    async with sem:
        r = await c.post("https://api.openai.com/v1/responses", headers={"Authorization": "Bearer " + KEY}, json={
            "model": "gpt-6-luna", "reasoning": {"effort": "low"}, "store": False, "tools": [tool], "tool_choice": "required",
            "instructions": note, "input": [
                user({"type": "input_text", "text": "Screenshot"}, image(a)),
                user({"type": "input_text", "text": f"Click {first}."}),
                {"type": "function_call", "call_id": "c1", "name": "click_screen", "arguments": json.dumps(old)},
                {"type": "function_call_output", "call_id": "c1", "output": '{"ok":true}'},
                user(*shot, {"type": "input_text", "text": "Video frames"}, image(b, frames), image(b, frames)),
                user({"type": "input_text", "text": f"Click {want}."})]})
    if r.status_code != 200:
        return variant, None, f"HTTP {r.status_code} {r.json().get('error', {}).get('code')}"
    call = next((o for o in r.json()["output"] if o["type"] == "function_call"), None)
    if not call:
        return variant, False, "no call"
    g = json.loads(call["arguments"])
    sx, sy = (W / g["image_width"],) * 2 if variant == "width" else (W / 1000, H / 1000)
    px, py = g["x"] * sx, g["y"] * sy
    tx, ty = at_b[want]
    hit = abs(px - tx) <= 36 and abs(py - ty) <= 14
    return variant, hit, f"off {px - tx:+.0f},{py - ty:+.0f} frames {frames[0]} screenshot {bool(shot)} gave {g}"


async def main():
    sem = asyncio.Semaphore(8)
    async with httpx.AsyncClient(timeout=50) as c:
        res = await asyncio.gather(*(trial(c, sem, v, s) for s in range(N) for v in VARIANTS))
    for v in VARIANTS:
        mine = [r for r in res if r[0] == v]
        print(f"{v}: {sum(r[1] is True for r in mine)}/{sum(r[1] is not None for r in mine)} on the button")
        for r in mine:
            if not r[1]:
                print("   ", r[2])

asyncio.run(main())
