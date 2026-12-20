# WOI continuation: 0.22.11, text model off, smaller prompts, tokens per part, faster APK build (2026-12-19)

Previous state: `agent/archive/continue-key-login-bitrate-20261219.md`. Built source revision: f950e3c.

## Done
- Settings, Text model: "Disabled" (`textModelEnabled`; by voice `delegate_model off`). GPT-Live then works alone. It
  has no tools, so it can only talk, and see the screen video when an API key is in use: clicks, typing, files, web
  search and attached pictures are declined (`delegation: client`, `kLiveNoBackendNote`). Direct mode keeps its own
  tools; only Luna pointer, `delegate_task` and web search are off there.
- Context window: instructions, tool descriptions and the text model prompt are counted and shown apart. The detailed
  page shows tokens on every heading and for every tool, largest first.
- Prompts moved to `lib/core/prompts.dart` and shortened, tool descriptions and parameters too. Names, parameters and
  enums are unchanged.
- APK build: Gradle build cache and parallel projects on; release lint only with `-PwoiReleaseLint=true` (README).

## Observed
- Estimated tokens (characters / 4): tools 4803 -> 3048; GPT-Live 1.2 total 8672 -> 4161; Direct total 6782 -> 3667.
- APK build 343 s -> 186 s (one run each). Lint was 172 s of the old one. Of the new one the Dart compile is 116 s.
  CPU average 58 %, least free RAM 21 GB. Linux build 201 s (127 s last time; machine shared), CPU 61 %.
- Lint run by itself: passes, 205 s. Kotlin: all 50 pass, 89 s.
- Live, nested display, API key, GPT-Live 1.2, one click and one question each:
  text model on: click done 2.3 s after speech, nothing spoken; answer voiced 1.4 s after speech.
  text model off: the click was declined in one sentence, nothing was clicked; answer voiced 1.4 s after speech.
- Analyze clean. Full Dart suite in 4 shards: 522 s, CPU average 96 %, least free RAM 17.5 GB: 1668 passed, 16 skipped,
  15 failed. 7 were new: one bug (a picture attached before the connection was up got dropped), one 6 px overflow, four
  outdated expectations and one timing failure under load. Fixed; their files were run again and only the 8 known
  failures remain. The full suite was not repeated after these fixes.
- Secret scan of APK and Linux bundle: only the known strings in the bundled codex, identical to the installed one.

## Outstanding
- Not tested: a real phone, the shorter prompts on the rarer tools with a live model, Direct mode live.
- Pictures (Codex login) and compaction still use their own models when the text model is off.
- With the text model off a changed pinned note reaches GPT-Live only at the next connection or compaction.
- The test suite is slow because compiling the test files saturates all cores; more shards do not help.
- Clips have no total size limit; a busy screen at 1 Mbit/s makes up to 7.5 MB per minute of turns.
- The user's standby of 15 s makes most GPT-Live turns wake a sleeping call first (about 2 s to connect).
- Idea: Woi acting on the transcript itself for simple clicks. The Android launcher icon is still Flutter's default.
- The 8 failing tests: edit_cancellation 3, home_layout 2, note_control 2, context_document 1. No GitHub release.
- Do not run a build and the full tests together. After stopping a Linux build, check that its ninja is gone.
- Live trials use the user's quota or key: keep them few. `TEXT_MODEL=false qa/live_command_latency.sh` runs without
  the text model.
- `../woi-live` is the worktree for Linux builds and `qa/live_restart.sh`; keep it.
  `claude-opus-5-5/live-still-video-wip` stays unmerged on purpose.
