/// Records the screen to a file while it is also streamed to the model, so the
/// chat can show what the model saw. The recording stays on this device.
abstract interface class ScreenClipRecorder {
  /// Starts recording to `[basePath].mp4` with a first frame in
  /// `[basePath].jpg`; null when this machine cannot record. [height] is the
  /// screen video size setting: 0 = the screen's own size, -2 (kScreenVideoHalf)
  /// = half of it, otherwise at most that many lines.
  Future<ScreenClipRecording?> start({
    required String basePath,
    required int fps,
    required int height,
    required int kbps,
  });
}

abstract interface class ScreenClipRecording {
  /// Ends the recording; null (and no files) when there is nothing to show.
  Future<ScreenClip?> stop();

  /// Ends the recording and removes its files.
  Future<void> discard();
}

class ScreenClip {
  const ScreenClip({
    required this.path,
    required this.poster,
    required this.duration,
    required this.width,
    required this.height,
  });
  final String path;
  final String? poster;
  final Duration duration;
  final int width;
  final int height;
}
