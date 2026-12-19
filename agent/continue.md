# WOI continuation: 0.22.8, faster wake and exact message times (2026-12-19)

Previous state: `agent/archive/continue-faster-live-actions-20261219.md`. Built source revision: da1a1e3.

## Done
- Clicking a user or AI message shows "Started 2026-12-19 09:02:05"; clicking again goes back to the short time. An
  open tool card shows its start and finish with seconds ("not yet" while running, "not recorded" for old ones).
- A message that woke the call starts at the wake, not when the call had caught up.
- Recorded speech is sent about 1.7 times as fast at the same pitch after a wake: cherry-pick of ad89737 from
  `claude-opus-5-5/live-fast-catchup-20261219` (another session, worktree `../woi-catchup`).
- Both hosts of a GPT-Live call are connected to while the offer is made (`core/net/early_connection.dart`).
- The log shows `t=` for the wake and for the moment the call has caught up.

## Observed
- Why replies feel late: the app does not wait for the transcript (`held=false`). The user's standby setting is 15 s
  (default 60), so most turns wake a sleeping call: about 3.1 s to connect plus 1.7-14.3 s to catch up in the log of
  0.22.7. In a connected call GPT-Live itself starts about 1.7 s after the last sound. The setting was not changed.
- `qa/live_wake_replay.sh`, live service, nested display, noise 0.004 rms. One 0.22.7 run, two 0.22.8 runs, in ms:

  | | 0.22.7 | 0.22.8 |
  |---|---|---|
  | first reply after a wake | 5209 | 4067, 3934 |
  | caught up | 2079 | 1439, 1413 |
  | second reply, connected | 1396 | 1804, 1394 |

  App in the trial: CPU average 34 %, peak 161 %; RAM 335 MB.
- Control connection without login: 395 ms when opened early, 586 ms otherwise.
- The real Linux build, offline on a nested display: clicks on a user message, an AI message and a tool call show the
  right times.
- Analyze clean. Full Dart suite in 3 shards at b5ccb40: 549 s, CPU 97 % (other programs were busy too), 1642 passed,
  16 skipped, 9 failed: the 8 known ones and a sideband test, fixed in 3b6b195. After that fix 264 connection tests
  passed, after da1a1e3 111. The full suite was not rerun after these two fixes.
- C++ replay tests pass with the address, undefined and thread sanitizers.
- All 50 Kotlin tests pass (151 s): `./gradlew -PwoiTestBuildType=release :app:testArm64ReleaseUnitTest`. Without the
  property the task does not exist, and old result files can look like a pass.
- APK build 189 s at da1a1e3, CPU average 59 %, least free RAM 19.9 GB; version 0.22.8 and signature checked.
- Linux build 166 s. Secret scan: only the known strings in libffmpeg and the bundled codex, identical to 0.22.7; in the APK
  only libffmpeg.
- Installed and restarted on :0. The app is now set to Direct mode (gpt-realtime-2.1), changed in Settings during this
  task: it connected in 0.9 s and took a turn. GPT-Live in 0.22.8 was therefore seen only in the trial, not on :0.
- A reply is held for the transcript only after an interruption, a very short utterance or possible echo; none of the
  23 GPT-Live turns in the 0.22.7 log were.

## Outstanding
- The first reply after a wake still waits for connecting (about 2.3 s) and the catch-up. Raising "standby" in
  Settings avoids most wakes but uses more quota: the user's choice.
- Limit of the quiet rule: during the catch-up, a pause-long stretch softer than 1/16 (24 dB) of the loudest sound so
  far counts as the room and is shortened.
- Ideas for faster clicks: Woi acting on the transcript itself for simple clicks; Luna as the clicking model.
- Not tested: a real microphone in the user's room, a real phone, history renewal live at 100 items.
- The Android launcher icon is still Flutter's default. Android below 10 has no wake replay.
- The 8 failing tests: edit_cancellation 3, home_layout 2, note_control 2, context_document 1. No GitHub release.
- Dart's WebSocket asks a custom HttpClient for https with port 0: test early connections through a real WebSocket.
- Do not run a build and the full tests together. After stopping a Linux build, check that its ninja is gone.
- Live trials use the same quota as the app: keep them few.
- `../woi-live` is the worktree used by `qa/live_restart.sh`; keep it.
  `claude-opus-5-5/live-still-video-wip` stays unmerged on purpose.
