import 'dart:async';

/// What one request to a model cost: how long its body (with images) took to
/// reach the server, when the first answer came back, and the whole.
class RequestTiming {
  const RequestTiming({
    required this.model,
    this.effort,
    this.purpose,
    this.connect,
    this.send,
    this.firstReply,
    this.total,
    this.bytes = 0,
    this.imageBytes = 0,
    this.early = false,
    this.failed = false,
  });

  final String model;

  /// Thinking level of the request, if it set one.
  final String? effort;

  /// Null: the request of a tool. [chose]: the one that decided on the call.
  final String? purpose;
  static const chose = 'choose';

  /// Opening a new connection; null when one was open already.
  final Duration? connect;

  /// Until the server confirmed the last byte; null when it cannot be told.
  final Duration? send;

  /// From the start of the request to the first output of the model.
  final Duration? firstReply;

  /// From the start of the request to its end, or to the complete tool call.
  final Duration? total;

  /// Size of the request body, and how much of it are images.
  final int bytes, imageBytes;

  /// The data was sent ahead, so the answer did not wait for it.
  final bool early;
  final bool failed;

  RequestTiming copyWith({String? model, String? effort, String? purpose}) => RequestTiming(
    model: model ?? this.model,
    effort: effort ?? this.effort,
    purpose: purpose ?? this.purpose,
    connect: connect,
    send: send,
    firstReply: firstReply,
    total: total,
    bytes: bytes,
    imageBytes: imageBytes,
    early: early,
    failed: failed,
  );

  Map<String, Object?> toJson() => {
    'model': model,
    'reasoning': ?effort,
    'for': ?purpose,
    'connect_ms': ?connect?.inMilliseconds,
    'send_ms': ?send?.inMilliseconds,
    'first_reply_ms': ?firstReply?.inMilliseconds,
    'total_ms': ?total?.inMilliseconds,
    'bytes': bytes,
    if (imageBytes > 0) 'image_bytes': imageBytes,
    if (early) 'early': true,
    if (failed) 'failed': true,
  };

  static RequestTiming? fromJson(Object? json) {
    if (json is! Map) return null;
    Duration? ms(String key) => json[key] is num ? Duration(milliseconds: (json[key]! as num).toInt()) : null;
    int size(String key) => json[key] is num ? (json[key]! as num).toInt() : 0;
    String? text(String key) => json[key] is String ? json[key]! as String : null;
    return RequestTiming(
      model: text('model') ?? '',
      effort: text('reasoning'),
      purpose: text('for'),
      connect: ms('connect_ms'),
      send: ms('send_ms'),
      firstReply: ms('first_reply_ms'),
      total: ms('total_ms'),
      bytes: size('bytes'),
      imageBytes: size('image_bytes'),
      early: json['early'] == true,
      failed: json['failed'] == true,
    );
  }

  static List<RequestTiming> listFromJson(Object? json) =>
      json is List ? [for (final item in json) ?fromJson(item)] : [];

  static final _collector = Object();

  /// Runs [body] and passes on the timing of every model request made in it,
  /// however deep. A surrounding [collect] receives them too.
  static Future<T> collect<T>(Future<T> Function() body, void Function(RequestTiming timing) onRequest) {
    final outer = Zone.current[_collector] as void Function(RequestTiming)?;
    return runZoned(
      body,
      zoneValues: {
        _collector: (RequestTiming timing) {
          onRequest(timing);
          outer?.call(timing);
        },
      },
    );
  }

  static void report(RequestTiming timing) => (Zone.current[_collector] as void Function(RequestTiming)?)?.call(timing);

  /// Characters of the images inside a request body.
  static int imageBytesIn(Object? value) => switch (value) {
    final String text => text.startsWith('data:image/') ? text.length : 0,
    final List<Object?> list => list.fold(0, (sum, item) => sum + imageBytesIn(item)),
    final Map<Object?, Object?> map => map.values.fold(0, (sum, item) => sum + imageBytesIn(item)),
    _ => 0,
  };
}
