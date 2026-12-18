import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/auth/auth.dart';
import 'package:woi/core/settings/settings.dart';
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
  _Rig({this.model = 'gpt-live-1.2', this.toolResult}) {
    backend = LiveWebRtcBackend(
      transportFactory: () => FakeLiveTransport(),
      sideband: server.connect,
      createCall: server.createCall,
      delegationModelFactory: (_) => planner,
      toolRunner: (id, name, args) async {
        tools.add((name, args));
        if (name == 'take_screenshot') picture(9);
        return await toolResult?.call(name) ?? '{"ok":true}';
      },
    );
    sub = backend.events.listen(events.add);
  }
  final String model;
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
      credentials: _credentials,
      phone: false,
    ),
  );

  void picture(int byte) =>
      backend.sendImage(Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, byte]), note: 'Image is 1920x1080.');

  void push(Map<String, Object?> event) => socket.push({...event, 'event_id': 'evt_${++_event}'});
  void heard(String words) =>
      push({'type': 'session.input_transcript.delta', 'delta': ' $words', 'start_ms': 100, 'end_ms': 300});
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
    expect(responses['model'], kLiveScreenModel);
    expect([for (final t in responses['tools'] as List) (t as Map)['name']], ['click_screen', 'take_screenshot']);
    expect(rig.socket.uri.path, endsWith('/live/sessions/rtc_test1/attach'));
    await rig.dispose();
  });

  test('1.1 keeps the older Codex call', () async {
    final rig = _Rig(model: 'gpt-live-1.1');
    await rig.connect();
    final (uri, _, body) = rig.server.calls.single;
    expect(uri.path, '/backend-api/codex/realtime/calls');
    expect((body['session']! as Map)['delegation'], {'type': 'client'});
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
    expect(rig.tools.single.$1, 'click_screen');
    expect(jsonEncode(rig.tools.single.$2), allOf(contains('930'), contains('411')));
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
    expect(rig.tools.map((t) => t.$1), ['take_screenshot', 'click_screen']);
    expect(rig.outputs['c2']!['ok'], true);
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
}
