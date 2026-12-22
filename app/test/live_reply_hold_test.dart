import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/auth/auth.dart';
import 'package:woi/core/prompts.dart';
import 'package:woi/core/settings/settings.dart';
import 'package:woi/core/voice/live_webrtc_backend.dart';
import 'package:woi/core/voice/voice_backend.dart';

import 'fakes/fakes.dart';
import 'fakes/live_fakes.dart';

const _creds = Credentials(mode: AuthMode.codex, bearerToken: 'tok_secret', accountId: 'acct_1');

/// GPT-Live is full duplex: it may answer while the user still talks. Its text
/// shows at once; its voice waits until the user has been quiet.
class _Rig {
  _Rig({int holdMs = 300, bool withPlayer = true}) {
    backend = LiveWebRtcBackend(
      transportFactory: () => rtc,
      sideband: server.connect,
      createCall: server.createCall,
      delegationModelFactory: (_) => FakeDelegationModel([]),
      speakAfterQuietMs: () => holdMs,
      quietReplyPlayer: withPlayer
          ? () async {
              players.add(FakePcmPlayer());
              return players.last;
            }
          : null,
    );
    sub = backend.events.listen(events.add);
  }

  final rtc = FakeLiveTransport();
  final server = FakeLiveServer()..autoAcknowledgeContext = true;
  late final LiveWebRtcBackend backend;
  final players = <FakePcmPlayer>[];
  final events = <BackendEvent>[];
  late final StreamSubscription<BackendEvent> sub;

  FakeSideband get ws => server.socket;

  Future<void> connect() => backend.connect(
    const SessionConfig(model: 'gpt-live-1.1', voice: 'cove', instructions: 'Be brief.', credentials: _creds),
  );

  List<T> of<T>() => events.whereType<T>().toList();

  /// Calibrates the VAD on silence, then the user starts to talk.
  void userTalks() {
    ws.micEcho(pcm(500));
    ws.micEcho(pcm(400, amplitude: 8000));
  }

  /// Long enough a silence for the VAD (550 ms) to end the speech.
  void userStops() => ws.micEcho(pcm(800));

  void reply(int startMs, String words) {
    ws.outputWords(words, startMs);
    ws.audio(startMs, pcm(200, amplitude: 4000));
  }

  Future<void> dispose() async {
    await backend.close();
    await sub.cancel();
  }
}

Future<void> _tick([int ms = 0]) => Future<void>.delayed(Duration(milliseconds: ms));

int _written(_Rig r) => r.players.fold(0, (n, p) => n + p.written.length);

void main() {
  test('a reply while the user talks shows its text at once and is heard once they are quiet', () async {
    // The speech end is dated back by the VAD's 550 ms stop window.
    final r = _Rig(holdMs: 1000);
    addTearDown(r.dispose);
    await r.connect();
    r.userTalks();
    await _tick();
    r.reply(200, 'Clicking it.');
    await _tick();
    expect(r.of<AssistantTranscriptDelta>(), isNotEmpty, reason: 'text right away');
    expect(r.of<AssistantAudioDelta>(), isNotEmpty, reason: 'kept for the message');
    expect(r.of<AssistantAudioDelta>().every((e) => e.held), isTrue);
    expect(r.rtc.speakerEnabled, isFalse, reason: 'not heard while the user talks');
    expect(r.backend.replyVoiceWaiting, isTrue);

    r.ws.audio(400, pcm(200, amplitude: 4000));
    await _tick(150);
    expect(_written(r), 0, reason: 'still talking');

    r.userStops();
    await _tick(150);
    expect(_written(r), 0, reason: 'quiet for less than the hold');
    await waitFor(() => _written(r) > 0);
    expect(_written(r), pcm(400).length, reason: 'all held audio, in order');
    expect(r.backend.replyVoiceWaiting, isFalse);
    expect(r.rtc.speakerEnabled, isFalse, reason: 'the live track stays off while it plays locally');

    r.ws.audio(600, pcm(200, amplitude: 4000));
    await _tick();
    expect(_written(r), pcm(600).length, reason: 'later audio of the turn follows on the same player');
  });

  test('a reply after the user has been quiet long enough plays at once on the live track', () async {
    final r = _Rig(holdMs: 100);
    addTearDown(r.dispose);
    await r.connect();
    r.userTalks();
    r.userStops();
    await _tick(200);
    r.reply(200, 'Sure.');
    await _tick();
    expect(r.of<AssistantAudioDelta>().any((e) => e.held), isFalse);
    expect(r.rtc.speakerEnabled, isTrue);
    expect(r.players, isEmpty);
  });

  test('without a local player or with the hold off nothing is held', () async {
    for (final r in [_Rig(withPlayer: false), _Rig(holdMs: 0)]) {
      addTearDown(r.dispose);
      await r.connect();
      r.userTalks();
      await _tick();
      r.reply(200, 'Sure.');
      await _tick();
      expect(r.of<AssistantAudioDelta>().any((e) => e.held), isFalse);
      expect(r.backend.replyVoiceWaiting, isFalse);
      expect(r.rtc.speakerEnabled, isTrue);
    }
  });

  test('stop drops a held reply: it is never heard', () async {
    final r = _Rig();
    addTearDown(r.dispose);
    await r.connect();
    r.userTalks();
    await _tick();
    r.reply(200, 'A long answer');
    await _tick();
    expect(r.backend.replyVoiceWaiting, isTrue);
    r.backend.stopAndDrop();
    r.userStops();
    await _tick(700);
    expect(_written(r), 0);
    expect(r.backend.replyVoiceWaiting, isFalse);
  });

  test('talking over a held reply that already plays stops it (barge-in)', () async {
    final r = _Rig(holdMs: 100);
    addTearDown(r.dispose);
    await r.connect();
    r.userTalks();
    await _tick();
    r.reply(200, 'Opening it.');
    r.userStops();
    await waitFor(() => _written(r) > 0);
    r.backend.cancelResponse();
    expect(r.players.single.closed, isTrue, reason: 'close() silences it without a spare player');
    expect(r.rtc.speakerEnabled, isFalse, reason: 'muted until the next turn');
  });

  test('settings keep the hold and default to two seconds', () {
    expect(const AppSettings().speakAfterQuietMs, 2000);
    final s = AppSettings.fromJson(const AppSettings().copyWith(speakAfterQuietMs: 1500).toJson());
    expect(s.speakAfterQuietMs, 1500);
    expect(AppSettings.fromJson({'speakAfterQuietMs': 99999}).speakAfterQuietMs, kMaxSpeakAfterQuietMs);
  });

  test('GPT-Live is told to act while the user is still talking', () {
    expect(kLiveActionInstructions, contains('even while they are still talking'));
    expect(kLiveFastInstructions, contains('even while they are still talking'));
  });
}
