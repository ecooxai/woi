# WOI continuation: 0.22.9, GPT-Live 1.2 sees the desktop as video (2026-12-19)

Previous state: `agent/archive/continue-wake-and-times-20261219.md`. Built source revision: 6c86698.

## Done
- GPT-Live 1.2 on Linux X11 with a saved API key: the session is billed to the key and gets the desktop as live video
  (720p, 8 fps, at most 500 kbit/s). Setting "live screen video" (`live_screen_video`), on by default. A refused key
  falls back to the ChatGPT login without video. Android, Wayland and the login keep screenshots.
- Such a session speaks with the Direct voice (`voice`): the key gets HTTP 403 for the ChatGPT voices.
- The text model inside a GPT-Live session is the user's `delegateModel` (gpt-6-luna). gpt-6-astra is no longer used.
- Every click, move, drag and scroll point names the width of the image it was read from (`image_width`) and is scaled
  to the screenshot. "Centre" in screenshot pixels under a video width is taken as the centre.
- A request that GPT-Live delegates twice clicks once. The newest request is acted on, not an interrupted question.
- Speech eagerness was already "high" for a reply delay of 0 ms; the server confirms it.

## Observed
- Sight test, card with a number: API key 5 of 6 readings right at 720p, 6 and 8 fps; ChatGPT login 0 of 6.
  Small text (18 px on a 1080p screen) 0 of 4: not readable.
- End of speech to first sound, median of 5, in ms (`qa/live_reply_latency.py`): Direct login 739, Direct key 810 and
  1137; GPT-Live key 1042 and 1162, with video 1340 and 1377; GPT-Live login 1580 and 1620.
- The app on a nested display, 6c86698, two runs of 4 clicks and 4 questions: 8 of 8 clicks on the spot, once each;
  8 of 8 answers voiced 1143-1414 ms after speech. Clicks done 2.1-3.4 s after speech, one 7.3 s (GPT-Live delegated
  late). "Got it." is still said before some clicks.
- The same trial with e04a6da: 7 clicks, one at 711,444 instead of 640,400; one request got an answer, no click.
- `qa/click_scale_choice.py`: pixels plus image_width 24 of 24 on the button, thousandths of the image 12 of 24.
- App in the trial: CPU average 53-59 % of one core, peak 157 %; RAM peak 385 MB. Video starts at 576x360 and reaches
  1152x720 within about 40 s.
- Analyze clean. Full Dart suite at 6c86698 in 4 shards: 317 s (over five minutes, machine shared), CPU average 88 %,
  least free RAM 18 GB; 1653 passed, 16 skipped, 9 failed: the 8 known ones and an Agents panel test that allowed only
  400 ms for real disk reads. Its limit was raised; the file then passed (12 tests).
- All 50 Kotlin tests pass; `--rerun` is needed, or Gradle reports old results as a success.
- Linux build 138 s. APK build 322 s (machine shared), CPU average 49 %, least free RAM 20 GB; 0.22.9 (2032), signature
  checked. Secret scan: only the known strings in libffmpeg and the bundled codex, identical to 0.22.8.

## Outstanding
- The user's app is in Direct mode: the video is used only after switching to GPT-Live. The setting was not changed.
- Not tested: the user's real desktop and microphone with video, a real phone, history renewal live at 100 items.
- Under Responses delegation up to eight sampled frames go to the text model; there is no switch for it.
- The user's standby of 15 s makes most GPT-Live turns wake a sleeping call first (about 2 s to connect).
- Idea: Woi acting on the transcript itself for simple clicks. The Android launcher icon is still Flutter's default.
- The 8 failing tests: edit_cancellation 3, home_layout 2, note_control 2, context_document 1. No GitHub release.
- Do not run a build and the full tests together. After stopping a Linux build, check that its ninja is gone.
- Live trials use the user's quota or key: keep them few. The QA scripts with pictures need Pillow on PYTHONPATH.
- `../woi-live` is the worktree for Linux builds and `qa/live_restart.sh`; keep it.
  `claude-opus-5-5/live-still-video-wip` stays unmerged on purpose.
