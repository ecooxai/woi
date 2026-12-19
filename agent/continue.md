# WOI continuation: 0.22.6, replies after a wake are no longer late; Linux icon (2026-12-19)

Previous state: `agent/archive/continue-wake-audio-20261219.md`. Built source revision: 6232119.

## Done
- Late replies: after a wake the call hears a recording and catches up in pauses. Room noise over a fixed level (1 % of
  full scale) counted as speech, so in a noisy room it never caught up. A pause is now judged against the room's noise
  and the loudest speech (`IsQuiet` in `runner/replay_line.h`, `WoiReplayLine.kt`). The quiet before the first word is
  shortened too (it was always sent at full length, 2 s). The log says `live replay: caught up after N ms`.
- New Linux icon (`linux/packaging/woi.svg` and its PNGs), also in the bundle as `data/woi.png` for the window icon.

## Observed
- `qa/live_wake_replay.sh`, live service, nested display, first reply after the end of the waking sentence:
  noise 0.015 rms: 6712 ms before (1 run), 4458 and 5128 ms now; no noise: 4362 ms before, 4213 ms now (1 run each).
  Caught up 2.0-2.2 s after joining. Second sentence: 504-1124 ms. All words heard in every run.
- Full suite: 1622 pass, the same 8 failures as in 0.22.5; 387 s and about 260 s side by side at 88 % CPU: over five
  minutes because a Windows VM and Chrome were busy on the same machine. Kotlin and C++ (address, thread) tests pass.

- Linux build 391 s, APK about 12 min (0.22.6, 2029): the machine was shared with a VM, Chrome and another Woi session.
  Secret scan: only PEM header strings inside libffmpeg. Installed and restarted on :0.

## Outstanding
- Replies while already connected are still slow in the user's real use: 1.9-3.4 s from the server's speech stop to the
  turn opening (nested test: 0.5-1.1 s after the sentence). Not caused by the replay. Cause unknown.
- `claude-opus-5-5/live-fast-catchup-20261219` (another session, worktree `../woi-catchup`) plays the recording about
  1.7 times as fast at the same pitch. Not merged: waiting for the user's decision.
- The first reply after a wake still waits for connecting (about 2.5-3.2 s) and the recorded sentence playing out.
  Ideas: longer `idleStandbySeconds` (uses quota), faster-than-real-time playback with kept pitch.
- Not tested: a real microphone in the user's room, a real phone, history renewal live at 100 items.
- The Android launcher icon is still Flutter's default.
- Android below 10 has no wake replay (two recorders are not allowed there).
- Luna as session tool model: not adopted (spoke after the action in 4 of 9 silent cases).
- Every after-action picture is also added to the chat. The 8 failing tests. No GitHub release.
- Live trials use the same quota as the app: keep them few.
- `../woi-live` is the worktree used by `qa/live_restart.sh`; keep it.
  `claude-opus-5-5/live-still-video-wip` stays unmerged on purpose.
