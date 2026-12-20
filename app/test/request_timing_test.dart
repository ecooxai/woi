import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/auth/auth.dart';
import 'package:woi/core/models/message.dart';
import 'package:woi/core/net/upload_meter.dart';
import 'package:woi/core/responses/request_timing.dart';
import 'package:woi/core/responses/responses_client.dart';
import 'package:woi/core/voice/socket_request.dart';
import 'package:woi/ui/widgets/request_timings.dart';

void main() {
  // Real requests to a local server, not the canned answers of the test framework.
  setUp(() => HttpOverrides.global = null);

  const chosen = RequestTiming(
    model: 'gpt-6.1-terra',
    effort: 'none',
    purpose: RequestTiming.chose,
    connect: Duration(milliseconds: 290),
    send: Duration(milliseconds: 120),
    firstReply: Duration(milliseconds: 900),
    total: Duration(milliseconds: 1300),
    bytes: 182000,
    imageBytes: 140000,
    early: true,
  );

  test('a timing survives saving, inside its tool call', () {
    final info = ToolCallInfo(callId: 'c', name: 'click_screen', argsJson: '{}', requests: [chosen]);
    final restored = ToolCallInfo.fromJson((jsonDecode(jsonEncode(info.toJson())) as Map).cast<String, dynamic>());
    expect(restored.requests.single.toJson(), chosen.toJson());
    expect(ToolCallInfo(callId: 'c', name: 'x', argsJson: '{}').toJson().containsKey('requests'), isFalse);
    expect(RequestTiming.listFromJson('broken'), isEmpty);
    expect(RequestTiming.listFromJson([3, {}]).single.model, '');
  });

  test('nested collectors both hear a request, separate calls do not mix', () async {
    final outer = <String>[], inner = <String>[], other = <String>[];
    Future<void> request(String model, int ms) async {
      await Future<void>.delayed(Duration(milliseconds: ms));
      RequestTiming.report(RequestTiming(model: model));
    }

    await Future.wait([
      RequestTiming.collect(() async {
        await RequestTiming.collect(() => request('a', 20), (t) => inner.add(t.model));
        await request('b', 1);
      }, (t) => outer.add(t.model)),
      RequestTiming.collect(() => request('c', 10), (t) => other.add(t.model)),
    ]);
    expect(
      [outer, inner, other],
      [
        ['a', 'b'],
        ['a'],
        ['c'],
      ],
    );
    RequestTiming.report(const RequestTiming(model: 'nobody listens'));
  });

  test('a Responses request is timed: upload with image, first reply, total', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var received = 0;
    server.listen((request) async {
      received = (await request.fold<int>(0, (n, chunk) => n + chunk.length));
      final response = request.response..headers.contentType = ContentType('text', 'event-stream');
      response.bufferOutput = false;
      void event(Map<String, Object?> e) => response.write('event: ${e['type']}\ndata: ${jsonEncode(e)}\n\n');
      event({'type': 'response.created', 'response': <String, Object?>{}});
      await Future<void>.delayed(const Duration(milliseconds: 120));
      event({
        'type': 'response.output_item.done',
        'item': {'type': 'function_call', 'call_id': 'c1', 'name': 'click_screen', 'arguments': '{}'},
      });
      await Future<void>.delayed(const Duration(milliseconds: 120));
      event({
        'type': 'response.completed',
        'response': {'status': 'completed', 'output': <Object?>[]},
      });
      await response.close();
    });
    final client = ResponsesClient(
      credentials: () async => const Credentials(mode: AuthMode.apiKey, bearerToken: 'synthetic'),
      apiKeyEndpoint: Uri.parse('http://127.0.0.1:${server.port}/'),
      reuseConnections: true,
    );
    addTearDown(client.close);
    final image = 'data:image/jpeg;base64,${'A' * 300000}';
    final timings = <RequestTiming>[];
    final calls = <FunctionCallItem>[];
    Future<void> ask() => RequestTiming.collect(
      () => client.create(
        model: 'm',
        instructions: '',
        input: [
          {
            'role': 'user',
            'content': [
              {'type': 'input_image', 'image_url': image},
            ],
          },
        ],
        reasoning: const {'effort': 'none'},
        onFunctionCall: calls.add,
      ),
      timings.add,
    );
    await ask();
    // The end of the first answer is read in the background.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await ask();
    final first = timings.first;
    expect((first.model, first.effort, first.failed), ('m', 'none', false));
    expect((first.bytes, first.imageBytes), (received, image.length));
    expect(first.firstReply!.inMilliseconds, greaterThanOrEqualTo(110), reason: '"created" is no reply yet');
    expect(first.total!, greaterThan(first.firstReply! + const Duration(milliseconds: 100)));
    expect(calls.first.timing!.total!, lessThan(first.total!), reason: 'a call counts until it is complete');
    expect((first.connect == null, timings.last.connect), (false, null), reason: 'the connection is reused');
    if (Platform.isLinux) {
      expect(first.send, isNotNull);
      expect(first.send!, lessThan(first.firstReply!));
      expect(timings.last.send, isNotNull);
    }
  });

  test('a refused request is reported as failed', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      await request.drain<void>();
      request.response.statusCode = 400;
      await request.response.close();
    });
    final client = ResponsesClient(
      credentials: () async => const Credentials(mode: AuthMode.apiKey, bearerToken: 'synthetic'),
      apiKeyEndpoint: Uri.parse('http://127.0.0.1:${server.port}/'),
    );
    final timings = <RequestTiming>[];
    await expectLater(
      RequestTiming.collect(() => client.create(model: 'm', instructions: '', input: const []), timings.add),
      throwsA(anything),
    );
    expect(timings.single.failed, isTrue);
  });

  test('the upload ends when the peer confirmed every byte', () async {
    if (!Platform.isLinux) return;
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final got = server.first.then((s) => s.fold<int>(0, (n, chunk) => n + chunk.length));
    final socket = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
    final meter = UploadMeter.socket(socket);
    final mark = meter.mark()!;
    socket.add(List.filled(200000, 1));
    expect(await meter.uploaded(mark, bytes: 200000), isNotNull);
    final second = meter.mark()!;
    socket.add(List.filled(50000, 1));
    expect(await meter.uploaded(second, atLeast: 40000), isNotNull, reason: 'size on the wire not known');
    await socket.close();
    expect(await got, 250000);
    socket.destroy();
  });

  test('a request inside an open socket counts what was sent for it', () async {
    final request = SocketRequest()
      ..add('x' * 100, {'image_url': 'data:image/jpeg;base64,AAAA'})
      ..sending(null, () {});
    expect(request.begun, isFalse);
    request.begin(early: true);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    request.answered();
    final first = request.timing('m').firstReply!;
    await Future<void>.delayed(const Duration(milliseconds: 30));
    request.answered();
    final timing = request.timing('m');
    expect((timing.bytes, timing.imageBytes, timing.early, timing.send), (100, 27, true, null));
    expect(timing.firstReply, first);
    expect(timing.total!, greaterThan(first));
  });

  testWidgets('every request and the whole time are written out', (t) async {
    const own = RequestTiming(
      model: 'gpt-6.1-terra',
      effort: 'none',
      send: Duration(milliseconds: 80),
      firstReply: Duration(milliseconds: 700),
      total: Duration(milliseconds: 750),
      bytes: 1500000,
    );
    await t.pumpWidget(
      const MaterialApp(
        home: RequestTimings(requests: [chosen, own], ran: Duration(milliseconds: 1000)),
      ),
    );
    expect(
      t.widget<Text>(find.byType(Text)).data,
      'gpt-6.1-terra · none · chose this call\n'
      '  connected 0.29 s · sent 182 KB (image 140 KB) in 0.12 s ahead · first reply 0.90 s · total 1.30 s\n'
      'gpt-6.1-terra · none\n'
      '  sent 1.5 MB in 0.08 s · first reply 0.70 s · total 0.75 s\n'
      'Tool ran  1.00 s\n'
      'Total     2.30 s from request to result',
    );
  });
}
