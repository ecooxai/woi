import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../platform/screen_clip_recorder.dart';
import '../models/message.dart';
import '../storage/history_store.dart';
import '../voice/live_rtc_transport.dart' show kScreenVideoFps, kScreenVideoHeight;

/// Puts the screen video the model got during a turn on the user's message.
/// Records from the request until Woi is done with it, and only while the
/// screen is being sent; nothing runs between turns.
class TurnScreenClips {
  TurnScreenClips({
    required this.recorder,
    required this.store,
    required this.kbps,
    required this.sending,
    required this.idle,
    required this.onClip,
  });

  final ScreenClipRecorder recorder;
  final HistoryStore store;
  final int Function() kbps;

  /// Whether the model is getting the screen right now.
  final bool Function() sending;

  /// Whether no turn is in progress.
  final bool Function() idle;
  final void Function(Conversation conversation) onClip;

  static const _tick = Duration(milliseconds: 250);

  /// How long nothing may happen before the turn counts as over.
  static const _quietTicks = 6;

  _Turn? _turn;
  Timer? _timer;
  int _quiet = 0;
  final Set<Future<void>> _ending = {};

  /// A turn continued after a pause keeps its running clip.
  void begin(Conversation conversation, Message message) {
    _quiet = 0;
    if (identical(_turn?.message, message)) return;
    end();
    if (message.video != null) return;
    _turn = _Turn(conversation, message);
    _timer = Timer.periodic(_tick, (_) => _check());
    _check();
  }

  void _check() {
    final turn = _turn;
    if (turn == null) return;
    _quiet = idle() ? _quiet + 1 : 0;
    if (_quiet >= _quietTicks || !turn.wanted) return end();
    if (turn.recording == null) {
      // The video may start a moment after the turn that woke the session.
      if (sending()) turn.recording = _start(turn.message.id);
    } else if (!sending()) {
      end();
    }
  }

  ({Future<ScreenClipRecording?> started, int kbps})? _start(String id) {
    final limit = kbps();
    final started = recorder.start(
      basePath: p.join(store.paths.videosDir, id),
      fps: kScreenVideoFps,
      maxHeight: kScreenVideoHeight,
      kbps: limit,
    );
    return (
      started: started.catchError((Object e) {
        debugPrint('screen clip: $e');
        return null;
      }),
      kbps: limit,
    );
  }

  /// Ends the current turn's clip; it lands on its message when written.
  void end() {
    _timer?.cancel();
    _timer = null;
    _quiet = 0;
    final turn = _turn;
    _turn = null;
    if (turn?.recording == null) return;
    late final Future<void> done;
    done = _finish(turn!).whenComplete(() => _ending.remove(done));
    _ending.add(done);
  }

  /// Ends the clip and waits until every clip is on its message.
  Future<void> close() {
    end();
    return Future.wait([..._ending]);
  }

  Future<void> _finish(_Turn turn) async {
    final (:started, :kbps) = turn.recording!;
    try {
      final recording = await started;
      if (recording == null) return;
      if (!turn.wanted) return await recording.discard();
      final clip = await recording.stop();
      if (clip == null) return;
      if (!turn.wanted || store.isDeleted(turn.conversation.id)) {
        for (final path in [clip.path, ?clip.poster]) {
          await File(path).delete();
        }
        return;
      }
      turn.message.video = VideoClip(
        path: clip.path,
        poster: clip.poster,
        durationMs: clip.duration.inMilliseconds,
        width: clip.width,
        height: clip.height,
        fps: kScreenVideoFps,
        kbps: kbps,
      );
      onClip(turn.conversation);
    } catch (e) {
      debugPrint('screen clip: $e');
    }
  }
}

class _Turn {
  _Turn(this.conversation, this.message);
  final Conversation conversation;
  final Message message;
  ({Future<ScreenClipRecording?> started, int kbps})? recording;

  /// False once the message was dropped (Woi heard itself).
  bool get wanted => conversation.messages.contains(message);
}
