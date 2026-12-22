import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../core/voice/live_rtc_transport.dart' show screenVideoScale;
import '../screen_clip_recorder.dart';
import 'exec_util.dart';
import 'linux_screen_capture.dart';

/// X11 recording with ffmpeg, at low priority so the voice call comes first.
class LinuxScreenClipRecorder implements ScreenClipRecorder {
  const LinuxScreenClipRecorder({this.maxLength = const Duration(minutes: 2)});

  /// A longer turn keeps its beginning. Also ends ffmpeg if Woi dies.
  final Duration maxLength;

  @override
  Future<ScreenClipRecording?> start({
    required String basePath,
    required int fps,
    required int height,
    required int kbps,
  }) async {
    final ffmpeg = which('ffmpeg');
    if (ffmpeg == null) return null;
    final dir = Directory(p.dirname(basePath));
    await dir.create(recursive: true);
    await _removeLeftovers(dir);
    final (w, h) = await LinuxScreenCapture.displayGeometry();
    // The same size as the stream the model gets (see screenVideoScale).
    final lines = (h / screenVideoScale(h.toDouble(), height)).round() ~/ 2 * 2;
    final width = (w * lines / h / 2).round() * 2;
    final command = [
      ffmpeg,
      ...['-hide_banner', '-loglevel', 'error'],
      ...['-f', 'x11grab', '-framerate', '$fps', '-video_size', '${w}x$h', '-i', '${x11Display()}+0,0'],
      '-filter_complex',
      '[0:v]scale=$width:$lines,format=yuv420p,split=2[v][p];[p]scale=480:-2[q]',
      ...['-map', '[v]', '-t', '${maxLength.inSeconds}', '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '28'],
      ...['-maxrate', '${kbps}k', '-bufsize', '${kbps * 2}k', '-g', '${fps * 5}', '-threads', '2'],
      ...['-y', '$basePath$_part.mp4'],
      ...['-map', '[q]', '-frames:v', '1', '-update', '1', '-y', '$basePath$_part.jpg'],
    ];
    final nice = which('nice');
    if (nice != null) command.insertAll(0, [nice, '-n', '10']);
    final process = await Process.start(command.first, command.sublist(1), environment: x11Env());
    return _Recording(process, basePath, width, lines);
  }

  /// Unfinished files of a Woi that was killed while recording.
  Future<void> _removeLeftovers(Directory dir) async {
    final old = DateTime.now().subtract(maxLength * 2);
    try {
      await for (final f in dir.list()) {
        if (f is File && p.basename(f.path).contains('$_part.') && (await f.lastModified()).isBefore(old)) {
          await f.delete();
        }
      }
    } on FileSystemException catch (e) {
      debugPrint('screen clip leftovers: $e');
    }
  }
}

const _part = '.part';

class _Recording implements ScreenClipRecording {
  _Recording(this._process, this._base, this._width, this._height) {
    _watch.start();
    unawaited(_process.stdout.drain<void>());
    _errors = _process.stderr.transform(systemEncoding.decoder).join();
    _exit = _process.exitCode.then((code) {
      _watch.stop();
      return code;
    });
  }

  final Process _process;
  final String _base;
  final int _width, _height;
  final _watch = Stopwatch();
  late final Future<String> _errors;
  late final Future<int> _exit;

  File _file(String suffix) => File('$_base$suffix');

  Future<int> _end() async {
    _watch.stop();
    try {
      _process.stdin.write('q');
      await _process.stdin.close();
    } catch (_) {
      // Already ended at the length limit.
    }
    return _exit.timeout(
      const Duration(seconds: 4),
      onTimeout: () {
        _process.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
  }

  @override
  Future<ScreenClip?> stop() async {
    final code = await _end();
    final video = _file('$_part.mp4'), poster = _file('$_part.jpg');
    if (code != 0 || !await video.exists() || await video.length() == 0) {
      debugPrint('screen clip failed ($code): ${(await _errors).trim()}');
      await _delete();
      return null;
    }
    await video.rename('$_base.mp4');
    final hasPoster = await poster.exists();
    if (hasPoster) await poster.rename('$_base.jpg');
    return ScreenClip(
      path: '$_base.mp4',
      poster: hasPoster ? '$_base.jpg' : null,
      duration: _watch.elapsed,
      width: _width,
      height: _height,
    );
  }

  @override
  Future<void> discard() async {
    await _end();
    await _delete();
  }

  Future<void> _delete() async {
    for (final suffix in const ['$_part.mp4', '$_part.jpg']) {
      try {
        await _file(suffix).delete();
      } on FileSystemException {
        // Not written yet.
      }
    }
  }
}
