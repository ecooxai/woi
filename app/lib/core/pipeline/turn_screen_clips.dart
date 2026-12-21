import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../platform/screen_clip_recorder.dart';
import '../models/message.dart';
import '../storage/history_store.dart';

/// Puts the screen video the model got during a turn on the user's message.
/// Records from the request until Woi is done with it, and only while the
/// screen is being sent; nothing runs between turns.
class TurnScreenClips {
  TurnScreenClips({
    required this.recorder,
    required this.store,
    required this.kbps,
    this.height = _ownSize,
    this.fps = _defaultFps,
    required this.sending,
    required this.idle,
    required this.onClip,
  });

  final ScreenClipRecorder recorder;
  final HistoryStore store;
  final int Function() kbps;

  /// The screen video size and frame rate settings, so the clip is what the
  /// model got (see AppSettings.screenVideoHeight / screenVideoFps).
  final int Function() height;
  final int Function() fps;

  static int _ownSize() => 0;
  static int _defaultFps() => 10;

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

  _Recording? _start(String id) {
    final limit = kbps(), rate = fps();
    final started = recorder.start(
      basePath: p.join(store.paths.videosDir, id),
      fps: rate,
      height: height(),
      kbps: limit,
    );
    return (
      started: started.catchError((Object e) {
        debugPrint('screen clip: $e');
        return null;
      }),
      kbps: limit,
      fps: rate,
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
    final (:started, :kbps, :fps) = turn.recording!;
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
      final ms = clip.duration.inMilliseconds;
      final bytes = await File(clip.path).length();
      turn.message.video = VideoClip(
        path: clip.path,
        poster: clip.poster,
        durationMs: ms,
        width: clip.width,
        height: clip.height,
        fps: fps,
        kbps: kbps,
        avgKbps: ms > 0 ? (bytes * 8 / ms).round() : null,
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
  _Recording? recording;

  /// False once the message was dropped (Woi heard itself).
  bool get wanted => conversation.messages.contains(message);
}

typedef _Recording = ({Future<ScreenClipRecording?> started, int kbps, int fps});
