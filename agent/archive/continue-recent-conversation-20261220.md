# WOI continuation: 0.22.15, Woi remembers the recent conversation (2026-12-20)

Previous state: `agent/archive/continue-compaction-while-talking-20261220.md` (0.22.14: compaction while talking).
Built source revision of the APK and the Linux app: 2b648b3.

## Done
- A new voice session (one after every standby) got only 4000 characters of the text that is not summarized yet; the
  rest was in neither place. Now up to 20000 (`kRecentTextChars`), also for gpt-realtime (was 8000).
- The text model behind GPT-Live got only the summary, never the recent conversation, so a question about something
  said earlier was answered with "I don't see that". It now gets the recent text too, marked as already dealt with:
  read at each request where the app calls the model, fixed at the session start where OpenAI runs it (API key).
  The direct pointer path still gets neither.
- The voice model is told to answer from the conversation itself, without the text model.
- `qa/seed_conversation.py` and `QA_SEED` start a test instance in a made-up conversation.

## Observed
- Live, made-up conversation of 15000 characters, fact in its first turn, gpt-6.1-terra without reasoning:
  0.22.14 could not answer with the ChatGPT login; now correct with both logins. ChatGPT login: first voice 1.3 to
  2.0 s after the speech. API key: 1.0 s, voice model alone. The text model's first event came after 0.7 to 1.1 s,
  before 0.9 to 1.0 s: no visible slowdown, but only a few runs.
- Finished click and typing requests in the history were not repeated (one run per login). A new click with that
  history hit its target (one run, ChatGPT login).
- Full Dart suite, 4 shards, 345 s, CPU average 91 %, least free RAM 23 GB: 1709 passed, 16 skipped, none failed. Over
  five minutes because the machine was full; nothing hung. Analyze clean. No Kotlin changes; Kotlin tests not repeated.
- Builds: Linux 65 s, APK 119 s (103.0 MB). Secret scan: only the known public hits.
- Linux app installed and restarted on the desktop.

## Tried after the release, not shipped (no app change)
- Speech sent faster after a wake (1.7 times) is not the reason for "I didn't catch that": four sentences, at normal and
  1.25 times speaking speed, were all recognized (ChatGPT login, one run each).
- Standby wakes on loudness, and GPT-Live then answers talk that is not meant for it. It ignored made-up knocking, a hum
  and muffled speech, but answered an overheard sentence and a fragment. Two wordings of a "stay silent" rule in the
  instructions did not stop this reliably: 1 of 6 sessions stayed silent for the overheard sentence. Removed again.
- Possible real fix: an optional wake phrase in standby (the app already has a keyword spotter). Needs the user's decision.

## Outstanding
- Not tested: a real phone; upload time of image generation and through a proxy (not measured by the app).
- Recent text beyond 20000 characters is still left out; compaction normally starts earlier.
- Each request to the text model now carries up to about 5000 more tokens.
- Compaction seen live once with 0.22.15 (70000 characters of made-up conversation, ChatGPT login; done before the first question was spoken):
  one summary, one switch to a new call, no repeat. The fact from the first turn was in the summary and five of five
  answers were right. Not seen live: speaking during a compaction, which is what 0.22.14 fixed (unit tests only).
- A debug bundle started by hand on Xvfb uses the real microphone and login. Start test instances only through
  `qa/live_command_latency.sh` or with `qa/private_pw.sh`.
- No known failing tests: a failure in the full suite is new. No GitHub release.
- Do not run a build and the full tests together.
- Live trials use the user's quota or key: keep them few.
- `../woi-live` is the worktree for Linux builds and `qa/live_restart.sh`; keep it. `../woi-pointer` is merged.
  `claude-opus-5-5/live-still-video-wip` stays unmerged on purpose.
