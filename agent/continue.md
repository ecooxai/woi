# WOI continuation: 0.22.5, speech that wakes GPT-Live is heard (2026-12-19)

Previous state: `agent/archive/continue-live-12-silent-20261219.md`. Built source revision: 699b622.

## Done
- Wake audio: standby keeps the last 2.4 s; after the wake the audio from about 2 s before the speech, and all speech
  during connecting, goes out through the WebRTC microphone track before live audio. Dart: `LiveReplayPump`,
  `LiveAudioReplay`; Linux: `runner/live_replay.cc`, `replay_line.h`; Android: `WoiLiveReplay.kt`, `WoiReplayLine.kt`.
  (The sideband refuses `session.input_audio.append` for WebRTC sessions.) Pauses are shortened to catch up.
- History renewal: at 100 items the session is compacted in the background and a new call takes over.
- Tool details name the model that called the tool. Drag through points. Scroll at (x, y) by distance.
- Session tool model stays `gpt-6-astra`, effort low. GPT-Live cannot call tools itself; it delegates.

## Observed
- `QA_BIN=<bundle>/woi qa/live_wake_replay.sh 2` (nested display, private PipeWire, live service): old build 0 of 7
  words (one run on gpt-live-1.1), new build 7 of 7 in both runs (1.2). App CPU average 29 %, RAM peak 330 MB.
- Full suite: 1622 pass, the same 8 failures as in 0.22.4; 229 s and 184 s side by side, CPU average 21 %, at least
  23 GB RAM free. Kotlin 45 of 45. Analyze clean. APK build 360 s (over five minutes, no contention seen: average CPU
  20 %), Linux build 175 s.
- Luna (effort none, priority): first tool about 0.3-1.3 s earlier, 15 of 15 hits, but spoke after the action in 4 of
  9 silent cases. Not adopted. If the service refuses the priority tier at connect, voice would not start: add a
  retry without it first.

## Outstanding
- Not tested: wake audio, drag and scroll on a real phone; wake audio with a real microphone; history renewal against
  the live service at 100 items.
- Android below 10 has no wake replay (two recorders are not allowed there).
- The reply to a waking sentence starts only after the delayed audio has played out.
- Every after-action picture is also added to the chat. The 8 failing tests. No GitHub release.
- Live trials use the same quota as the app: keep them few.
- `../woi-live` is the worktree used by `qa/live_restart.sh`; keep it.
  `claude-opus-5-5/live-still-video-wip` stays unmerged on purpose.
