import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/models/message.dart';
import 'package:woi/platform/media_viewer.dart';
import 'package:woi/ui/theme.dart';
import 'package:woi/ui/widgets/message_tile.dart';
import 'package:woi/ui/widgets/screen_video_thumb.dart';

import '../fakes/fakes.dart';

void main() {
  const clip = VideoClip(
    path: '/missing/turn.mp4',
    poster: '/missing/turn.jpg',
    durationMs: 6200,
    width: 1280,
    height: 720,
    fps: 8,
    kbps: 1000,
  );

  for (final width in [360.0, 900.0]) {
    testWidgets('the user message shows and plays the screen video at $width px', (t) async {
      await t.binding.setSurfaceSize(Size(width, 740));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final viewer = FakeViewer();
      final message = Message(kind: MessageKind.user, text: 'Click on save', video: clip, createdAt: DateTime(2020));
      await t.pumpWidget(
        MaterialApp(
          theme: buildWoiTheme(),
          home: Scaffold(
            body: Center(
              child: MessageTile(message: message, audio: FakeAudioIO(), viewer: viewer),
            ),
          ),
        ),
      );
      await t.pump();
      final thumb = find.byKey(const ValueKey('screen-video-thumb'));
      expect(t.getBottomLeft(find.text('Click on save')).dy, lessThan(t.getTopLeft(thumb).dy));
      expect(find.text('Screen video sent to the AI · 6 s · 1280×720 · 8 fps · up to 1 Mbit/s'), findsOneWidget);
      await t.tap(thumb);
      await t.pump();
      expect((viewer.shown.single.kind, viewer.shown.single.path), (MediaKind.video, clip.path));
      expect(t.takeException(), isNull);
    });
  }

  test('a clip with a measured bitrate shows it next to the limit', () {
    final measured = VideoClip.fromJson({...clip.toJson(), 'w': 600, 'h': 450, 'fps': 10, 'avg': 182});
    expect(screenVideoDetails(measured), '6 s · 600×450 · 10 fps · 182 kbit/s of up to 1 Mbit/s');
    expect(VideoClip.fromJson(measured.toJson()).avgKbps, 182);
  });

  test('a long clip is given in minutes', () {
    final long = VideoClip.fromJson({...clip.toJson(), 'ms': 65000, 'kbps': 1500});
    expect(screenVideoDetails(long), '1:05 min · 1280×720 · 8 fps · up to 1.5 Mbit/s');
  });
}
