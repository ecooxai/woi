// Runs the app's gpt-live backend against the real service with the Codex login.
// No microphone, screen or input device: synthetic speech, a drawn screenshot and
// recorded (never performed) tool calls.
//
//   WOI_LIVE_TRIAL=DIR flutter test tool/live_app_trial_test.dart
//
// To compare settings of the session's tool model, WOI_LIVE_RESPONSES holds JSON
// merged into its configuration and WOI_LIVE_REPEAT the number of runs.
//
// WOI_LIVE_WAV is another spoken request to use instead; its run only checks that
// WOI_LIVE_TOOL was called (default click_screen) and prints what happened.
//
// DIR holds speech.wav ("click the Save button") and screen.png (1280x720).
// After the n-th fitting action the screenshot is CASE-after<n>.png (CASE: the
// name of the WAV without .wav), else after.png, else it stays the same.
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
import 'package:woi/platform/input_control.dart';
import 'package:woi/tools/builtin_tools.dart';
import 'package:woi/tools/clipboard_tool.dart';
import 'package:woi/tools/pointer_tools.dart';
import 'package:woi/tools/send_keys_tool.dart';

import '../test/fakes/fakes.dart';

class _NoDelegate implements DelegateBackend {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _NoScroll implements ScreenScrollInput {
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

const _actions = {'click_screen', 'type_text', 'send_keys', 'drag_pointer', 'scroll_screen'};

/// Whether a call would change the drawn screen: a click or drag has to start on Save.
bool _fits(String name, String args) {
  if (name != 'click_screen' && name != 'drag_pointer') return _actions.contains(name);
  final a = jsonDecode(args) as Map;
  final at = name == 'click_screen' ? a : (a['points'] as List).first as Map;
  final x = at['x'], y = at['y'];
  return x is num && y is num && x >= 870 && x <= 991 && y >= 388 && y <= 435;
}

void main() {
  final dir = Platform.environment['WOI_LIVE_TRIAL'];
  // (name, typed text or null for the recorded speech, tool expected, spoken answer wanted)
  final long = List.filled(12, 'All work and no play makes a dull day.').join(' ');
  final only = Platform.environment['WOI_LIVE_CASE'];
  final change = jsonDecode(Platform.environment['WOI_LIVE_RESPONSES'] ?? '{}') as Map;
  final repeat = int.parse(Platform.environment['WOI_LIVE_REPEAT'] ?? '1');
  final wav = Platform.environment['WOI_LIVE_WAV'];
  for (final (name, text, tool, speaks)
      in [
            if (wav != null) ('own wav', null, Platform.environment['WOI_LIVE_TOOL'] ?? 'click_screen', false),
            ('spoken click', null, 'click_screen', false),
            ('typed click', 'Click the Save button.', 'click_screen', false),
            (
              'typed steps',
              'Click the Save button, then type "good morning everyone" and press enter.',
              'send_keys',
              false,
            ),
            ('typed long text', 'Type the text "$long"', 'type_text', false),
            (
              'typed click with answer',
              'Click the Save button and tell me what the button says.',
              'click_screen',
              true,
            ),
          ]
          .where((c) => wav != null ? c.$1 == 'own wav' : only == null || c.$1 == only)
          .expand((c) => List.filled(repeat, c))) {
    test(
      name,
      () async {
        // flutter_test blocks real HTTP by default.
        HttpOverrides.global = null;
        final manager = CodexAuthManager();
        final credentials = await resolveCredentials(AuthMode.codex, '', manager: manager);
        final platform = await FakePlatform.create();
        addTearDown(platform.dispose);
        final toolEnv = ToolEnvironment(
          platform: platform.services,
          confirmations: FakeConfirmations(),
          delegate: _NoDelegate(),
          settings: () => const AppSettings(),
          onScreenshot: (s, note) async {},
        );
        // The app's own keyboard tools.
        final tools = [
          ...builtinTools(toolEnv).where((t) => t.name != 'key_combo'),
          if (!builtinTools(toolEnv).any((t) => t.name == 'scroll_screen'))
            scrollScreenTool(_NoScroll(), reference: () => null),
          sendKeysTool(platform.services.input),
          clipboardTool(platform.services.clipboard, platform.services.input),
        ];
        final stem = (wav ?? 'speech.wav').split('/').last.replaceFirst('.wav', '');
        var done = 0;
        File screen() => [
          for (var i = done; i > 0; i--) File('$dir/$stem-after$i.png'),
          if (done > 0) File('$dir/after.png'),
          File('$dir/screen.png'),
        ].firstWhere((f) => f.existsSync());
        final watch = Stopwatch()..start();
        void log(String s) => stdout.writeln('${(watch.elapsedMilliseconds / 1000).toStringAsFixed(1)} $s');
        late _HelperTransport transport;
        late LiveWebRtcBackend backend;
        final clicks = <Map<String, Object?>>[];
        final calls = <(String, String)>[];
        void picture() => backend.sendImage(
          screen().readAsBytesSync(),
          note: "Screenshot of the user's screen. Image is 1280x720; use its pixel coordinates.",
        );
        backend = LiveWebRtcBackend(
          createCall: (uri, headers, body) {
            final changed = (jsonDecode(jsonEncode(body)) as Map).cast<String, Object?>();
            final delegation = (changed['session']! as Map)['delegation'] as Map;
            (delegation['responses'] as Map).addAll(change);
            return createLiveCallHttp(uri, headers, changed);
          },
          transportFactory: () => transport = _HelperTransport(wav ?? '$dir/speech.wav'),
          toolRunner: (id, name, args) async {
            log('TOOL $name $args');
            calls.add((name, args));
            if (name == 'click_screen') clicks.add((jsonDecode(args) as Map).cast<String, Object?>());
            if (_fits(name, args)) done++;
            if (name == 'take_screenshot') {
              log('SCREEN ${screen().path.split('/').last}');
              picture();
            }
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
        final reports = backend.delegations.listen((r) {
          log('REPORT silent=${r.silentControl} final=${jsonEncode(r.answerText)}');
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
        log('ASK');
        text != null ? backend.sendText(text) : transport.send({'speak': true});
        final end = watch.elapsed + const Duration(seconds: 25);
        while (watch.elapsed < end && (!calls.any((c) => c.$1 == tool) || speaks && said.isEmpty)) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
        await Future<void>.delayed(const Duration(seconds: 7));
        await backend.close();
        await sub.cancel();
        await reports.cancel();
        expect(errors, isEmpty);
        expect(calls.map((c) => c.$1), contains(tool));
        expect(calls.map((c) => c.$1), isNot(contains('delegate_task')));
        if (wav != null) return;
        if (name == 'typed long text') {
          expect((jsonDecode(calls.singleWhere((c) => c.$1 == 'type_text').$2) as Map)['text'], long);
        } else {
          expect(clicks, hasLength(1));
          expect(clicks.single['x'], inInclusiveRange(850, 1010));
          expect(clicks.single['y'], inInclusiveRange(380, 440));
        }
        expect(said, speaks ? isNotEmpty : isEmpty);
      },
      skip: dir == null,
      timeout: const Timeout(Duration(seconds: 70)),
    );
  }
}
