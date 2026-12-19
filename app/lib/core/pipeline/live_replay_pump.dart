import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../../platform/audio_io.dart';
import '../voice/live_audio_replay.dart';

/// Moves the wake recording into a [LiveAudioReplay]: the audio buffered while
/// connecting, then the platform mic until the call's own capture runs, so the
/// call hears the user from before the first word without a gap.
class LiveReplayPump {
  LiveReplayPump(this.replay);

  final LiveAudioReplay replay;

  /// Live audio joined to the recording: covers the recorder's own latency.
  static const int joinMs = 40;
  static const Duration _poll = Duration(milliseconds: 100);

  MicStream? _mic;
  StreamSubscription<Uint8List>? _sub;
  Timer? _timer;
  final _clock = Stopwatch();
  int _lastChunkMs = 0;
  bool _ended = false;
  bool _joined = false;
  final _micReleased = Completer<void>();

  bool get ended => _ended;

  /// The platform mic still records for the call.
  bool get recording => _mic != null;

  /// Completes when the platform mic is closed (joined, ended or failed).
  Future<void> get micReleased => _micReleased.future;

  /// Whether the platform can replay; from now on the call sends silence.
  Future<bool> begin() async => await replay.begin() && !_ended;

  /// Sends [recorded] and goes on with [mic], which the pump now owns.
  void start(List<Uint8List> recorded, MicStream mic, StreamSubscription<Uint8List> sub) {
    _mic = mic;
    _sub = sub;
    if (_ended) {
      _releaseMic();
      return;
    }
    _clock.start();
    sub.onData((chunk) {
      _lastChunkMs = _clock.elapsedMilliseconds;
      _push(chunk);
    });
    final all = BytesBuilder(copy: false);
    recorded.forEach(all.add);
    // The calls reach the platform in the order they are made.
    _guard(replay.push(all.takeBytes()));
    _guard(replay.play());
    _timer = Timer.periodic(_poll, (_) => _tick());
  }

  void _guard(Future<void> call) => unawaited(call.catchError(_failed));

  void _failed(Object e) {
    if (_ended) return;
    debugPrint('live replay failed: $e');
    end();
  }

  Future<void> _push(Uint8List chunk) async {
    if (_ended || _joined) return;
    try {
      final liveMs = await replay.push(chunk);
      if (_ended || _joined) return;
      if (liveMs < 0) {
        end();
      } else if (liveMs > 0) {
        _join(joinMs);
      }
    } catch (e) {
      _failed(e);
    }
  }

  /// The platform mic went quiet (another recorder took it over): use all the
  /// live audio instead of waiting for the next chunk.
  Future<void> _tick() async {
    final stalled = _clock.elapsedMilliseconds - _lastChunkMs;
    if (stalled < 500) return;
    try {
      final liveMs = await replay.push(Uint8List(0));
      if (_ended || _joined) return;
      if (liveMs < 0) {
        end();
      } else if (liveMs > 600 || stalled > 15000) {
        _join(-1);
      }
    } catch (e) {
      _failed(e);
    }
  }

  void _join(int keepMs) {
    _joined = true;
    _guard(replay.handover(keepMs: keepMs));
    debugPrint('live replay: joined the live microphone after ${_clock.elapsedMilliseconds} ms');
    _releaseMic();
    _timer = Timer.periodic(_poll * 2, (_) => _checkCaughtUp());
  }

  /// Logs when the call hears the user without delay again.
  Future<void> _checkCaughtUp() async {
    try {
      if (await replay.push(Uint8List(0)) >= 0 || _ended || _timer == null) return;
      debugPrint(
        'live replay: caught up after ${_clock.elapsedMilliseconds} ms t=${DateTime.now().millisecondsSinceEpoch}',
      );
    } catch (e) {
      debugPrint('live replay: state unknown: $e');
    }
    _timer?.cancel();
    _timer = null;
  }

  void _releaseMic() {
    _timer?.cancel();
    _timer = null;
    final sub = _sub, mic = _mic;
    _sub = null;
    _mic = null;
    final closing = () async {
      try {
        await sub?.cancel();
        await mic?.close();
      } catch (e) {
        debugPrint('live replay: mic close failed: $e');
      }
      if (!_micReleased.isCompleted) _micReleased.complete();
    }();
    _closing ??= closing;
  }

  Future<void>? _closing;

  /// Stops replaying at once; completes when the platform mic is closed.
  Future<void> end() {
    if (!_ended) {
      _ended = true;
      unawaited(replay.end());
      _releaseMic();
    }
    return _closing ?? Future.value();
  }
}
