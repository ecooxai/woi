import 'dart:typed_data';

import 'package:woi/core/voice/live_audio_replay.dart';

/// Behaves like the native delay line, without its timing: [sent] is what
/// the call would hear.
class FakeLiveReplay implements LiveAudioReplay {
  FakeLiveReplay({this.available = true});

  bool available;
  bool active = false;
  bool playing = false;
  bool joined = false;
  int begins = 0;
  int ends = 0;
  Object? pushError;
  final sent = <int>[];
  final _queue = <int>[];
  final _tail = <int>[];

  static const _msBytes = 48;

  /// A block from the call's own capture.
  void live(Uint8List pcm) {
    if (!active) return;
    (joined ? _queue : _tail).addAll(pcm);
    _drain();
  }

  void _drain() {
    if (!playing) return;
    sent.addAll(_queue);
    _queue.clear();
  }

  @override
  Future<bool> begin() async {
    begins++;
    if (!available) return false;
    active = true;
    playing = joined = false;
    _queue.clear();
    _tail.clear();
    return true;
  }

  @override
  Future<int> push(Uint8List pcm16) async {
    if (pushError != null) throw pushError!;
    if (!active) return -1;
    _queue.addAll(pcm16);
    _drain();
    return _tail.length ~/ _msBytes;
  }

  @override
  Future<void> handover({required int keepMs}) async {
    if (!active) return;
    final keep = keepMs < 0 ? _tail.length : (keepMs * _msBytes).clamp(0, _tail.length);
    _queue.addAll(_tail.sublist(_tail.length - keep));
    _tail.clear();
    joined = true;
    _drain();
  }

  @override
  Future<void> play() async {
    if (!active) return;
    playing = true;
    _drain();
  }

  @override
  Future<void> end() async {
    ends++;
    active = playing = joined = false;
    _queue.clear();
    _tail.clear();
  }
}
