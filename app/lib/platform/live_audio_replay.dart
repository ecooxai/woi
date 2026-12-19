import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../core/voice/live_audio_replay.dart';

/// The native delay line (Android: WoiBridge, Linux: runner/live_replay.cc).
class NativeLiveAudioReplay implements LiveAudioReplay {
  NativeLiveAudioReplay(this.channel);

  /// Null on platforms without one.
  static NativeLiveAudioReplay? forPlatform() {
    if (Platform.isAndroid) return NativeLiveAudioReplay(const MethodChannel('woi/android'));
    if (Platform.isLinux) return NativeLiveAudioReplay(const MethodChannel('woi/live_audio'));
    return null;
  }

  final MethodChannel channel;

  @override
  Future<bool> begin() async {
    try {
      return await channel.invokeMethod<bool>('liveReplayBegin') ?? false;
    } catch (e) {
      debugPrint('live replay unavailable: $e');
      return false;
    }
  }

  @override
  Future<int> push(Uint8List pcm16) async => await channel.invokeMethod<int>('liveReplayPush', pcm16) ?? -1;

  @override
  Future<void> handover({required int keepMs}) => channel.invokeMethod<void>('liveReplayHandover', {'keepMs': keepMs});

  @override
  Future<void> play() => channel.invokeMethod<void>('liveReplayPlay');

  @override
  Future<void> end() async {
    try {
      await channel.invokeMethod<void>('liveReplayEnd');
    } catch (e) {
      debugPrint('live replay end failed: $e');
    }
  }
}
