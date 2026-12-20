# WOI continuation: 0.22.12, recording quality (2026-12-19)

Previous state: `agent/archive/continue-text-model-off-20261219.md`. Built source revision: e1ab108 (Linux; c6cb43c
changes only tests) and c6cb43c (APK).

## Done
- Settings, recording quality: High 48 kHz (default), Standard 24 kHz, Small files 16 kHz; only what the device can do
  is offered. In a GPT-Live call the saved turn is now the microphone itself instead of the 24 kHz audio the server
  reflects back; it falls back to that clip when the two cannot be matched. Models still hear 24 kHz.
- Checked whether GPT-Live 1.2 can call tools itself: it cannot. `session.tools`, `delegation.tools` and a
  `session.update` with tools are refused as unknown parameters, the delegation types are only client, responses and
  decisions, and GPT-Live as its own backend model fails. The docs say the same: tools belong to the delegated backend.

## Observed
- Full Dart suite in 4 shards, about 12 min on a busy machine: 1685 passed, 16 skipped, 12 failed: the 8 known ones, 2
  that fail only under load (pass alone) and 2 outdated tests, fixed in c6cb43c and rerun (17 of 17 pass). The full
  suite was not repeated after that. Analyze clean.
- Kotlin: 50 of 50 pass, 208 s, CPU average 74 %, least free RAM 26 GB. Release lint passes, 47 s.
- Linux build 247 s, CPU average 73 %, least free RAM 18.5 GB. APK build about 9 min on a busy machine.
- Live, nested display, API key, GPT-Live 1.2, one click and one question: click done 3.0 s after speech, answer voiced
  1.1 s after speech, both user recordings 48 kHz with a 15 kHz tone present. App CPU average 58 %, RAM peak 350 MB.
- Secret scan of APK and Linux bundle: no own secret. Hits are only the public Codex client id and issuer, PEM header
  text in ffmpeg, and the known strings in the bundled codex (identical to the installed one).

## Outstanding
- Not tested: a real phone (spoken turns in a call stay 24 kHz there, held recordings 48 kHz); waking from standby with
  48 kHz. Recordings are about 6 MB per minute instead of 3 and have no WebRTC noise suppression.
- In progress, `../woi-pointer`, branch `claude-opus-5-5/root-pointer-text-model-20261219`: "Text model for pointer
  actions" per mode with the selected model, the user's thinking level for every delegated request, hosted web search in
  GPT-Live, model and level on tool calls from the start.
- Next: faster repeat builds (goal 10 to 30 s).
- The 8 failing tests: edit_cancellation 3, home_layout 2, note_control 2, context_document 1. No GitHub release.
- Do not run a build and the full tests together. After stopping a Linux build, check that its ninja is gone.
- Live trials use the user's quota or key: keep them few.
- `../woi-live` is the worktree for Linux builds and `qa/live_restart.sh`; keep it.
  `claude-opus-5-5/live-still-video-wip` stays unmerged on purpose.
