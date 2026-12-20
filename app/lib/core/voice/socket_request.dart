import 'dart:async';

import '../net/realtime_socket.dart';
import '../responses/request_timing.dart';

/// Times one request to a model inside an open socket: everything sent since
/// its last answer, and the answer.
class SocketRequest {
  int _bytes = 0, _imageBytes = 0;
  Duration? _sent, _first;
  final _answer = Stopwatch();
  bool _early = false;

  /// Counts a [message] that [send] sends with [item] inside.
  void add(String message, Object? item) {
    _bytes += message.length;
    _imageBytes += RequestTiming.imageBytesIn(item);
  }

  /// Runs [send] and finds out when all of it has reached the server.
  void sending(RealtimeSocket? socket, void Function() send) {
    final meter = socket is MeasuredSocket ? (socket as MeasuredSocket).upload : null;
    final mark = meter?.mark();
    final watch = Stopwatch()..start();
    final images = _imageBytes;
    send();
    if (meter == null || mark == null) return;
    final before = watch.elapsed;
    // Compression shrinks an image's text by a quarter, not more.
    unawaited(
      meter.uploaded(mark, atLeast: (_imageBytes - images) * 7 ~/ 10).then((took) {
        if (took == null) return;
        final all = before + took;
        if (_sent == null || all > _sent!) _sent = all;
      }),
    );
  }

  /// The model starts now; [early]: with what was sent before by itself.
  void begin({bool early = false}) {
    _early = early;
    _first = null;
    _answer
      ..reset()
      ..start();
  }

  bool get begun => _answer.isRunning;

  /// The model's first output arrived.
  void answered() => _first ??= _answer.elapsed;

  RequestTiming timing(String? model) => RequestTiming(
    model: model ?? '',
    send: _bytes == 0 ? null : _sent,
    firstReply: _first,
    total: _answer.elapsed,
    bytes: _bytes,
    imageBytes: _imageBytes,
    early: _early && _bytes > 0,
  );
}
