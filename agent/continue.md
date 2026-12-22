# WOI continuation: 0.22.21, faster scrolling and panels (2026-12-22)

Previous state: `agent/archive/continue-live-clicks-20261220.md` (0.22.20: GPT-Live clicks and types by itself).
Built source revision of the APK and the Linux app: 7606bca.

## Done
- Merged `root-live-native-video-20261220` (X11 client, native pointer and keyboard, screen video settings) and
  `live-fast-catchup-20261219` (recorded speech sent faster after a wake).
- Chat: tiles that scroll into view start with look-alike buttons; the real ones come 150 ms after the last scroll
  (`ui/widgets/scroll_settle.dart`). No opacity layer or controller per tile, one repaint boundary instead of two.
- Panels: terminal find, lazy clipboard list, preview parsed only on text changes, invisible AI edit glow removed.
- Chats over about 100 KB are saved in an isolate; the history list parses only changed files.
- A clipboard picture is not encoded again after each focus change; an idle clipboard poll does not rebuild the panel.

## Observed (release builds, Xvfb, software GL)
- Chat scrolling, 2 pairs: 72 -> 52 % and 54 -> 48 % CPU; raster 9.0 -> 6.2 ms and 6.8 -> 5.9 ms per frame.
- Idle 1.45 -> 1.20 % (within noise). 5 focus changes with a 1080p picture copied: 650 -> 220 ms main thread CPU.
- RAM is NOT lower (about 180 to 195 MB PSS while scrolling, both builds).
- Full Dart suite in 4 shards (-j 2): 1844 passed, 27 skipped, 1 failed; 622 s, CPU 93 %, least free RAM 23 GB. Slower
  than last time (243 s), cause not looked into. The failure (`terminal_panel_test`, rename dialog, both clicks before a
  frame) depends on two clicks within 400 ms of real time; alone 3 of 3 pass on the new and the old code.
- Builds, both at once: Linux 154 s, APK 378 s (103.2 MB, versionCode 2044); CPU 81 %. Kotlin replay tests 16 of 16,
  C++ replay test passes. Secret scan of the source, APK and Linux bundle: no hits outside the known codex binary.
- Linux app installed (`~/.local/bin/woi`), but NOT restarted: the running 0.22.20 (pid 323303) is not the pid in
  `/tmp/woi-live.pid`. It must be closed and opened again. APK not tried on a phone.
- Quality score: 7/10. Scrolling is measurably cheaper; no RAM gain, not measured on the GPU or a phone.

## Open performance leads
- RAM after a day: the 0.22.20 app had 225 MB PSS + 180 MB swap after 13.8 h, much of it in many 5 to 7 MB malloc arenas.
  MALLOC_ARENA_MAX=2 or 4 changed nothing in a 20 s test; a leak is neither shown nor ruled out.
- Typing in very long notes: the whole note is laid out as one paragraph per keystroke.
- Terminal floods (MBs at once) block the UI: output is parsed without flow control.
- Benchmarks: `WOI_PERF=1 flutter test test/ui/chat_scroll_benchmark_test.dart`,
  `WOI_BENCH=1 flutter test test/ui/panels_perf_bench_test.dart`, `qa/perf_scenarios.sh`.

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
- No GitHub release.
- Do not run a build and the full tests together.
- Live trials use the user's quota or key: keep them few.
- `../woi-live` is the worktree for Linux builds and `qa/live_restart.sh`; keep it. `../woi-pointer`, `../woi-catchup` and
  `../woi-perf-*` are merged. `claude-opus-5-5/live-still-video-wip` stays unmerged on purpose (replaced by native video).
