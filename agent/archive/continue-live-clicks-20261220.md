# WOI continuation: 0.22.20, GPT-Live clicks and types by itself (2026-12-20)

Previous state: `agent/archive/continue-realtime-earlier-talk-20261220.md` (0.22.19: gpt-realtime keeps earlier talk).
Built source revision of the APK and the Linux app: 4cb0525.

## Done
- GPT-Live 1.2 has no own tools in the API. With live screen video (API key, Linux) it writes `<click>(x,y)`, also
  double-click, right-click, move, scroll, drag, type and keys, positions 0 to 1000. `SpokenActionParser` reads it from
  the transcript, the app runs it, hides it from the chat and mutes it.
- Preferences, "Clicks and typing with GPT-Live": Text model / GPT-Live first (default) / GPT-Live only. The last one
  takes the pointer and keyboard tools away from the text model.
- Pauses in the middle of a number no longer cut an action off.
- The screen video starts in full size (1152x720 from 2 s on in the test; before, 576x360 at first).
- Shorter action rules: the old ones mixed up labels more often.

## Observed
- In the app, made-up 1280x800 card with 12 px labels, commands by speech synthesis, final action rules:
  1000 kbit/s: GPT-Live 24 of 24 right (the 18 timed ones: median 1.8 s after the end of speech), text model
  (gpt-6.1-terra, no thinking) 24 of 24 (18 timed: 3.4 s). 250 kbit/s: GPT-Live 9 of 12, text model 4 of 6.
- Full Dart suite in 4 shards: 1748 passed, 16 skipped, none failed. One shard crashed at start (parallel runs share
  `build/native_assets`) and was run again alone; start shards some seconds apart and check each exit code.
  243 s and 98 s, CPU average 91 %, least free RAM 19 GB. Analyze clean. No Kotlin changes; Kotlin tests not repeated.
- Builds: Linux 69 s, APK 133 s (103.0 MB, versionCode 2043). Secret scan: only the known public hits.
- Linux app installed and restarted on the desktop. APK not tried on a phone.
- Quality score: 8/10. Right and fast on one made-up screen; no real desktop tried, small icons can go wrong.

## Outstanding
- Below 1 Mbit/s of screen video both ways mix up targets; the bitrate setting says so.
- Until the summary is written (some seconds), a session opened after an app start or lost connection, or woken early,
  works with the limited recent text.
- Reconnects the voice backends do by themselves do not start a compaction; gpt-realtime now restores the current
  summary and recent text there, within the recent-text limits (20000 characters for gpt-realtime, 60000 for GPT-Live).
- The newest turns stay out of a summary; if they alone are longer than these limits, the rest of them is left out.
- After a compaction the model inside a GPT-Live session keeps the memory the call was opened with until the call is
  switched, and the switch waits for 1.5 s of quiet. In a busy talk that can take long; nothing said in the call is lost.
- Each new call, and each request to the text model, can carry up to about 15000 tokens of recent text.
- Clicks: if the screen changes between the frame GPT-Live looked at and the click, nothing checks that. After a key
  refusal in "GPT-Live only", or when screen capture fails, the text model has no pointer tools until a reconnect.
- The context meter is about 100 tokens off with the action rules.
- Waiting for the user: wake phrase in standby, phone test, GitHub release.
- Not tested: a real phone; upload time of image generation and through a proxy (not measured by the app).
- A debug bundle started by hand on Xvfb uses the real microphone and login. Start test instances only through
  `qa/live_command_latency.sh` or with `qa/private_pw.sh`.
- No known failing tests: a failure in the full suite is new. No GitHub release.
- Do not run a build and the full tests together.
- Live trials use the user's quota or key: keep them few.
- `../woi-live` is the worktree for Linux builds and `qa/live_restart.sh`; keep it. `../woi-pointer` is merged.
  `claude-opus-5-5/live-still-video-wip` stays unmerged on purpose.
