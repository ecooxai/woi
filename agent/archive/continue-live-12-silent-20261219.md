# WOI continuation: faster, silent control with GPT-Live 1.2 (2026-12-19)

Previous state: `agent/archive/continue-live-12-app-20261219.md`.

## Done
- 1.2 pointer and keyboard requests: the tool calls come first, all known steps in one reply (up to five), then
  silence. Remarks before a click are muted. A failure, a question or an answer the user asked for is still spoken.
- The in-session model runs with low reasoning. The screenshot-delay setting does not apply to 1.2.
- `type_text` pastes text over 200 characters through the clipboard on Linux (`app/lib/tools/long_text_paste.dart`).
- After a batch of pointer/keyboard calls the app waits 1 s (`DelegationExecutor.lookAfterInput`), takes one
  screenshot and sends it to the model with the results. The calls themselves do not wait. If the picture fails,
  the click still counts. Stop ends the wait. Only for the 1.2 session (`directControl`).
- Settings > Voice & audio > Reply delay, default 0. A saved value of exactly 2000 ms (the old default) moves to 0
  once (`replyDelayDefault`). GPT-Live decides the end of a turn on its server; the app sends no silence wait there.
- All finished branches are on main. `claude-opus-5-5/live-still-video-wip` is left out on purpose, see below.

## Small still video: tried, not used
One frame as H.264 at 320x180, 480x270 and 640x360 (1-30 fps): accepted and received by the service, but GPT-Live
said every time that it sees no video. Same at the larger sizes tried before. VP8 is refused. So on a Codex login the
screenshot goes to the session's Responses model as an image, which works.

## Observed
- Live service, tool calls recorded and not performed, 5 of 5 cases pass (one run each with the final code):
  spoken click: tool call 1.1 s after the delegation; typed click 2.7 s; typed click + text + enter 3.8 s in one
  reply. Finished (with the picture and final check) after 3.4, 5.4 and 7.0 s.
- gpt-realtime-2.1, speech end to first sound: 0.2 s with delay 0, 0.9 s with 200 ms, about 2.4 s with 2000 ms.
- Full suite in two halves: 209 s and 166 s, CPU average 80 % and maximum 100 %, at least 24.7 GB RAM free.
  8 failures, all also on main: edit_cancellation (3), voice_control (2), home_layout (2), context_document (1).

## Outstanding
- Not tested: 1.2 clicking by voice on the real desktop or a phone; the APK on a phone.
- With reply delay 0 a pause in the middle of a sentence can end the turn (realtime models).
- Every after-action picture is also added to the chat.
- The 8 failing tests. No GitHub release for 0.22.4.
- `../woi-live` is the worktree used by `qa/live_restart.sh`; keep it.
