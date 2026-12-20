# WOI continuation: 0.22.13, text model for pointer actions, faster builds (2026-12-20)

Previous state: `agent/archive/continue-recording-quality-20261220.md`. Built source revision: 1a506d8 (APK) and
8d54c19 (Linux); the app code is the same in both.

## Done
- "Text model for pointer actions", one switch per mode: on for gpt-realtime, off for GPT-Live, which delegates to the
  selected text model itself. Both use the selected model and the user's thinking level; nothing is fixed to
  gpt-6-luna at low effort any more except the old relay (`automaticToolAction`).
- Cause of the wrong gpt-realtime clicks: the model misheard or added guessed labels, and only its own `request` text
  was passed on. The pointer agent now also gets the user's own words (`user_said`).
- Delegated work searches the web itself when web search is on in Settings.
- Messages show model and thinking level from the start of a call, and in the details the time to send the request
  with its image, to the first reply and in total.
- Setting "Screenshot JPEG quality", 5 to 100 %, default 50 %.
- Repeat builds: no C++ recompile after a version bump, plugins built for one ABI, APK packed next to the Dart compile,
  no resource shrinking (APK 131 KB larger). Times are in README.md.

## Observed
- Full Dart suite: 4 shards, 358 s, CPU average 93 %, least free RAM 14 GB: 1695 passed, 16 skipped, 9 failed: the 8
  known ones and "Load older" in agents_panel, whose wait was too short under load. Fixed in the test and rerun 12 times
  under load, all pass; the full suite was not repeated after that.
- Kotlin 50 of 50 pass, 7 s. Release lint passes, 34 s. Analyze clean.
- Build times, quiet machine, before and after: Linux with a new version 136 s, 67 s; Linux unchanged 12 s, 6 s; APK
  with a new version and changed code 233 s (first build of that commit), 101 s; APK unchanged 11 s. Linux debug after
  a Dart edit 14 s. A release build with changed Dart code cannot reach 30 s here: the Dart compile alone takes about
  60 s in one thread.
- Live, nested display, generated speech, gpt-6.1-terra with no thinking, one run each. Direct gpt-realtime: click on
  the target, text model answered in 2.2 s. GPT-Live 1.2, API key: click on the target 3.6 s after speech, web answer
  voiced 11.9 s after speech. Requests with model, level and times were in the saved messages. App CPU average 34 to
  41 %, RAM peak 378 MB.
- Secret scan of APK and Linux bundle: no own secret; only the known public hits.

## Outstanding
- Not tested: a real phone; hosted web search with the ChatGPT login; upload time of image generation and through a
  proxy (not measured by the app).
- A debug bundle started by hand on Xvfb uses the real microphone and login. Start test instances only through
  `qa/live_command_latency.sh` or with `qa/private_pw.sh`.
- New installs think at "medium", so their delegated clicks are slower than the former fixed "low".
- The 8 known failing tests: edit_cancellation 3, home_layout 2, note_control 2, context_document 1. No GitHub release.
- Do not run a build and the full tests together.
- Live trials use the user's quota or key: keep them few.
- `../woi-live` is the worktree for Linux builds and `qa/live_restart.sh`; keep it. `../woi-pointer` is merged.
  `claude-opus-5-5/live-still-video-wip` stays unmerged on purpose.
