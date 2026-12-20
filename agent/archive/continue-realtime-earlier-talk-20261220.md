# WOI continuation: 0.22.19, gpt-realtime keeps earlier talk (2026-12-20)

Previous state: `agent/archive/continue-summary-on-connect-20261220.md` (0.22.18: missed text is summarized after connecting).
Built source revision of the APK and the Linux app: ed3116f.

## Done (gpt-realtime only; GPT-Live opens a new call with both texts and was not affected)
- Reconnect (dropped socket, 60-minute limit): the recent conversation from before the session was dropped, only the summary
  survived. The backend now asks the app for the current summary and recent text (`SessionConfig.currentContext`) and
  restores from those; without the callback it keeps the earlier lines itself (`_earlier`).
- In-place compaction: the first item (summary and earlier conversation) was replaced by the new summary alone. Earlier
  lines the summary does not cover now stay. 0.22.18 had made this loss more likely, as it can compact right after connecting.

## Observed
- Three new tests in `test/realtime_ws_backend_test.dart`; all three fail on the old backend code.
- Full Dart suite, 4 shards, 357 s, CPU average 93 %, least free RAM 21 GB: 1720 passed, 16 skipped, none failed. Analyze
  clean. No Kotlin changes; Kotlin tests not repeated.
- Builds: Linux 67 s, APK 130 s (103.0 MB). Secret scan: only the known public hits.
- Linux app installed and restarted on the desktop. APK (versionCode 2042) not tried on a phone.
- No run of this change against the real gpt-realtime server: checked with simulated sessions only.
- Quality score: 8/10. Covered by tests; not seen against the real server, no phone.

## Outstanding
- Until the summary is written (some seconds), a session opened after an app start or lost connection, or woken early,
  works with the limited recent text.
- Reconnects the voice backends do by themselves do not start a compaction; gpt-realtime now restores the current
  summary and recent text there, within the recent-text limits (20000 characters for gpt-realtime, 60000 for GPT-Live).
- The newest turns stay out of a summary; if they alone are longer than these limits, the rest of them is left out.
- After a compaction the model inside a GPT-Live session keeps the memory the call was opened with until the call is
  switched, and the switch waits for 1.5 s of quiet. In a busy talk that can take long; nothing said in the call is lost.
- Each new call, and each request to the text model, can carry up to about 15000 tokens of recent text.
- Waiting for the user: wake phrase in standby, phone test, GitHub release.
- Not tested: a real phone; upload time of image generation and through a proxy (not measured by the app).
- A debug bundle started by hand on Xvfb uses the real microphone and login. Start test instances only through
  `qa/live_command_latency.sh` or with `qa/private_pw.sh`.
- No known failing tests: a failure in the full suite is new. No GitHub release.
- Do not run a build and the full tests together.
- Live trials use the user's quota or key: keep them few.
- `../woi-live` is the worktree for Linux builds and `qa/live_restart.sh`; keep it. `../woi-pointer` is merged.
  `claude-opus-5-5/live-still-video-wip` stays unmerged on purpose.
