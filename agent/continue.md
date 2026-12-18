# WOI continuation: GPT-Live 1.2 in Model Click Lab (2026-12-18)

Previous state: `agent/archive/continue-model-checks-20261218.md`.

## Done
- Model Click Lab can test `gpt-live-1.2` (`app/lib/core/lab/model_click_lab_live.dart`, page code in
  `app/assets/model_click_lab/app.js`). The page opens a WebRTC call with silent audio, offers the screenshot
  as an image, and if that is rejected sends the same pixels as an unchanging H.264 video.
- Each result records image or still video, the image error, frames sent and the encoded size.
- `gpt-live-1.2` is listed in the lab only. `kVoiceModels` is unchanged, so no voice setting moves to it.

## Observed with the Codex login (2026-12-18)
- Image: rejected, "Missing required parameter: 'content[0].text'".
- Still video: sent at full size (1280x480, 1920x1080, 2560x1440), but the model says "No picture" every time.
- This login starts a session for any live model name, so it cannot confirm that 1.2 itself answers.
- The public endpoint `/v1/live/sessions` refuses this login (403). It needs an API key. That path is only
  tested against a fake server.
- Repeat: `qa/click_lab_live_trial.py` (lab in headless Chromium), `qa/live_image_probe.py` (protocol only).

## Validation
- Analyzer clean; 31 lab tests pass (8 new), 16 s. Three live trials, 0 clicks produced (no picture seen).
- Full suite not rerun. No APK build and no phone test.

## Outstanding
- Run a 1.2 trial with an API key entered in the lab; that is the first real vision result.
- Fix the 7 failing tests listed in the previous state. main is not pushed and no APK is published.
- Not merged, superseded by newer code in main: woi-audio-ui-checkpoint-20261107,
  woi-click-accuracy-lab-20261107, woi-click-lab-speed-tiers-20261107.
- `../woi-live` is the worktree of the running desktop app (`qa/live_restart.sh`); keep it.
