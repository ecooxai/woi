# WOI continuation: 0.22.10, GPT-Live with a key as login, video bitrate, video per turn (2026-12-19)

Previous state: `agent/archive/continue-live-desktop-video-20261219.md`. Built source revision: 85fb2bd.

## Done
- With "API key" as the login, the GPT-Live models that take video (1.2 and later) can be chosen. Older ones are greyed
  out: they need the ChatGPT login. Choosing one sets `backendMode` to `apiKeyLive`.
- The live screen video may use 1 Mbit/s (was 500 kbit/s). Setting "Screen video bitrate", 250 kbit/s to 4 Mbit/s;
  by voice `screen_video_bitrate`. A change reconnects the session when video is in use.
- Each user message of a session with video shows the screen video of that turn; a click plays it. It is a local
  recording (ffmpeg x11grab, same size, rate and limit) made next to the stream, not the stream itself: WebRTC starts
  smaller (576x360) and grows. Files: `videos/` in the data folder, removed with the conversation, at most 2 minutes
  per turn. Linux X11 only; needs ffmpeg. Code: `turn_screen_clips.dart`, `linux_screen_clip_recorder.dart`.

## Observed
- Real run on a nested display, key as the only login (85fb2bd, one click and one question): GPT-Live 1.2 connected with
  video; click on the spot 2.5 s after speech; answer voiced 1.3 s after speech. Both messages got their clip
  (1152x720, 8 fps, 6.9 and 5.7 s, 18 and 10 KB for a still card). App CPU average 57 %, RAM peak 344 MB.
- Recording the user's desktop size costs about 22 % of one core during a turn and 175 KB per 8 s.
- Analyze clean. Full Dart suite in 4 shards: 476 s (317 s for 0.22.9; a Linux build ran alongside for the first
  seconds and a Windows VM used most of a core), CPU average 94 %, least free RAM 19 GB; 1670 passed, 16 skipped,
  8 failed, all known.
- Linux build 127 s. APK build 504 s and the Kotlin run 154 s (machine shared), CPU average 63 %, least free RAM 21 GB;
  0.22.10 (2033), signature checked. All 50 Kotlin tests pass.
- Secret scan of the Linux bundle: only the known strings in the bundled codex, identical to the installed one.

## Outstanding
- Not tested: the user's real desktop and microphone with video, a real phone, 4 Mbit/s live, history renewal live at
  100 items.
- Clips have no total size limit; a busy screen at 1 Mbit/s makes up to 7.5 MB per minute of turns.
- Under Responses delegation up to eight sampled frames go to the text model; there is no switch for it.
- The user's standby of 15 s makes most GPT-Live turns wake a sleeping call first (about 2 s to connect).
- Idea: Woi acting on the transcript itself for simple clicks. The Android launcher icon is still Flutter's default.
- The 8 failing tests: edit_cancellation 3, home_layout 2, note_control 2, context_document 1. No GitHub release.
- Do not run a build and the full tests together. After stopping a Linux build, check that its ninja is gone.
- Live trials use the user's quota or key: keep them few. The QA scripts with pictures need Pillow on PYTHONPATH.
- `../woi-live` is the worktree for Linux builds and `qa/live_restart.sh`; keep it.
  `claude-opus-5-5/live-still-video-wip` stays unmerged on purpose.
