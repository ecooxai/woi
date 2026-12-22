import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/auth/auth.dart';
import 'package:woi/core/prompts.dart';
import 'package:woi/core/settings/settings.dart' show LivePointerControl;
import 'package:woi/core/voice/context_sync.dart';
import 'package:woi/core/voice/live_webrtc_backend.dart';
import 'package:woi/core/voice/voice_backend.dart';

import 'fakes/live_fakes.dart';

const _credentials = Credentials(mode: AuthMode.codex, bearerToken: 'synthetic-token', accountId: 'synthetic-account');
ToolSpec _spec(String name) => ToolSpec(name: name, description: name, parameters: const {'type': 'object'});

Future<void> _wait(bool Function() ready) async {
  for (var i = 0; i < 400; i++) {
    if (ready()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('expected live event did not arrive');
}

class _Rig {
  _Rig({
    this.model = 'gpt-live-1.2',
    this.toolResult,
    this.key,
    this.keyLogin = false,
    this.textModel = true,
    LivePointerControl control = LivePointerControl.textModel,
    String Function()? recent,
    bool captures = true,
    bool toChat = false,
    Duration look = const Duration(milliseconds: 20),
  }) {
    backend = LiveWebRtcBackend(
      swapQuiet: const Duration(milliseconds: 60),
      transportFactory: () {
        if (key == null) return FakeLiveTransport();
        final t = FakeVideoTransport(captures: captures);
        screens.add(t);
        return t;
      },
      sessionCredentials: key == null || keyLogin
          ? null
          : () async => Credentials(mode: AuthMode.apiKey, bearerToken: key!),
      sessionModel: 'gpt-6-sol',
      textModel: textModel,
      pointerControl: control,
      recentConversation: recent,
      sideband: server.connect,
      createCall: server.createCall,
      delegationModelFactory: (_) => planner,
      toolRunner: toChat
          ? null
          : (id, name, args) async {
              tools.add((name, args));
              if (name == 'take_screenshot') picture(9);
              return await toolResult?.call(name) ?? '{"ok":true}';
            },
    )..lookAfterInput = look;
    sub = backend.events.listen((e) {
      events.add(e);
      if (e is ToolCall) {
        if (e.name == 'take_screenshot') picture(9);
        backend.sendToolResult(e.callId, '{"ok":true}');
      }
    });
  }
  final String model;
  final bool textModel;

  /// API key for the session; also gives it a transport with screen video.
  final String? key;

  /// The key is the user's only login.
  final bool keyLogin;
  final screens = <FakeVideoTransport>[];
  final Future<String>? Function(String name)? toolResult;
  final server = FakeLiveServer();
  final planner = FakeDelegationModel([]);
  final tools = <(String, Object?)>[];
  final events = <BackendEvent>[];
  late final LiveWebRtcBackend backend;
  late final StreamSubscription<BackendEvent> sub;
  int _event = 0;
  FakeSideband get socket => server.socket;

  Future<void> connect() => backend.connect(
    SessionConfig(
      model: model,
      voice: 'cove',
      instructions: 'Be brief.',
      tools: [_spec('click_screen'), _spec('take_screenshot'), _spec('control_pointer')],
      credentials: keyLogin ? Credentials(mode: AuthMode.apiKey, bearerToken: key!) : _credentials,
      phone: false,
    ),
  );

  void picture(int byte) =>
      backend.sendImage(Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, byte]), note: 'Image is 1920x1080.');

  void push(Map<String, Object?> event) => socket.push({...event, 'event_id': 'evt_${++_event}'});
  void heard(String words) =>
      push({'type': 'session.input_transcript.delta', 'delta': ' $words', 'start_ms': 100, 'end_ms': 300});
  void said(String words) =>
      push({'type': 'session.output_transcript.delta', 'delta': ' $words', 'start_ms': 400, 'end_ms': 600});
  void saidExactly(String words) =>
      push({'type': 'session.output_transcript.delta', 'delta': words, 'start_ms': 400, 'end_ms': 600});
  List<String> get captions => [for (final e in events.whereType<AssistantTranscriptDelta>()) e.text.trim()];
  void delegate(String id) => push({
    'type': 'session.delegation.created',
    'offset_ms': 300,
    'delegation': {'id': id, 'type': 'delegation', 'target': 'responses'},
  });
  void response(String id, String type, [Map<String, Object?> more = const {}]) => push({
    'type': 'response.event',
    'delegation_id': id,
    'event': {'type': type, ...more},
  });
  void calls(String id, List<(String, String, Map<String, Object?>)> calls) {
    for (final (callId, name, args) in calls) {
      response(id, 'response.output_item.done', {
        'item': {'type': 'function_call', 'call_id': callId, 'name': name, 'arguments': jsonEncode(args)},
      });
    }
    response(id, 'response.completed', {'response': <String, Object?>{}});
  }

  void answer(String id, String text) {
    response(id, 'response.output_item.done', {
      'item': {
        'type': 'message',
        'content': [
          {'type': 'output_text', 'text': text},
        ],
      },
    });
    response(id, 'response.completed', {'response': <String, Object?>{}});
  }

  List<Map<String, Object?>> get items => [
    for (final e in socket.ofType('response.item.create')) (e['item']! as Map).cast<String, Object?>(),
  ];
  List<Map<String, Object?>> get pictures => items.where((i) => jsonEncode(i).contains('input_image')).toList();
  Map<String, Map<String, Object?>> get outputs => {
    for (final i in items)
      if (i['type'] == 'function_call_output')
        i['call_id']! as String: (jsonDecode(i['output']! as String) as Map).cast<String, Object?>(),
  };
  int get continues => socket.ofType('response.create').length;

  Future<void> dispose() async {
    await backend.close();
    await sub.cancel();
  }
}

