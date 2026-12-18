#!/usr/bin/env python3
"""Run real GPT-Live trials through Model Click Lab in headless Chromium.

Uses the current Codex login (short billed sessions), the lab's own generated
button board and silent audio. Start from the repository root:
  research/.venv/bin/python qa/click_lab_live_trial.py [MODEL] [WIDTHxHEIGHT ...]
"""
import asyncio, json, os, subprocess, sys, tempfile, time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "qa/click_bench/lab"))
import benchmark as b  # noqa: E402

os.environ.setdefault("WOI_CHROMIUM", "/home/a/.local/archpkg/pacman/usr/bin/chromium")
FLUTTER = os.environ.get("FLUTTER", "/home/a/.local/flutter/bin/flutter")


async def evaluate(page, text):
    reply = await page.cdp.command("Runtime.evaluate", {
        "expression": text, "awaitPromise": True, "returnByValue": True, "userGesture": True})
    reply = reply.get("result", reply)
    if "exceptionDetails" in reply:
        raise RuntimeError(json.dumps(reply["exceptionDetails"])[:500])
    return (reply.get("result", reply) if "value" not in reply else reply).get("value")


async def trial(url, model, size, folder, seed):
    result = None
    try:
        async with b.Browser(folder / f"{seed}") as page:
            result = await run(page, url, model, size, seed)
    except OSError:  # Chromium may still be writing its profile at cleanup.
        if result is None:
            raise
    return result


async def run(page, url, model, size, seed):
    await page.cdp.command("Page.navigate", {"url": url})
    ready = "!!window.ClickLab&&ClickLab.getState().models.length>0&&!ClickLab.getState().loadingModels"
    for _ in range(150):
        if await evaluate(page, ready):
            break
        await asyncio.sleep(0.2)
    width, height = size.split("x")
    return await evaluate(page, f"""(async()=>{{
      ClickLab.setLayout({{seed:{seed},width:{width},height:{height}}});ClickLab.selectModel({json.dumps(model)});
      const a=ClickLab.getLayout().targets,t=a[{seed}%a.length];
      const r=await ClickLab.runTrial({{instruction:`Click the ${{t.label}} button.`,expectedTargetId:t.id}});
      const p=r.response||{{}};
      return {{size:{json.dumps(size)},outcome:r.outcome,hit:r.hit,error_code:r.error_code,error:r.error,
        button:{{x:t.x,y:t.y,w:t.w,h:t.h}},answer:p.raw_output,point:[p.x,p.y],input_mode:p.input_mode,
        image_input:p.image_input,image_input_error:p.image_input_error,video:p.video,usage:p.usage,
        setup_ms:Math.round(r.live_setup_ms),answer_ms:p.latency_ms,asked_twice:p.asked_twice,
        status:document.getElementById('status')?.textContent}};}})()""")


async def main():
    args = sys.argv[1:]
    model = next((a for a in args if "x" not in a), "gpt-live-1.2")
    first = int(os.environ.get("SEED", 7))  # another board and button per trial
    sizes = [a for a in args if "x" in a] or ["1280x480", "1920x1080"]
    with tempfile.TemporaryDirectory(prefix="woi-lab-trial-") as tmp:
        url = Path(tmp) / "url"
        host = subprocess.Popen(
            [FLUTTER, "test", "--no-pub", "tool/click_lab_host_test.dart"], cwd=ROOT / "app",
            env={**os.environ, "WOI_LAB_URL_FILE": str(url)}, stdout=(Path(tmp) / "host.log").open("w"),
            stderr=subprocess.STDOUT)
        try:
            for _ in range(200):
                if url.exists() and url.read_text():
                    break
                if host.poll() is not None:
                    raise SystemExit((Path(tmp) / "host.log").read_text()[-2000:])
                await asyncio.sleep(0.2)
            address = url.read_text()
            results = await asyncio.gather(
                *(trial(address, model, s, Path(tmp), first + i) for i, s in enumerate(sizes)), return_exceptions=True)
            for result in results:
                print(json.dumps(result, indent=1, default=repr))
        finally:
            url.unlink(missing_ok=True)
            try:
                host.wait(15)
            except subprocess.TimeoutExpired:
                host.terminate()


asyncio.run(main())
