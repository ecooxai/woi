# WOI continuation: GPT-Live 1.2 in the app (2026-12-18)

Previous state: `agent/archive/continue-live-12-lab-20261218.md`.

## Done
- `gpt-live-1.2` can be selected in Settings > audio model with the Codex login. The default stays 1.1.
- 1.2 uses `POST chatgpt.com/backend-api/codex/live/sessions` and the `/v1/live/sessions/{id}/attach` sideband
  (`app/lib/core/voice/live_api_protocol.dart`). 1.1 and older keep the previous Codex call.
- Pictures: the session's own Responses model (`kLiveScreenModel`, gpt-6-astra) gets the screenshot as an image,
  picks the pixel and calls the app tools. GPT-Live hears and speaks. Its own video input is blind on a Codex
  login: still video was sent correctly and never seen. The Codex source has no live video code to copy.
- With 1.2, Luna pointer control is off (switch locked, saved choice kept) and `click_screen` uses the live
  session's x/y unchanged: no locator, and a filled-in `position` cannot move it.
- A click without a recent picture takes a screenshot first. A failed input stops later ones.
- Settings are saved through one temporary file per save, which fixes a rename race.
- The Model Click Lab uses the same route.
- Installed for this user with `app/linux/packaging/install_user.sh` (release folder in `~/.local/opt/woi-releases`,
  `~/.local/bin/woi`, menu entry `dev.woi.woi.desktop`, icon). The running app on :0 is that copy.
- Built: Linux release (102 s) and arm64 APK (402 s, both at once, maximum load 9.9). The APK is not tested on a phone.

## Observed
- Real service through the app's backend (`app/tool/live_app_trial_test.dart`, helper `qa/live_rtc_helper.py`,
  synthetic speech, drawn 1280x720 screen, tool calls recorded and not performed): 6 of 6 trials chose a point
  inside the button (3 spoken, 3 typed), at 930,410 or 931,411; the centre is 930,410.
  Tool call about 2-3 s after typed text. An earlier run of the spoken trial also chose 930,410.
- Lab on the Codex login: 9 of 9 after a fix that asks again when the first ask gets no reply.
- Full suite in parts: 181 s, maximum load 13.4, at least 19.4 GB RAM free. 9 failures: 8 already fail on main,
  and the agents panel "Load older" test timed out under load (3 of 3 passes alone).

## Outstanding
- Not tested: a click on the real desktop or a phone by voice with 1.2.
- The 8 failing tests: edit_cancellation (3), voice_control (2), home_layout (2), context_document (1).
- main is not pushed and no APK is published.
- `../woi-live` is the worktree of the running desktop app (`qa/live_restart.sh`); keep it.
