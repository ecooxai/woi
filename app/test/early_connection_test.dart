import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/net/early_connection.dart';
import 'package:woi/core/net/realtime_socket.dart';
import 'package:woi/core/voice/live_webrtc_backend.dart';

void main() {
  late HttpServer server;
  late Uri uri;
  late List<Socket> opened;

  Future<Socket> open(String host, int port) async {
    final socket = await Socket.connect(host, port);
    opened.add(socket);
    return socket;
  }

  setUp(() async {
    opened = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    uri = Uri.parse('http://127.0.0.1:${server.port}/call');
    server.listen((request) async {
      if (WebSocketTransformer.isUpgradeRequest(request)) {
        (await WebSocketTransformer.upgrade(request)).add('hello');
        return;
      }
      await request.drain<void>();
      request.response
        ..statusCode = 201
        ..write(request.connectionInfo!.remotePort);
      await request.response.close();
    });
  });
  tearDown(() => server.close(force: true));

  Future<int> get(HttpClient client, Uri uri) async {
    final response = await (await client.getUrl(uri)).close();
    return int.parse(await utf8.decodeStream(response));
  }

  test('the request travels over the connection opened before it', () async {
    final early = EarlyConnection(uri, open: open);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(opened, hasLength(1));
    final port = opened.single.port;
    final client = early.client();
    addTearDown(() => client.close(force: true));
    expect(await get(client, uri), port);
    expect(opened, hasLength(1));
    early.drop();
    expect(await get(client, uri), port, reason: 'a used connection is not dropped');
  });

  test('a retry, an old or a failed early connection opens a new one', () async {
    final early = EarlyConnection(uri, open: open);
    for (var i = 1; i <= 2; i++) {
      final client = early.client();
      await get(client, uri);
      client.close(force: true);
      expect(opened, hasLength(i));
    }

    final old = EarlyConnection(uri, open: open, maxIdle: Duration.zero);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final stale = opened.last.port;
    final client = old.client();
    addTearDown(() => client.close(force: true));
    expect(await get(client, uri), isNot(stale));

    var tries = 0;
    final failing = EarlyConnection(
      uri,
      open: (host, port) => ++tries == 1 ? Future.error(const SocketException('no route')) : open(host, port),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final second = failing.client();
    addTearDown(() => second.close(force: true));
    await get(second, uri);
    expect(tries, 2);
  });

  test('an unused connection is closed', () async {
    final raw = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(raw.close);
    final closed = raw.first.then((s) => s.drain<void>().catchError((Object _) {}));
    final early = EarlyConnection(Uri.parse('http://127.0.0.1:${raw.port}'), open: open);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    early.drop();
    await closed.timeout(const Duration(seconds: 2));
  });

  test('the live call and its control socket use theirs', () async {
    final call = EarlyConnection(uri, open: open);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await expectLater(
      createLiveCallHttp(uri, const {}, const {}, early: call),
      throwsA(anything),
      reason: 'the fixture answers without a call id',
    );
    expect(opened, hasLength(1));

    final ws = uri.replace(scheme: 'ws');
    final side = EarlyConnection(ws, open: open);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final socket = await IoRealtimeSocket.connect(ws, const {}, pingInterval: null, client: side.client());
    expect(await socket.messages.first, 'hello');
    await socket.close();
    expect(opened, hasLength(2));
  });

  test('a plain address is opened without encryption by default', () async {
    final early = EarlyConnection(uri);
    final client = early.client();
    addTearDown(() => client.close(force: true));
    expect(await get(client, uri), greaterThan(0));
  });

  test('a wss address without a port uses 443, early and on a retry', () async {
    final asked = <String>[];
    // The fixture speaks plain HTTP: only the address is looked at here.
    final early = EarlyConnection(
      Uri.parse('wss://example.invalid/v1/live'),
      open: (host, port) {
        asked.add('$host:$port');
        return Socket.connect(InternetAddress.loopbackIPv4, server.port);
      },
    );
    for (var i = 1; i <= 2; i++) {
      final socket = await IoRealtimeSocket.connect(
        Uri.parse('wss://example.invalid/v1/live/call'),
        const {},
        pingInterval: null,
        client: early.client(),
      );
      expect(await socket.messages.first, 'hello');
      await socket.close();
      expect(asked, List.filled(i, 'example.invalid:443'));
    }
  });
}
