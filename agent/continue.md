# WOI continuation: 0.22.14, compaction while talking (2026-12-20)

Previous state: `agent/archive/continue-pointer-text-model-20261220.md` (0.22.13: text model for pointer actions,
request times, screenshot quality, faster builds). Built source revision of the APK and the Linux app: 0f37a68.

## Done
- Context compaction threw away a finished summary whenever the user had spoken meanwhile, because the window of five
  kept recordings had moved. After three summaries it reported "conversation kept changing" and waited 10 s. Seen twice
  in 6 h of real use; a later compaction went through each time.
- Now only changes to the summarized messages count. A recording released meanwhile stays in context until the next
  compaction. The log says how many messages changed if a summary has to be repeated.

## Observed
- Full Dart suite, 4 shards, 302 s, CPU average 90 %, least free RAM 21 GB: 1705 passed, 16 skipped, none failed.
  Analyze clean. No Kotlin changes; Kotlin tests not repeated.
- Builds: Linux 61 s, APK 209 s (103.0 MB). Secret scan: only the known public hits.
- Linux app installed and restarted on the desktop: starts and connects. The fix itself is covered by unit tests; no
  real compaction with the new build has been observed yet.
- Memory of 0.22.13 after 6 h of use: own memory including swap 373 MB, 365 MB a quarter of an hour later. No sign of
  a leak in that span; the 30 minute value was about 240 MB.
- Delegated clicks in real use: action done after 2 to 3 s, result after 5 to 8 s, because the text model looks at a
  screenshot afterwards. Not changed.

## Outstanding
- Not tested: a real phone; upload time of image generation and through a proxy (not measured by the app).
- A new call gets at most 4000 characters of recent text (`recentTurns`). A released, not yet summarized recording can
  fall outside that limit if the newer turns are long.
- A debug bundle started by hand on Xvfb uses the real microphone and login. Start test instances only through
  `qa/live_command_latency.sh` or with `qa/private_pw.sh`.
- No known failing tests: a failure in the full suite is new. No GitHub release.
- Do not run a build and the full tests together.
- Live trials use the user's quota or key: keep them few.
- `../woi-live` is the worktree for Linux builds and `qa/live_restart.sh`; keep it. `../woi-pointer` is merged.
  `claude-opus-5-5/live-still-video-wip` stays unmerged on purpose.
