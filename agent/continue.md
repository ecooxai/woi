# WOI continuation: 0.22.17, standby summarizes what the next session would miss (2026-12-20)

Previous state: `agent/archive/continue-live-memory-gap-20261220.md` (0.22.16: no memory gap below a higher compaction limit).
Built source revision of the APK and the Linux app: bfcb0cd.

## Done
- A new session starts from the summary and limited recent text: 20000 characters for gpt-realtime, 60000 for GPT-Live.
  With a higher compaction limit more can gather, and that text was forgotten after standby. Going into standby (hands-free
  and push-to-talk) now starts a compaction if, and only if, the next session would miss text
  (`ContextManager.compressBeforeNewSession`). The compaction limit during a talk is unchanged.
- It is not repeated during the retry delay after a failure or while the usage limit is active.

## Observed
- Six new tests (four for the context, two for standby). The two standby tests fail without the call in `_enterStandby`.
- Full Dart suite, 4 shards, 390 s, CPU average 95 %, least free RAM 21 GB: 1716 passed, 16 skipped, none failed. Over five
  minutes because the machine was full; nothing hung. Analyze clean. No Kotlin changes; Kotlin tests not repeated.
- Builds: Linux 64 s, APK 125 s (103.0 MB). Secret scan: only the known public hits.
- Linux app installed and restarted on the desktop, connects without errors. APK (versionCode 2040) not tried on a phone.
- No live run of this change: checked with simulated sessions only.
- Quality score: 8/10. Small change, covered by tests; not seen against the real server, no phone.

## Outstanding
- Not covered: a session that ends without standby (app restart, reconnect after a lost connection), and waking up before the
  summary is written. That new session still gets the limited recent text; the summary follows when it is done.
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
