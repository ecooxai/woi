// Runs the app's gpt-live backend against the real service with the Codex login.
// No microphone, screen or input device: synthetic speech, a drawn screenshot and
// recorded (never performed) tool calls.
//
//   WOI_LIVE_TRIAL=DIR flutter test tool/live_app_trial_test.dart
//
// DIR holds speech.wav ("click the Save button") and screen.png (1280x720).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/app_controller.dart';
import 'package:woi/core/auth/auth.dart';
import 'package:woi/core/delegate/delegate_backend.dart';
import 'package:woi/core/settings/settings.dart';
import 'package:woi/core/voice/live_rtc_transport.dart';
import 'package:woi/core/voice/live_webrtc_backend.dart';
import 'package:woi/core/voice/voice_backend.dart';
import 'package:woi/tools/builtin_tools.dart';

import '../test/fakes/fakes.dart';

class _NoDelegate implements DelegateBackend {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _HelperTransport implements LiveRtcTransport {
  _HelperTransport(this.wav);
  final String wav;
  late final Process _p;
  final _states = StreamController<String>.broadcast();
  void send(Map<String, Object?> m) => _p.stdin.writeln(jsonEncode(m));

  @override
  Future<String> createOffer() async {
    _p = await Process.start('uv', [
      'run', '-q', '--with', 'aiortc', '--with', 'numpy', 'python', '../qa/live_rtc_helper.py', wav, //
    ]);
    final offer = Completer<String>();
    _p.stderr.listen(stderr.add);
    _p.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
      final m = jsonDecode(line) as Map;
      if (m['offer'] case final String sdp) offer.complete(sdp);
      if (m['state'] case final String s) _states.add(s);
    });
    return offer.future.timeout(const Duration(seconds: 30));
  }

  @override
  Future<void> setAnswer(String sdp) async => send({'answer': sdp});
  @override
  void setMicEnabled(bool enabled) {}
  @override
  Future<void> setCaptureSuspended(bool suspended) async {}
  @override
  void setSpeakerEnabled(bool enabled) {}
  @override
  Stream<String> get connectionStates => _states.stream;
  @override
  String get description => 'trial helper';
  @override
  Future<void> close() async => send({'close': true});
}

void main() {
  final dir = Platform.environment['WOI_LIVE_TRIAL'];
  for (final typed in [false, true]) {
    test(
      typed ? 'typed click' : 'spoken click',
      () async {
        // flutter_test blocks real HTTP by default.
        HttpOverrides.global = null;
        final manager = CodexAuthManager();
        final credentials = await resolveCredentials(AuthMode.codex, '', manager: manager);
        final platform = await FakePlatform.create();
        addTearDown(platform.dispose);
        final tools = builtinTools(
          ToolEnvironment(
            platform: platform.services,
            confirmations: FakeConfirmations(),
            delegate: _NoDelegate(),
            settings: () => const AppSettings(),
            onScreenshot: (s, note) async {},
          ),
        );
        final png = await File('$dir/screen.png').readAsBytes();
        final watch = Stopwatch()..start();
        void log(String s) => stdout.writeln('${(watch.elapsedMilliseconds / 1000).toStringAsFixed(1)} $s');
        late _HelperTransport transport;
        late LiveWebRtcBackend backend;
        final clicks = <Map<String, Object?>>[];
        void picture() => backend.sendImage(
          png,
          note: "Screenshot of the user's screen. Image is 1280x720; use its pixel coordinates.",
        );
        backend = LiveWebRtcBackend(
          transportFactory: () => transport = _HelperTransport('$dir/speech.wav'),
          toolRunner: (id, name, args) async {
            log('TOOL $name $args');
            if (name == 'click_screen') clicks.add((jsonDecode(args) as Map).cast<String, Object?>());
            if (name == 'take_screenshot') picture();
            return '{"ok":true}';
          },
        );
        final said = <String>[];
        final errors = <String>[];
        final sub = backend.events.listen((e) {
          switch (e) {
            case UserTranscriptDone():
              log('USER ${e.text}');
            case AssistantTranscriptDone():
              said.add(e.text);
              log('WOI ${e.text}');
            case BackendError():
              errors.add(e.message);
              log('ERROR ${e.code} ${e.message}');
            default:
          }
        });
        await backend.connect(
          SessionConfig(
            model: 'gpt-live-1.2',
            voice: 'cove',
            instructions: '$kAssistantInstructions\n$kLiveInstructions\n$kLiveVideoInstructions',
            tools: [for (final t in tools) t.spec],
            credentials: credentials,
            phone: false,
          ),
        );
        log('connected');
        picture();
        typed ? backend.sendText('Click the Save button.') : transport.send({'speak': true});
        final end = watch.elapsed + const Duration(seconds: 25);
        while (watch.elapsed < end && (clicks.isEmpty || said.isEmpty)) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
        await Future<void>.delayed(const Duration(seconds: 3));
        await backend.close();
        await sub.cancel();
        expect(errors, isEmpty);
        expect(clicks, hasLength(1));
        expect(clicks.single['x'], inInclusiveRange(850, 1010));
        expect(clicks.single['y'], inInclusiveRange(380, 440));
        expect(said, isNotEmpty);
      },
      skip: dir == null,
      timeout: const Timeout(Duration(seconds: 70)),
    );
  }
}
