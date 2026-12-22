import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/scheduler.dart';
import 'package:fvp/fvp.dart' as fvp;

/// Image cache budget for the main window. Thumbnails are decoded at
/// `cacheWidth` (≤640 px, ~1.6 MB each), the camera preview bypasses the
/// cache, so 40 MB holds every visible image with room to scroll back; the
/// default (100 MB / 1000 images) let a long history pin ~100 MB.
const kMainImageCacheBytes = 40 << 20;
const kMainImageCacheCount = 150;

/// The viewer window shows one image at a time (full resolution).
const kViewerImageCacheBytes = 64 << 20;
const kViewerImageCacheCount = 8;

void configureImageCache({int maxBytes = kMainImageCacheBytes, int maxCount = kMainImageCacheCount}) {
  PaintingBinding.instance.imageCache
    ..maximumSizeBytes = maxBytes
    ..maximumSize = maxCount;
}

/// Largest texture worth decoding video into: the display size (a 4K video
/// on a 1080p screen never needs more), or 1920x1080 when unknown.
(int, int) videoTextureLimit([Iterable<Display>? displays]) {
  var w = 0, h = 0;
  for (final d in displays ?? PlatformDispatcher.instance.displays) {
    final s = d.size;
    if (s.width > w) w = s.width.round();
    if (s.height > h) h = s.height.round();
  }
  if (w < 640 || h < 360) return (1920, 1080);
  return (w, h);
}

/// Texture cap for one video. fvp fits the texture into (maxWidth,
/// maxHeight) keeping the aspect ratio, which also *upscales* a small video
/// to the cap: a 640x360 clip got a 1600x900 render target, ~6x the fill
/// work per frame for no visible gain (the widget scales the texture anyway).
/// A square cap of the video's longer side fits the video at its own size
/// (in either orientation, rotation included); larger videos stay capped at
/// [limit]. Unknown size: [limit].
(int, int) videoTextureCap((int, int) limit, (int, int)? video) {
  final (lw, lh) = limit;
  if (video == null || video.$1 <= 0 || video.$2 <= 0) return limit;
  final m = video.$1 > video.$2 ? video.$1 : video.$2;
  return (m < lw ? m : lw, m < lh ? m : lh);
}

/// Registers fvp (libmdk) as the video_player backend with this session's
/// decoders and a texture cap: the display size, or [video]'s own size when
/// smaller (see [videoTextureCap]). Called once per engine at startup and
/// again before each video is opened (the options are global to the engine).
void registerVideoPlayer({(int, int)? video}) {
  final (tw, th) = videoTextureCap(videoTextureLimit(), video);
  fvp.registerWith(options: {'maxWidth': tw, 'maxHeight': th, 'video.decoders': ?videoDecoders()});
}

/// Coded size of the first video stream (ffprobe), or null when unknown.
Future<(int, int)?> probeVideoSize(String path, {String ffprobe = 'ffprobe'}) async {
  final info = await probeVideoInfo(path, ffprobe: ffprobe);
  return info == null ? null : (info.width, info.height);
}

/// What a video file really holds: size, frame rate and average bitrate.
typedef VideoFileInfo = ({int width, int height, double? fps, int? kbps});

/// [VideoFileInfo] of the first video stream (ffprobe), or null when unknown.
Future<VideoFileInfo?> probeVideoInfo(String path, {String ffprobe = 'ffprobe'}) async {
  try {
    final r = await Process.run(ffprobe, [
      ...['-v', 'error', '-select_streams', 'v:0'],
      ...['-show_entries', 'stream=width,height,avg_frame_rate,bit_rate:format=bit_rate', '-of', 'default=nw=1', path],
    ]).timeout(const Duration(seconds: 3));
    return parseVideoInfo('${r.stdout}');
  } catch (_) {
    return null;
  }
}

