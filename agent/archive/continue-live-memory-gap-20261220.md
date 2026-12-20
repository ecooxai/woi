# WOI continuation: 0.22.16, no memory gap below a higher compaction limit (2026-12-20)

Previous state: `agent/archive/continue-recent-conversation-20261220.md` (0.22.15: recent conversation after standby).
Built source revision of the APK and the Linux app: a00cd11.

## Done
- A new GPT-Live call got at most 20000 characters of the text that is not summarized yet, but with a compaction limit
  of 14000 tokens about 29000 characters can gather first. What lay between was in neither place and forgotten after
  each standby. GPT-Live now gets up to 60000 (`kLiveRecentTextChars`), and so does its text model.
- `THRESHOLD=` in `qa/live_command_latency.sh` sets the compaction limit of a test instance.

## Observed
- Live, ChatGPT login, gpt-6.1-terra without reasoning, made-up conversation, fact in its first turn, temporary builds
  that held back the compaction until the first spoken request:
  - 24000 characters, limit 14000, one run each: old limit "I don't see a blue box", new limit right. First voice
    2051 ms (old) and 2042 ms (new) after the speech.
  - About 55000 characters: accepted by the server; the compaction ran during the first request and was done before the
    question; four of four answers right. The call was not switched while the talk went on.
  - 57000 characters plus the speaker labels went over 60000: the fact was cut off and the answers were wrong, as expected.
- Live, API key login, released build, 28000 characters, limit 16000, two sessions: three of three answers right, first voice
  1.2 to 1.3 s after the speech; three of three clicks hit their target, 2.5 to 3.2 s after the speech. In one session the
  voice model said "Seventeen apples." after the click, before the question. Such a turn after a click is muted and not
  saved (seen in the log of the second session; the first log was deleted before this was checked).
- Not tried live: a user speaking in the very seconds the summary is written.
- Full Dart suite, 4 shards, 416 s, CPU average 93 %, least free RAM 21 GB: 1710 passed, 16 skipped, none failed. Over five
  minutes because the machine was full; nothing hung. Analyze clean. No Kotlin changes; Kotlin tests not repeated.
- Builds: Linux 71 s, APK 219 s (103.0 MB, versionCode 2039; 119 s last time, cause not looked into). Secret scan: only the
  known public hits.
- Linux app installed and restarted on the desktop. APK not tried on a phone.
- Quality score: 8/10. The gap is reproduced and closed; few live runs, no phone.

## Outstanding
- gpt-realtime still gets 20000 characters at most (its instructions are limited to 16384 tokens); with a compaction limit
  well above 10000 it can still forget what lies between. GPT-Live has the same gap only beyond 60000 characters.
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
