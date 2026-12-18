# WOI continuation: model checks and newest versions (2026-12-18)

## Done
- main 364c893: merged the Android media AEC reference alignment.
- Branch claude-opus-5-5/root-model-catalog-20261218: `app/lib/core/models/model_catalog.dart`.
  Models are checked after launch, on Codex login refresh, whenever Settings opens or its tab is selected
  (reused for one minute) and from "Available models" in Settings.
- "Use newest model versions" (on by default) moves a model to a newer version of the same type. An older
  version chosen by hand stays. luna never becomes sol; mini never becomes full size.

## What each login can check (observed 2026-12-18)
- Codex login, text: the Codex model list.
- Codex login, realtime: no list (HTTP 403), so each known id and the next few versions are opened briefly
  without audio. The server names the model or answers `model_not_found`.
- Codex login, gpt-live: works, but cannot be checked. The endpoint starts a session for any name
  (`gpt-live-99`, `not-live-model`). The built-in list is used; update `kVoiceModels` by hand.
- API key: /v1/models for all kinds (tested with sample data only).
- `qa/audio_model_probe.py` repeats these checks.

## Validation
- Analyzer clean. New tests: 9 pass. Live lookup: 3.3 s, 9 text and 6 realtime models.
- Full suite in 3 shards, 511 s, peak load 34 on 8 threads (over five minutes: the machine was overloaded).
  9 failures: 2 passed when rerun (agents_panel, context_document); 7 also fail on unmodified main:
  voice_control (2), edit_cancellation (3), home_layout (2).
- No APK build and no phone test.

## Outstanding
- Fix the 7 failing tests above. main is not pushed and no APK is published.
- Not merged, superseded by newer code in main: woi-audio-ui-checkpoint-20261107,
  woi-click-accuracy-lab-20261107, woi-click-lab-speed-tiers-20261107.
- `../woi-live` is the worktree of the running desktop app (`qa/live_restart.sh`); keep it.
