# WOI continuation: 0.22.7, faster GPT-Live 1.2 actions (2026-12-19)

Previous state: `agent/archive/continue-late-replies-icon-20261219.md`. Built source revision: 5aac9ae.

## Done
- 1.2 sessions ask for `speech_eagerness: high` (Reply delay 0 → high, up to 1.5 s → medium, longer → low) and
  `delegation.responses.service_tier: priority`. If the server refuses an option, Woi retries once without it.
- The session and tool prompts start with a speed rule: call pointer and keyboard tools first, say nothing before them.
- Late replies after a wake in the user's room: the log of 0.22.6 shows the call catching up only after 19-28 s. Echo
  cancelling blanks some microphone frames; they pulled the noise floor to zero and the room counted as speech. Quiet is
  now also anything under 1/16 of the loudest speech (`IsQuiet` in `runner/replay_line.h`, `WoiReplayLine.kt`).
- `qa/live_command_latency.sh` times a spoken command in a connected session; the log shows when a delegation starts.

## Observed
- Live service, nested display, quiet room, busy machine, 3 runs each, new prompt in all. Median ms after speech end:

  | options | delegated | tool called | done |
  |---|---|---|---|
  | none | 2512 | 3926 | 4597 |
  | eagerness high | 2058 | 3475 | 4082 |
  | eagerness high + priority | 1710 | 2455 | 2908 |

  The step that picks the click took 1034-2633 ms without priority and 745-945 ms with it. The gain from eagerness
  alone is within the spread of 3 runs. The time to a spoken answer hardly changed (medians 1647, 1638, 1588).
- Woi does not wait for the transcript: it arrives 0.1-0.3 s after the speech ends, and GPT-Live starts about 1.5-2.3 s
  later. That wait is on the service's side; the API docs describe no option that removes it.
- The model still says "Got it" or "Done." at times despite the prompt; Woi mutes these.
- Analyze clean. Full suite in 3 shards: 567 s at 98 % CPU (over five minutes because a build ran at the same time).
  9 failures: the 8 known ones and a help text test, since updated and passing (its file was rerun, not the suite).
- App in the trials: CPU average 50-53 %, peak 141 %; RAM peak 429 MB.
- Replies are not held for the transcript: in the user's log all had held=false, some opened before it was done.
- Catching up, simulated with 52 of the user's recordings and their own room noise (local, not committed): on average
  11.6 s after the recording's length with the old rule, 3.1 s now, no loud frame lost. 1/12 or more cut loud frames.
- `qa/live_wake_replay.sh`, 1 run, noise 0.004 rms: caught up after 2.1 s, first reply 5.2 s, second 1.4 s after speech.
- C++ replay tests (address) pass. All 48 Kotlin tests pass; one test of soft speech now uses a
  smaller gap to the loudest sound, see below. The Dart suite was not rerun: no Dart change since.
- Linux build 385 s and APK 396 s side by side, over five minutes because they were clean or shared the machine: CPU
  average 80 %, least free RAM 22.5 GB. Secret scan: only the known strings in libffmpeg and the bundled codex, both
  identical to 0.22.6. Installed and restarted on :0.

## Outstanding
- Limit of the quiet rule: during the catch-up after a wake, a pause-long stretch softer than 1/16 (24 dB) of the
  loudest sound so far counts as the room and is shortened, so a loud bang could cost very soft speech.
- Ideas for faster clicks: Woi acting on the transcript itself for simple clicks; Luna as the clicking model.
- `claude-opus-5-5/live-fast-catchup-20261219` (another session, worktree `../woi-catchup`) plays the wake recording
  about 1.7 times as fast at the same pitch. Not merged: waiting for the user's decision.
- The first reply after a wake still waits for connecting (about 2.5-3.2 s) and the recorded sentence playing out.
- Not tested: a real microphone in the user's room, a real phone, history renewal live at 100 items.
- The Android launcher icon is still Flutter's default. Android below 10 has no wake replay.
- Every after-action picture is also added to the chat. The 8 failing tests. No GitHub release.
- Do not run a build and the full tests together. After stopping a Linux build, check that its ninja is gone before
  starting another in the same folder: stopped ones kept running and wrote to the same output.
- Live trials use the same quota as the app: keep them few.
- `../woi-live` is the worktree used by `qa/live_restart.sh`; keep it.
  `claude-opus-5-5/live-still-video-wip` stays unmerged on purpose.