/// Parses ffprobe's `key=value` lines (see [probeVideoInfo]).
VideoFileInfo? parseVideoInfo(String out) {
  final v = <String, String>{};
  for (final line in out.split('\n')) {
    final i = line.indexOf('=');
    // The stream's bit_rate comes first and wins over the container's.
    if (i > 0) v.putIfAbsent(line.substring(0, i).trim(), () => line.substring(i + 1).trim());
  }
  final w = int.tryParse(v['width'] ?? ''), h = int.tryParse(v['height'] ?? '');
  if (w == null || h == null) return null;
  double? fps;
  final rate = (v['avg_frame_rate'] ?? '').split('/');
  final num = double.tryParse(rate.first), den = rate.length > 1 ? double.tryParse(rate[1]) : 1.0;
  if (num != null && den != null && den > 0 && num > 0) fps = num / den;
  final bps = int.tryParse(v['bit_rate'] ?? '');
  return (width: w, height: h, fps: fps, kbps: bps == null ? null : (bps / 1000).round());
}

/// "600×450 · 10 fps · 182 kbit/s" for the video player.
String videoInfoLabel(VideoFileInfo info) {
  final fps = info.fps;
  final kbps = info.kbps;
  return [
    '${info.width}×${info.height}',
    if (fps != null) '${fps == fps.roundToDouble() ? fps.round() : fps.toStringAsFixed(1)} fps',
    if (kbps != null) kbps < 1000 ? '$kbps kbit/s' : '${(kbps / 1000).toStringAsFixed(1)} Mbit/s',
  ].join(' · ');
}

/// libmdk video decoders for this session, or null for fvp's default
/// (hardware first: VAAPI, CUDA, VDPAU, then FFmpeg).
///
/// Hardware frames reach the screen through GL interop (VA-API surface ->
/// EGL image), which needs a direct-rendering X server. Without DRI3
/// (Xephyr / Xvfb / VNC, software GL) the VAAPI decoder still opens through
/// the DRM render node but every frame fails to map ("invalid VADisplay",
/// "map native buffer ... error"), so the video stays black. The runner sets
/// `WOI_SOFTWARE_GL=1` when the display has no DRI3; then decoding stays on
/// the CPU (FFmpeg, frames uploaded as plain textures).
/// `WOI_VIDEO_DECODERS=FFmpeg,dav1d` overrides either way.
List<String>? videoDecoders([Map<String, String>? env]) {
  final e = env ?? Platform.environment;
  final custom = e['WOI_VIDEO_DECODERS']?.split(',').map((d) => d.trim()).where((d) => d.isNotEmpty).toList();
  if (custom != null && custom.isNotEmpty) return custom;
  if (e['WOI_SOFTWARE_GL'] == '1' || e['LIBGL_ALWAYS_SOFTWARE'] == '1') return const ['FFmpeg', 'dav1d'];
  return null;
}

/// `WOI_FRAME_STATS=1`: logs frame count and build/raster time every 10 s
/// (perf work in release builds, where DevTools is not available).
void maybeLogFrameStats(String tag) {
  if (Platform.environment['WOI_FRAME_STATS'] == null) return;
  var frames = 0;
  var build = Duration.zero, raster = Duration.zero, worst = Duration.zero;
  var since = DateTime.now();
  SchedulerBinding.instance.addTimingsCallback((timings) {
    for (final t in timings) {
      frames++;
      build += t.buildDuration;
      raster += t.rasterDuration;
      if (t.totalSpan > worst) worst = t.totalSpan;
    }
    final now = DateTime.now();
    if (now.difference(since) < const Duration(seconds: 10)) return;
    final n = frames == 0 ? 1 : frames;
    debugPrint(
      'frames[$tag] ${frames}f/${now.difference(since).inSeconds}s '
      'build ${(build.inMicroseconds / n / 1000).toStringAsFixed(1)}ms '
      'raster ${(raster.inMicroseconds / n / 1000).toStringAsFixed(1)}ms '
      'worst ${worst.inMilliseconds}ms',
    );
    frames = 0;
    build = raster = worst = Duration.zero;
    since = now;
  });
}
