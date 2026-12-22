import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/models/message.dart';
import '../../core/settings/settings.dart' show bitrateLabel;
import '../../platform/media_viewer.dart';
import '../theme.dart';

/// "6 s · 600×450 · 10 fps · 182 kbit/s of up to 1 Mbit/s" (older clips: no
/// measured bitrate, only the limit).
String screenVideoDetails(VideoClip clip) {
  final seconds = math.max(1, (clip.durationMs / 1000).round());
  final length = seconds < 60 ? '$seconds s' : '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')} min';
  final avg = clip.avgKbps;
  final limit = 'up to ${bitrateLabel(clip.kbps)}';
  final rate = avg == null ? limit : '${bitrateLabel(avg)} of $limit';
  return '$length · ${clip.width}×${clip.height} · ${clip.fps} fps · $rate';
}

/// The screen video the model got during a turn; a tap plays it.
class ScreenVideoThumb extends StatelessWidget {
  const ScreenVideoThumb({super.key, required this.clip, required this.viewer, this.palette});
  final VideoClip clip;
  final MediaViewer viewer;
  final WoiPalette? palette;

  static const _title = 'Screen video sent to the AI';

  @override
  Widget build(BuildContext context) {
    final colors = palette ?? WoiColors.palette;
    final details = screenVideoDetails(clip);
    final aspect = clip.width > 0 && clip.height > 0 ? clip.width / clip.height : 16 / 9;
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
    final poster = clip.poster;
    final blank = ColoredBox(color: colors.glass);
    return Semantics(
      button: true,
      label: '$_title, $details. Tap to play',
      excludeSemantics: true,
      child: Tooltip(
        message: 'Recorded on this computer while the same screen was streamed to the AI. Click to play.',
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 300),
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              key: const ValueKey('screen-video-thumb'),
              borderRadius: BorderRadius.circular(10),
              onTap: () => viewer.show(MediaItem(kind: MediaKind.video, path: clip.path, customTitle: _title)),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: AspectRatio(
                      aspectRatio: math.max(aspect, 300 / 220),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          if (poster == null)
                            blank
                          else
                            Image.file(
                              File(poster),
                              fit: BoxFit.cover,
                              alignment: Alignment.topCenter,
                              cacheWidth: math.min(480, (300 * dpr).ceil()),
                              filterQuality: FilterQuality.low,
                              errorBuilder: (_, _, _) => blank,
                            ),
                          Center(
                            child: Container(
                              padding: const EdgeInsets.all(8),
                              decoration: const BoxDecoration(color: Colors.black54, shape: BoxShape.circle),
                              child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 28),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text('$_title · $details', style: body(11, color: colors.textDim)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