void main() {
  test("1.2's own model gets the recent conversation", () async {
    final rig = _Rig(recent: () => 'User: there are seventeen apples in the box');
    await rig.connect();
    final session = rig.server.calls.single.$3['session']! as Map;
    final responses = (session['delegation'] as Map)['responses'] as Map;
    expect(
      responses['instructions'],
      contains('$kRecentConversationNote\nUser: there are seventeen apples in the box'),
    );
    await rig.dispose();
  });

  test('1.2 opens a live/sessions call whose own model gets the app tools', () async {
    final rig = _Rig();
    await rig.connect();
    final (uri, headers, body) = rig.server.calls.single;
    expect(uri.path, '/backend-api/codex/live/sessions');
    expect(headers.keys.map((k) => k.toLowerCase()), isNot(contains('openai-alpha')));
    expect(body.keys, unorderedEquals(['session', 'transport']));
    expect((body['transport']! as Map)['type'], 'webrtc');
    final session = body['session']! as Map;
    expect(session['model'], 'gpt-live-1.2');
    expect(session['audio'], {
      'output': {'voice': 'cove'},
    });
    final responses = (session['delegation'] as Map)['responses'] as Map;
    expect(responses['model'], 'gpt-6-sol');
    expect(session['instructions'], isNot(contains(kLiveScreenVideoNote)));
    expect(session['speech_eagerness'], 'high');
    expect(responses['service_tier'], 'priority');
    expect(
      [for (final t in responses['tools'] as List) (t as Map)['name']],
      ['click_screen', 'take_screenshot', 'control_pointer'],
    );
    expect(rig.socket.uri.path, endsWith('/live/sessions/rtc_test1/attach'));
    await rig.dispose();
  });

  test('a refused speed option is left out and the session still opens', () async {
    final rig = _Rig();
    rig.server.refuse = (body) => jsonEncode(body).contains('service_tier') ? 'Unsupported: service_tier' : null;
    await rig.connect();
    Map session(int i) => rig.server.calls[i].$3['session']! as Map;
    expect(rig.server.calls, hasLength(2));
    expect(session(1)['speech_eagerness'], 'high');
    expect(((session(1)['delegation'] as Map)['responses'] as Map).containsKey('service_tier'), isFalse);
    await rig.dispose();
  });

  test('another rejection is reported after one retry', () async {
    final rig = _Rig();
    rig.server.refuse = (_) => 'model not available';
    await expectLater(rig.connect(), throwsA(isA<LiveCallException>()));
    expect(rig.server.calls, hasLength(2));
    await rig.dispose();
  });

  test('with an API key the session opens on the public API and gets the screen as video', () async {
    final rig = _Rig(key: 'synthetic-key-a');
    await rig.connect();
    final (uri, headers, body) = rig.server.calls.single;
    expect('$uri', 'https://api.openai.com/v1/live/sessions');
    expect(headers, {'Authorization': 'Bearer synthetic-key-a'});
    expect(rig.socket.headers, headers);
    final session = body['session']! as Map;
    expect(session['audio'], {
      'output': {'voice': 'marin'},
    }, reason: 'the server denies a key the voices of the login');
    expect(session['instructions'], allOf(startsWith('Be brief.'), endsWith(kLiveScreenVideoNote)));
    final responses = (session['delegation'] as Map)['responses'] as Map;
    expect(responses['model'], 'gpt-6-sol');
    expect(responses['instructions'], endsWith(liveScreenFramesNote((width: 960, height: 540))));
    expect(responses['instructions'], contains('which is 960 x 540 pixels'));
    // The text model sees the video too: points in pixels of the frame, no screenshots.
    final tools = responses['tools'] as List;
    expect(jsonEncode(tools), isNot(contains('take_screenshot')));
    final click = tools.first as Map;
    expect((click['parameters'] as Map)['required'], containsAll(['image_width', 'image_height']));
    final props = (click['parameters'] as Map)['properties'] as Map;
    expect((props['image_width'] as Map)['enum'], [960]);
    expect((props['image_height'] as Map)['enum'], [540]);
    expect(rig.screens.single.shares, [true]);
    expect(rig.backend.sendsScreenVideo, isTrue);
    expect(rig.backend.seesScreenVideo, isTrue);
    rig.picture(1);
    expect(rig.pictures, isEmpty);
    expect(rig.socket.sent.where((e) => '${e['type']}'.endsWith('.append')), isEmpty);
    await rig.dispose();
    expect(rig.screens.single.closed, isTrue);
  });

  test('a new screen size restarts the video and is told to both models in frame pixels', () async {
    final rig = _Rig(key: 'synthetic-key-a');
    await rig.connect();
    rig.backend.screenResized(800, 600, 'The screen resolution changed from 1000x750 to 800x600 pixels.');
    await _wait(() => jsonEncode(rig.socket.sent).contains('800x600'));
    expect(rig.screens.single.resizes, [(800, 600)]);
    final update = rig.socket.ofType('session.update').last;
    expect(update['event_id'], 'woi_tools');
    final tools = ((update['session'] as Map)['delegation'] as Map)['responses'] as Map;
    final props = ((tools['tools'] as List).first as Map)['parameters'] as Map;
    expect(((props['properties'] as Map)['image_width'] as Map)['enum'], [800]);
    expect(((props['properties'] as Map)['image_height'] as Map)['enum'], [600]);
    // A silent note to GPT-Live; delegations get it with their context.
    final note = rig.socket.sent.lastWhere((e) => jsonEncode(e).contains('800x600'));
    expect(note['type'], 'session.thinking.append');
    expect(jsonEncode(note), allOf(contains('from 1000x750 to 800x600'), contains('now 800 x 600 pixels')));
    await rig.dispose();
  });

  test('with the text model off GPT-Live works alone and is told so when it asks for work', () async {
    final rig = _Rig(key: 'synthetic-key-a', textModel: false);
    await rig.connect();
    final session = rig.server.calls.single.$3['session']! as Map;
    expect(session['delegation'], {'type': 'client'});
    expect(session['instructions'], endsWith(kLiveScreenVideoAloneNote));
    expect(rig.screens.single.shares, [true], reason: 'it still sees the screen');
    rig.picture(1);
    rig.heard('Click the blue button.');
    for (var i = 0; i < 2; i++) {
      rig.push({
        'type': 'session.delegation.created',
        'offset_ms': 300,
        'delegation': {'id': 'dlg_1', 'type': 'delegation', 'target': 'client'},
      });
    }
    await _wait(() => rig.socket.ofType('session.commentary.append').isNotEmpty);
    final answer = rig.socket.ofType('session.commentary.append').single;
    expect((answer['delegation_id'], answer['content']), ('dlg_1', kLiveNoBackendNote));
    rig.push({'type': 'session.commentary.appended', 'client_event_id': answer['event_id']});
    rig.backend.sendText('Hello there.');
    await _wait(() => rig.socket.ofType('session.instructions.append').isNotEmpty);
    expect(rig.tools, isEmpty);
    expect(rig.planner.requests, isEmpty);
    expect(rig.socket.sent.where((e) => '${e['type']}'.startsWith('response.')), isEmpty);
    await rig.dispose();
  });

  group('GPT-Live writes its own clicks and typing', () {
    Map<String, Object?> session(_Rig rig) => (rig.server.calls.last.$3['session']! as Map).cast();
    Map<String, Object?> responses(_Rig rig) => ((session(rig)['delegation']! as Map)['responses'] as Map).cast();
    List<String> clicks(_Rig rig) => [
      for (final (name, args) in rig.tools)
        if (name != 'take_screenshot') '$name ${args is String ? args : jsonEncode(args)}',
    ];
    const at = 'pointer {"action":"click","points":[{"x":250,"y":667}],"image_width":1000,"image_height":1000}';

    test('who may act decides the instructions and the tools of the text model', () async {
      for (final control in LivePointerControl.values) {
        final rig = _Rig(key: 'synthetic-key-a', control: control);
        await rig.connect();
        final own = control != LivePointerControl.textModel;
        final text = '${session(rig)['instructions']}';
        expect(text, own ? startsWith(kLiveActionInstructions.trim()) : isNot(contains('pointer click (')));
        expect(
          text,
          control == LivePointerControl.liveOnly
              ? contains('never delegate pointer')
              : isNot(contains('never delegate pointer')),
        );
        expect([
          for (final t in responses(rig)['tools']! as List) (t as Map)['name'],
        ], control == LivePointerControl.liveOnly ? isEmpty : ['click_screen', 'control_pointer']);
        await rig.dispose();
      }
    });

    test('with the ChatGPT login the text model keeps the work', () async {
      final rig = _Rig(control: LivePointerControl.liveOnly);
      await rig.connect();
      expect(session(rig)['instructions'], isNot(contains('pointer click (')));
      expect(jsonEncode(responses(rig)['tools']), contains('click_screen'));
      await rig.dispose();
    });

    test('GPT-Live is told when the screen cannot be shown, and clicks nothing', () async {
      final rig = _Rig(key: 'synthetic-key-a', captures: false, control: LivePointerControl.both);
      await rig.connect();
      await _wait(() => jsonEncode(rig.socket.sent).contains('delegate it.'));
      // Without the video the text model gets its screenshots back.
      expect(rig.backend.seesScreenVideo, isFalse);
      final update = rig.socket.sent.lastWhere((e) => e['type'] == 'session.update');
      expect(jsonEncode(update), contains('take_screenshot'));
      rig.picture(1);
      expect(rig.pictures, hasLength(1));
      rig.heard('Click the blue button.');
      rig.said('pointer click (250,667)');
      await _wait(() => jsonEncode(rig.socket.sent).contains('live view of the screen is off'));
      expect(clicks(rig), isEmpty);
      await rig.dispose();
    });

    test('a click runs before the reply ends, shows as written and is not repeated', () async {
      final rig = _Rig(key: 'synthetic-key-a', control: LivePointerControl.both);
      await rig.connect();
      rig.heard('Click the blue button.');
      for (final piece in ['poi', 'nter click (250', ',66']) {
        rig.saidExactly(piece);
      }
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(clicks(rig), isEmpty, reason: 'the number may go on');
      rig.saidExactly('7)');
      await _wait(() => clicks(rig).isNotEmpty);
      rig.saidExactly(' Done.');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(clicks(rig), [at]);
      expect(
        rig.events.whereType<AssistantTranscriptDelta>().map((e) => e.text).join(),
        'pointer click (250,667) Done.',
      );
      await _wait(() => rig.events.whereType<AssistantTranscriptDone>().isNotEmpty);
      expect(rig.events.whereType<AssistantTranscriptDone>().single.text, 'pointer click (250,667) Done.');
      await rig.dispose();
    });

    test('clicks on several points start as each point comes, a second apart', () async {
      final starts = <DateTime>[];
      final rig = _Rig(
        key: 'synthetic-key-a',
        control: LivePointerControl.liveOnly,
        toolResult: (_) async {
          starts.add(DateTime.now());
          return '{"ok":true}';
        },
      );
      await rig.connect();
      rig.heard('Click both boxes.');
      rig.saidExactly('pointer click (100,200)');
      await _wait(() => starts.isNotEmpty);
      rig.saidExactly(',(300,400)');
      await _wait(() => starts.length == 2);
      final gap = starts[1].difference(starts[0]);
      expect(gap.inMilliseconds, inInclusiveRange(950, 1300));
      expect(
        [for (final c in clicks(rig)) (jsonDecode(c.substring(8)) as Map)['points']],
        [
          [
            {'x': 100, 'y': 200},
          ],
          [
            {'x': 300, 'y': 400},
          ],
        ],
      );
      await rig.dispose();
    });

    test('a long pause in the middle of the numbers is waited out', () async {
      final rig = _Rig(key: 'synthetic-key-a', control: LivePointerControl.both);
      await rig.connect();
      rig.heard('Click the blue button.');
      rig.saidExactly('pointer click (250');
      // Longer than a reply's quiet end (1.2 s).
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(clicks(rig), isEmpty);
      rig.saidExactly(',667)');
      await _wait(() => clicks(rig).isNotEmpty);
      expect(clicks(rig), [at]);
      expect(jsonEncode(rig.socket.sent), isNot(contains('could not be read')));
      await rig.dispose();
    });

    test('an action the text model is also asked for is done once', () async {
      final rig = _Rig(key: 'synthetic-key-a', control: LivePointerControl.both);
      await rig.connect();
      rig.heard('Click the blue button.');
      rig.said('pointer click (250,667)');
      await _wait(() => clicks(rig).isNotEmpty);
      rig.delegate('dlg_1');
      rig.calls('dlg_1', [
        ('call_1', 'click_screen', {'x': 1, 'y': 1}),
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(clicks(rig), [at]);
      expect(rig.captions.join(), 'pointer click (250,667)', reason: 'only the command is shown');
      await rig.dispose();
    });

    test('work that was delegated first is not done by a tag as well', () async {
      final rig = _Rig(key: 'synthetic-key-a', control: LivePointerControl.both);
      await rig.connect();
      rig.heard('Click the blue button.');
      rig.delegate('dlg_1');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      rig.said('pointer click (250,667)');
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(clicks(rig), isEmpty);
      await rig.dispose();
    });

    test('several actions run in order and a failure stops the rest and is told', () async {
      var n = 0;
      final rig = _Rig(
        key: 'synthetic-key-a',
        textModel: false,
        control: LivePointerControl.both,
        toolResult: (name) async {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          return ++n == 2 ? '{"ok":false,"error":"no such place"}' : '{"ok":true}';
        },
      );
      await rig.connect();
      expect(session(rig)['delegation'], {'type': 'client'});
      expect(session(rig)['instructions'], contains(kLiveActionAloneInstructions.trim()));
      rig.heard('Click the field, type hello and press enter.');
      rig.said('pointer click (250,667)\nkeyboard (hello)\nkeyboard enter');
      await _wait(() => rig.socket.ofType('session.instructions.append').isNotEmpty);
      expect([for (final c in clicks(rig)) c.split(' ').first], ['pointer', 'keyboard']);
      expect(jsonEncode(rig.socket.ofType('session.instructions.append')), contains('no such place'));
      rig.said('That did not work.');
      await _wait(() => rig.captions.join(' ').contains('did not work'));
      await rig.dispose();
    });

    test('saying stop leaves out the actions that have not begun', () async {
      final first = Completer<String>();
      final rig = _Rig(key: 'synthetic-key-a', control: LivePointerControl.liveOnly, toolResult: (_) => first.future);
      await rig.connect();
      rig.heard('Click the blue button and type hello.');
      rig.said('pointer click (250,667)\nkeyboard (hello)');
      await _wait(() => clicks(rig).isNotEmpty);
      rig.backend.cancelPendingTools();
      first.complete('{"ok":true}');
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(clicks(rig), [at]);
      await rig.dispose();
    });

    test('a typed request is left to GPT-Live when only it may act', () async {
      for (final (control, own) in [(LivePointerControl.liveOnly, true), (LivePointerControl.both, false)]) {
        final rig = _Rig(key: 'synthetic-key-a', control: control);
        await rig.connect();
        rig.backend.sendText('Click the blue button.');
        await Future<void>.delayed(const Duration(milliseconds: 60));
        if (!own) await _wait(() => clicks(rig).isNotEmpty);
        expect(clicks(rig).isEmpty, own, reason: 'the text model route runs it at once');
        if (own) {
          rig.said('pointer click (250,667)');
          await _wait(() => clicks(rig).isNotEmpty);
          expect(clicks(rig), [at]);
        }
        await rig.dispose();
      }
    });

    test('ordinary text is untouched, also with a smaller-than sign', () async {
      final rig = _Rig(key: 'synthetic-key-a', control: LivePointerControl.both);
      await rig.connect();
      rig.heard('Which is smaller?');
      rig.said('3 < 5, so three.');
      await _wait(() => rig.captions.join(' ').contains('three'));
      expect(rig.captions.join(' '), '3 < 5, so three.');
      expect(clicks(rig), isEmpty);
      await rig.dispose();
    });

    test('the chat shows the action as a tool call of GPT-Live', () async {
      final rig = _Rig(key: 'synthetic-key-a', control: LivePointerControl.both, toChat: true);
      await rig.connect();
      rig.heard('Scroll down a bit.');
      rig.said('pointer scroll (500,500,300)');
      await _wait(() => rig.events.whereType<ToolCall>().isNotEmpty);
      final call = rig.events.whereType<ToolCall>().single;
      expect((call.name, call.caller), ('pointer', null));
      expect(jsonDecode(call.argsJson), allOf(containsPair('action', 'scroll'), containsPair('distance', 300)));
      expect(rig.captions.join(), 'pointer scroll (500,500,300)', reason: 'the chat shows the command');
      await rig.dispose();
    });
  });

  for (final status in [401, 429]) {
    test('a key refused with $status falls back to the login without video', () async {
      final rig = _Rig(key: 'synthetic-key-$status');
      rig.server.refuseStatus = (uri) => uri.host == 'api.openai.com' ? status : null;
      await rig.connect();
      expect([for (final c in rig.server.calls) c.$1.host], ['api.openai.com', 'chatgpt.com']);
      final (_, headers, body) = rig.server.calls.last;
      expect(headers['Authorization'], 'Bearer synthetic-token');
      expect(headers['chatgpt-account-id'], 'synthetic-account');
      expect(rig.socket.headers, headers);
      expect(jsonEncode(body), isNot(contains('as live video')));
      expect((body['session']! as Map)['speech_eagerness'], 'high');
      expect(((body['session']! as Map)['audio'] as Map)['output'], {'voice': 'cove'});
      expect(rig.screens.single.shares.last, isFalse);
      expect(rig.backend.sendsScreenVideo, isFalse);
      final error = rig.events.whereType<BackendError>().single;
      expect((error.code, error.fatal), ('live_key_refused', false));
      expect(error.message, isNot(contains('synthetic')));
      await rig.dispose();
      // A reconnect soon after does not ask with the same key again.
      final again = _Rig(key: 'synthetic-key-$status');
      await again.connect();
      expect(again.server.calls.single.$1.host, 'chatgpt.com');
      expect(again.events.whereType<BackendError>(), isEmpty);
      await again.dispose();
    });
  }

  test('signed in with only an API key, 1.2 opens on the public API', () async {
    final rig = _Rig(key: 'synthetic-key-only', keyLogin: true);
    await rig.connect();
    final (uri, headers, body) = rig.server.calls.single;
    expect((uri.host, headers['Authorization']), ('api.openai.com', 'Bearer synthetic-key-only'));
    expect(headers.keys.map((k) => k.toLowerCase()), isNot(contains('chatgpt-account-id')));
    expect(((body['session']! as Map)['audio'] as Map)['output'], {'voice': 'marin'});
    expect(rig.screens.single.shares, [true]);
    await rig.dispose();
  });

  test('a refused only key is an error each time, never the login', () async {
    for (var i = 0; i < 2; i++) {
      final rig = _Rig(key: 'synthetic-key-only-2', keyLogin: true);
      rig.server.refuseStatus = (_) => 401;
      await expectLater(rig.connect(), throwsA(isA<LiveCallException>()));
      expect(rig.server.calls.single.$1.host, 'api.openai.com');
      await rig.dispose();
    }
    final older = _Rig(model: 'gpt-live-1.1', key: 'synthetic-key-only-3', keyLogin: true);
    await expectLater(older.connect(), throwsStateError);
    expect(older.server.calls, isEmpty);
    await older.dispose();
  });

  test('a server fault on the key is reported, not billed to the login', () async {
    final rig = _Rig(key: 'synthetic-key-b');
    rig.server.refuseStatus = (_) => 503;
    await expectLater(rig.connect(), throwsA(isA<LiveCallException>()));
    expect(rig.server.calls, hasLength(1));
    await rig.dispose();
  });

  test('a replacement session takes over the screen only when it goes live', () async {
    final rig = _Rig(key: 'synthetic-key-d');
    await rig.connect();
    rig.server.autoStart = false;
    final done = rig.backend.applySummary('User is Alice.', recentTurns: 'User: hi');
    await _wait(() => rig.server.sockets.length == 2);
    expect(rig.screens.last.shares, isEmpty);
    rig.socket.push({'type': 'session.started', 'session': <String, Object?>{}});
    expect((await done).method, ContextApplyMethod.reconnected);
    expect(rig.screens.last.shares, [true]);
    await _wait(() => rig.screens.first.closed);
    expect(jsonEncode(rig.server.calls.last.$3), contains('as live video'));
    await rig.dispose();
  });

  test('GPT-Live is told when the screen cannot be captured', () async {
    final rig = _Rig(key: 'synthetic-key-c', captures: false);
    await rig.connect();
    await _wait(() => jsonEncode(rig.socket.sent).contains('live view of the screen is off'));
    await rig.dispose();
  });

  test('1.1 keeps the older Codex call', () async {
    final rig = _Rig(model: 'gpt-live-1.1');
    await rig.connect();
    final (uri, _, body) = rig.server.calls.single;
    expect(uri.path, '/backend-api/codex/realtime/calls');
    expect((body['session']! as Map)['delegation'], {'type': 'client'});
    expect((body['session']! as Map).containsKey('speech_eagerness'), isFalse);
    rig.picture(1);
    expect(rig.items, isEmpty);
    await rig.dispose();
  });

  test('a spoken click uses the point chosen from the queued picture', () async {
    final rig = _Rig();
    await rig.connect();
    rig.picture(1);
    expect(rig.pictures, hasLength(1));
    expect(jsonEncode(rig.pictures.single), contains('Image is 1920x1080.'));
    rig.heard('Click the Save button.');
    rig.delegate('item_1');
    rig.calls('item_1', [
      ('c1', 'click_screen', {'x': 930, 'y': 411}),
    ]);
    await _wait(() => rig.continues == 1);
    expect(rig.tools.map((t) => t.$1), ['click_screen', 'take_screenshot']);
    expect(jsonEncode(rig.tools.first.$2), allOf(contains('930'), contains('411')));
    expect(rig.outputs['c1']!['ok'], true);
    rig.answer('item_1', 'Clicked Save.');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    // GPT-Live speaks the result itself; no second model or append is used.
    expect(rig.planner.requests, isEmpty);
    expect(rig.socket.sent.where((e) => '${e['type']}'.endsWith('.append')), isEmpty);
    expect(rig.events.whereType<BackendError>(), isEmpty);
    await rig.dispose();
  });

  test('a click without a screen picture looks first and does not click', () async {
    final rig = _Rig();
    await rig.connect();
    rig.delegate('item_1');
    rig.calls('item_1', [
      ('c1', 'click_screen', {'x': 5, 'y': 5}),
    ]);
    await _wait(() => rig.continues == 1);
    expect(rig.tools.map((t) => t.$1), ['take_screenshot']);
    expect(rig.outputs['c1']!['ok'], false);
    expect(rig.pictures, hasLength(1));
    rig.calls('item_1', [
      ('c2', 'click_screen', {'x': 40, 'y': 50}),
    ]);
    await _wait(() => rig.continues == 2);
    expect(rig.tools.map((t) => t.$1), ['take_screenshot', 'click_screen', 'take_screenshot']);
    expect(rig.outputs['c2']!['ok'], true);
    await rig.dispose();
  });

  test('with the screen as video the text model clicks from its frames, without screenshots', () async {
    final rig = _Rig(key: 'synthetic-key-a', look: const Duration(milliseconds: 50));
    await rig.connect();
    rig.delegate('item_1');
    rig.calls('item_1', [
      ('c1', 'click_screen', {'x': 480, 'y': 270, 'image_width': 960, 'image_height': 540}),
      ('c2', 'take_screenshot', <String, Object?>{}),
    ]);
    await _wait(() => rig.continues == 1);
    expect(rig.tools.map((t) => t.$1), ['click_screen']);
    expect(rig.outputs['c1']!['ok'], true);
    expect(rig.outputs['c2']!['ok'], false);
    expect(rig.pictures, isEmpty);
    await rig.dispose();
  });

  test('a batch of clicks returns one picture of the screen taken after them', () async {
    const look = Duration(milliseconds: 150);
    final rig = _Rig(look: look);
    await rig.connect();
    rig.picture(1);
    rig.delegate('item_1');
    final sw = Stopwatch()..start();
    rig.calls('item_1', [
      ('c1', 'click_screen', {'x': 1, 'y': 1}),
      ('c2', 'click_screen', {'x': 2, 'y': 2}),
    ]);
    await _wait(() => rig.tools.length == 2);
    // The clicks themselves do not wait for the picture.
    expect(sw.elapsed, lessThan(look));
    await _wait(() => rig.continues == 1);
    expect(sw.elapsed, greaterThanOrEqualTo(look));
    expect(rig.tools.map((t) => t.$1), ['click_screen', 'click_screen', 'take_screenshot']);
    expect(rig.outputs.keys, ['c1', 'c2']);
    expect(rig.pictures, hasLength(2));
    expect(jsonEncode(rig.pictures.last), contains('The screen after these calls.'));
    // The next point may be read from that picture without another look.
    rig.calls('item_1', [
      ('c3', 'click_screen', {'x': 3, 'y': 3}),
    ]);
    await _wait(() => rig.continues == 2);
    expect(rig.outputs['c3']!['ok'], true);
    await rig.dispose();
  });

  test('a failed picture after a click does not fail the click', () async {
    final rig = _Rig(
      toolResult: (n) async => n == 'take_screenshot' ? '{"ok":false,"error":"no screen"}' : '{"ok":true}',
    );
    await rig.connect();
    rig.picture(1);
    rig.delegate('item_1');
    rig.calls('item_1', [
      ('c1', 'click_screen', {'x': 1, 'y': 1}),
    ]);
    await _wait(() => rig.continues == 1);
    expect(rig.outputs['c1']!['ok'], true);
    expect(rig.events.whereType<BackendError>(), isEmpty);
    await rig.dispose();
  });

  test('stop during the wait for the picture ends the request at once', () async {
    final rig = _Rig(look: const Duration(seconds: 30));
    await rig.connect();
    rig.picture(1);
    rig.delegate('item_1');
    rig.calls('item_1', [
      ('c1', 'click_screen', {'x': 1, 'y': 1}),
    ]);
    await _wait(() => rig.tools.length == 1);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    rig.backend.cancelPendingTools();
    await _wait(() => rig.outputs.containsKey('c1'));
    expect(rig.tools.map((t) => t.$1), ['click_screen']);
    await rig.dispose();
  });

  test('a failed click stops the later ones but answers every call', () async {
    final rig = _Rig(toolResult: (_) async => '{"ok":false,"error":"no input"}');
    await rig.connect();
    rig.picture(1);
    rig.delegate('item_1');
    rig.calls('item_1', [
      ('c1', 'click_screen', {'x': 1, 'y': 1}),
      ('c2', 'click_screen', {'x': 2, 'y': 2}),
    ]);
    await _wait(() => rig.continues == 1);
    expect(rig.tools, hasLength(1));
    expect(rig.outputs.keys, ['c1', 'c2']);
    expect(rig.outputs['c2']!['ok'], false);
    await rig.dispose();
  });

  group('a request that GPT-Live delegates twice', () {
    Future<_Rig> clicked() async {
      final rig = _Rig();
      await rig.connect();
      rig.picture(1);
      rig.heard('Click Save.');
      rig.delegate('item_1');
      rig.calls('item_1', [
        ('c1', 'click_screen', {'x': 640, 'y': 400, 'target': 'Save', 'button': 'left'}),
      ]);
      await _wait(() => rig.continues == 1);
      return rig;
    }

    List<String> acted(_Rig rig) => [
      for (final (name, _) in rig.tools)
        if (name != 'take_screenshot') name,
    ];

    for (final finished in [true, false]) {
      test('clicks once${finished ? '' : ', also while the first is still answering'}', () async {
        final rig = await clicked();
        if (finished) {
          rig.answer('item_1', 'Done.');
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        rig.delegate('item_2');
        rig.calls('item_2', [
          ('d1', 'click_screen', {'x': 643, 'y': 398, 'target': 'Save button'}),
        ]);
        await _wait(() => rig.outputs.containsKey('d1'));
        expect(rig.outputs['d1'], allOf(containsPair('ok', true), contains('already_done')));
        expect(acted(rig), ['click_screen']);
        // The model may still insist: it knows the user's words.
        rig.calls('item_2', [
          ('d2', 'click_screen', {'x': 643, 'y': 398}),
        ]);
        await _wait(() => rig.outputs.containsKey('d2'));
        expect(acted(rig), ['click_screen', 'click_screen']);
        await rig.dispose();
      });
    }

    test('but new words, another place and several clicks in one request all act', () async {
      final rig = await clicked();
      rig.calls('item_1', [
        ('c2', 'click_screen', {'x': 640, 'y': 400}),
      ]);
      await _wait(() => rig.continues == 2);
      rig.answer('item_1', 'Done.');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      rig.delegate('item_2');
      rig.calls('item_2', [
        ('d1', 'click_screen', {'x': 640, 'y': 440}),
      ]);
      await _wait(() => rig.outputs.containsKey('d1'));
      rig.heard('Once more.');
      rig.delegate('item_3');
      rig.calls('item_3', [
        ('e1', 'click_screen', {'x': 640, 'y': 440}),
      ]);
      await _wait(() => rig.outputs.containsKey('e1'));
      expect(acted(rig), List.filled(4, 'click_screen'));
      await rig.dispose();
    });
  });

  test('stop answers the open call as cancelled and runs nothing more', () async {
    final gate = Completer<String>();
    final rig = _Rig(toolResult: (_) => gate.future);
    await rig.connect();
    rig.picture(1);
    rig.delegate('item_1');
    rig.calls('item_1', [
      ('c1', 'click_screen', {'x': 1, 'y': 1}),
    ]);
    await _wait(() => rig.tools.length == 1);
    rig.backend.cancelPendingTools();
    gate.complete('{"ok":true}');
    await _wait(() => rig.outputs.containsKey('c1'));
    expect(rig.outputs['c1']!['error'], contains('Cancelled'));
    rig.calls('item_1', [
      ('c2', 'click_screen', {'x': 2, 'y': 2}),
    ]);
    await _wait(() => rig.outputs.containsKey('c2'));
    expect(rig.tools, hasLength(1));
    await rig.dispose();
  });

  test('typed text is an instruction and gets one reply', () async {
    final rig = _Rig();
    await rig.connect();
    rig.backend.sendText('Hello there.');
    await _wait(() => rig.socket.sent.any((e) => '${e['type']}'.endsWith('.append')));
    for (var i = 0; i < rig.socket.sent.length; i++) {
      final e = rig.socket.sent[i];
      if (!'${e['type']}'.endsWith('.append')) continue;
      expect(e['content'], isA<String>());
      expect(e.containsKey('delegation_id'), isTrue);
      rig.push({'type': '${e['type']}ed', 'client_event_id': e['event_id']});
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(rig.socket.ofType('session.instructions.append'), hasLength(1));
    expect(rig.socket.ofType('session.context.append'), isEmpty);
    expect(rig.socket.sent.map((e) => '${e['content']}').join(), contains('Hello there.'));
    await rig.dispose();
  });

  test('a tool call names the model that answered; the look after it names the app', () async {
    final rig = _Rig(toChat: true);
    await rig.connect();
    rig.picture(1);
    rig.heard('Click Save.');
    rig.delegate('d1');
    rig.response('d1', 'response.created', {
      'response': {'model': 'gpt-6-luna'},
    });
    rig.calls('d1', [
      ('c1', 'click_screen', {'x': 5, 'y': 6}),
    ]);
    await _wait(() => rig.continues == 1);
    expect(
      [for (final c in rig.events.whereType<ToolCall>()) (c.name, c.caller)],
      [('click_screen', 'gpt-6-luna'), ('take_screenshot', kToolCallerApp)],
    );
    rig.answer('d1', 'Done.');
    await rig.dispose();
  });

  group('session history limit', () {
    int asked(_Rig rig) => rig.events.whereType<SessionHistoryLarge>().length;
    // What the session's model writes counts too, and is not rate limited as pictures are.
    void fill(_Rig rig, int items, [int size = 5]) {
      for (var i = 0; i < items; i++) {
        rig.response('earlier', 'response.output_item.done', {
          'item': {'type': 'message', 'content': 'x' * size},
        });
      }
    }

    void refuse(_Rig rig) => rig.push({
      'type': 'error',
      'error': {
        'message': 'Backend response input history is limited to 128 items and 4194304 UTF-8 bytes per session.',
      },
    });

    test('item 100 asks once for a new session, which then serves from zero', () async {
      final rig = _Rig();
      await rig.connect();
      fill(rig, 99);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(asked(rig), 0);
      rig.picture(99);
      fill(rig, 1);
      await _wait(() => asked(rig) > 0);
      expect(asked(rig), 1);
      final old = rig.socket;
      final result = await rig.backend.applySummary('User is Alice.', recentTurns: 'User: hi');
      expect(result.method, ContextApplyMethod.reconnected);
      expect(rig.server.calls, hasLength(2));
      expect(jsonEncode(rig.server.calls.last.$3), allOf(contains('User is Alice.'), contains('User: hi')));
      expect(identical(rig.socket, old), isFalse);
      rig.picture(101);
      expect(rig.pictures, isNotEmpty);
      rig.heard('Click Save.');
      rig.delegate('n1');
      rig.calls('n1', [
        ('c1', 'click_screen', {'x': 9, 'y': 4}),
      ]);
      await _wait(() => rig.continues == 1);
      expect(rig.outputs['c1']!['ok'], true);
      expect(asked(rig), 1);
      await rig.dispose();
    });

    test('is asked for again while the old session stays in use', () async {
      final rig = _Rig();
      rig.backend.renewalRetry = const Duration(milliseconds: 30);
      await rig.connect();
      fill(rig, 100);
      await _wait(() => asked(rig) >= 3);
      await rig.dispose();
    });

    test('large pictures count by size and stop before the byte limit', () async {
      final rig = _Rig();
      await rig.connect();
      fill(rig, 2, 1400000);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(asked(rig), 0);
      fill(rig, 1, 400000);
      await _wait(() => asked(rig) == 1);
      rig.backend.sendImage(Uint8List(1200000)..setAll(0, [0x89, 0x50, 0x4e, 0x47]));
      expect(rig.pictures, isEmpty);
      await rig.dispose();
    });

    test('pictures stop near the item limit but results still go', () async {
      final rig = _Rig();
      await rig.connect();
      fill(rig, 120);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      rig.picture(1);
      expect(rig.items, isEmpty);
      rig.delegate('d1');
      rig.calls('d1', [
        ('c1', 'click_screen', {'x': 9, 'y': 4}),
      ]);
      await _wait(() => rig.continues == 1);
      expect(rig.outputs.keys, ['c1']);
      expect(rig.pictures, isEmpty);
      await rig.dispose();
    });

    test('a refusal ends the open request, shows no raw error and allows the swap', () async {
      final rig = _Rig();
      await rig.connect();
      rig.heard('Click Save.');
      rig.delegate('d1');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      refuse(rig);
      refuse(rig);
      await _wait(() => asked(rig) == 1);
      final sent = rig.items.length;
      rig.picture(1);
      expect(rig.items, hasLength(sent));
      final result = await rig.backend.applySummary('').timeout(const Duration(seconds: 4));
      expect(result.method, ContextApplyMethod.reconnected);
      expect(
        rig.events.whereType<BackendError>().where((e) => e.message.contains('input history is limited')),
        isEmpty,
      );
      rig.picture(2);
      expect(rig.pictures, isNotEmpty);
      await rig.dispose();
    });
  });

  group('clicks and typing without a word', () {
    Future<_Rig> start({Future<String>? Function(String name)? toolResult}) async {
      final rig = _Rig(toolResult: toolResult);
      await rig.connect();
      rig.picture(1);
      return rig;
    }

    Future<void> click(_Rig rig, String finalText) async {
      rig.calls('item_1', [
        ('c1', 'click_screen', {'x': 930, 'y': 411}),
      ]);
      await _wait(() => rig.continues == 1);
      rig.answer('item_1', finalText);
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }

    test('the session model is told to act first and thinks as much as set for the text model', () async {
      final rig = await start();
      final responses = (((rig.server.calls.single.$3['session']! as Map)['delegation'] as Map)['responses'] as Map);
      expect(responses['reasoning'], {'effort': 'medium'});
      expect(responses['instructions'], contains('your first output is the tool call'));
      await rig.dispose();
    });

    test('a remark before and after a finished click is swallowed', () async {
      final rig = await start();
      rig.heard('Click the Save button.');
      rig.said('Got it,');
      rig.said('saving now.');
      rig.delegate('item_1');
      await click(rig, 'Done.');
      rig.said('Done.');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(rig.captions, isEmpty);
      await rig.dispose();
    });

    test('a remark while the click runs is swallowed, its answer is not', () async {
      final rig = await start();
      rig.heard('Click Save and tell me what it says.');
      rig.delegate('item_1');
      rig.said('Okay, one moment.');
      await click(rig, 'The button says Save.');
      rig.said('The button says Save.');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(rig.captions, ['The button says Save.']);
      await rig.dispose();
    });

    test('a failed click is spoken', () async {
      final rig = await start(toolResult: (_) async => '{"ok":false,"error":"no input"}');
      rig.heard('Click the Save button.');
      rig.said('Got it.');
      rig.delegate('item_1');
      await click(rig, 'I could not click Save.');
      rig.said('I could not click Save.');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(rig.captions, ['I could not click Save.']);
      await rig.dispose();
    });

    test('a question instead of a click is heard', () async {
      final rig = await start();
      rig.heard('Click the button.');
      rig.said('Which button do you mean?');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(rig.captions, ['Which button do you mean?']);
      await rig.dispose();
    });

    test('a remark that no click follows is shown after a moment', () async {
      final rig = await start();
      rig.heard('Click the button.');
      rig.said('Okay.');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(rig.captions, isEmpty);
      await Future<void>.delayed(LiveWebRtcBackend.ackHold + const Duration(milliseconds: 100));
      final done = [for (final e in rig.events.whereType<AssistantTranscriptDone>()) e.text.trim()];
      expect([...rig.captions, ...done], contains('Okay.'));
      await rig.dispose();
    });

    test('other requests keep their spoken reply', () async {
      final rig = await start();
      rig.heard('What is on my screen?');
      rig.said('Okay, a settings page.');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(rig.captions, ['Okay, a settings page.']);
      await rig.dispose();
    });
  });
}
