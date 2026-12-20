# WOI continuation: 0.22.18, text a new session misses is summarized (2026-12-20)

Previous state: `agent/archive/continue-standby-summary-20261220.md` (0.22.17: the same for standby only).
Built source revision of the APK and the Linux app: c2fa0a7.

## Done
- A new session starts from the summary and limited recent text: 20000 characters for gpt-realtime, 60000 for GPT-Live.
  With a higher compaction limit more can gather, and that text was forgotten after standby. Going into standby (hands-free
  and push-to-talk) now starts a compaction if, and only if, the next session would miss text
  (`ContextManager.compressMissedText`). The compaction limit during a talk is unchanged.
- New in 0.22.18: the same check runs once a session is connected, for sessions that did not follow a standby (app start,
  lost connection, reconnect). The open session gets the summary the way it does after any compaction.
- It is not repeated during the retry delay after a failure or while the usage limit is active.

## Observed
- Seven new tests in 0.22.17 and 0.22.18 (four for the context, two for standby, one for a reconnect). The standby and
  reconnect tests fail without the calls in `turn_pipeline.dart`.
- Full Dart suite, 4 shards, 301 s, CPU average 91 %, least free RAM 22 GB: 1717 passed, 16 skipped, none failed. Analyze
  clean. No Kotlin changes; Kotlin tests not repeated.
- Builds: Linux 61 s, APK 108 s (103.0 MB). Secret scan: only the known public hits.
- Linux app installed and restarted on the desktop, connects without errors. APK (versionCode 2041) not tried on a phone.
- No live run of this change: checked with simulated sessions only.
- Quality score: 8/10. Small change, covered by tests; not seen against the real server, no phone.

## Outstanding
- Until the summary is written (some seconds), a session opened after an app start or lost connection, or woken early,
  works with the limited recent text.
- Reconnects the voice backends do by themselves do not run the check.
- The newest turns stay out of a summary; if they alone are longer than the limits above, the rest of them is left out.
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
