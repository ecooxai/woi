import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'early_connection.dart';
import 'upload_meter.dart';

/// Minimal text WebSocket used by the realtime backend; faked in tests.
abstract class RealtimeSocket {
  /// Incoming text frames. Completes when the socket closes.
  Stream<String> get messages;

  void send(String text);

  Future<void> close([int? code, String? reason]);

  /// Close code once closed (null while open or when unknown).
  int? get closeCode;
  String? get closeReason;
}

/// Opens a [RealtimeSocket]; throws on handshake failure.
typedef RealtimeConnector = Future<RealtimeSocket> Function(Uri uri, Map<String, String> headers);

/// A [RealtimeSocket] that can tell when sent messages reached the server.
abstract class MeasuredSocket {
  UploadMeter? get upload;
}

/// dart:io implementation.
class IoRealtimeSocket implements RealtimeSocket, MeasuredSocket {
  IoRealtimeSocket._(this._ws, this.upload)
    : messages = _ws.where((m) => m is String).cast<String>().asBroadcastStream();

  final WebSocket _ws;

  @override
  final UploadMeter? upload;

  @override
  final Stream<String> messages;

  static Future<RealtimeSocket> connect(
    Uri uri,
    Map<String, String> headers, {
    Duration timeout = const Duration(seconds: 15),
    Duration? pingInterval = const Duration(seconds: 20),
    EarlyConnection? early,
  }) async {
    final sw = Stopwatch()..start();
    final connection = early ?? EarlyConnection(uri);
    final ws = await WebSocket.connect(
      uri.toString(),
      headers: headers,
      customClient: connection.client(),
    ).timeout(timeout);
    debugPrint('[realtime] connect phase: dns+tcp+tls+ws upgrade ${sw.elapsedMilliseconds} ms');
    ws.pingInterval = pingInterval;
    final socket = connection.used;
    return IoRealtimeSocket._(ws, socket == null ? null : UploadMeter.socket(socket));
  }

  @override
  void send(String text) {
    if (_ws.readyState == WebSocket.open) _ws.add(text);
  }

  @override
  Future<void> close([int? code, String? reason]) => _ws.close(code ?? WebSocketStatus.normalClosure, reason);

  @override
  int? get closeCode => _ws.closeCode;
  @override
  String? get closeReason => _ws.closeReason;
}
