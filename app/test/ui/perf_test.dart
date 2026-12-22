import 'package:flutter_test/flutter_test.dart';
import 'package:woi/ui/perf.dart';

void main() {
  group('video file info', () {
    test('reads size, frame rate and the stream bitrate from ffprobe', () {
      const out = 'width=600\nheight=450\navg_frame_rate=10/1\nbit_rate=181578\nbit_rate=182823\n';
      final info = parseVideoInfo(out)!;
      expect((info.width, info.height, info.fps, info.kbps), (600, 450, 10.0, 182));
      expect(videoInfoLabel(info), '600×450 · 10 fps · 182 kbit/s');
    });

    test('unknown frame rate or bitrate is left out; no size is no info', () {
      final info = parseVideoInfo('width=1920\nheight=1080\navg_frame_rate=0/0\nbit_rate=N/A\n')!;
      expect(videoInfoLabel(info), '1920×1080');
      expect(videoInfoLabel((width: 1280, height: 720, fps: 29.97, kbps: 2500)), '1280×720 · 30.0 fps · 2.5 Mbit/s');
      expect(parseVideoInfo(''), isNull);
    });
  });

  group('videoDecoders', () {
    test('default (direct rendering): fvp picks, hardware first', () {
      expect(videoDecoders({}), isNull);
      expect(videoDecoders({'WOI_SOFTWARE_GL': '0'}), isNull);
    });

    test('no DRI3 (runner sets WOI_SOFTWARE_GL=1): CPU decoders only', () {
      expect(videoDecoders({'WOI_SOFTWARE_GL': '1'}), ['FFmpeg', 'dav1d']);
      expect(videoDecoders({'LIBGL_ALWAYS_SOFTWARE': '1'}), ['FFmpeg', 'dav1d']);
    });

    test('WOI_VIDEO_DECODERS overrides either way', () {
      expect(videoDecoders({'WOI_VIDEO_DECODERS': ' VAAPI , FFmpeg ,', 'WOI_SOFTWARE_GL': '1'}), ['VAAPI', 'FFmpeg']);
      expect(videoDecoders({'WOI_VIDEO_DECODERS': ' , '}), isNull);
    });
  });

  group('videoTextureCap', () {
    test('small video: its own size, never upscaled to the screen', () {
      // fvp fits into the cap: a 640x640 cap holds 640x360 at 640x360.
      expect(videoTextureCap((1600, 1000), (640, 360)), (640, 640));
      expect(videoTextureCap((1600, 1000), (360, 640)), (640, 640));
    });

    test('large video: the screen limit', () {
      expect(videoTextureCap((1600, 1000), (3840, 2160)), (1600, 1000));
      expect(videoTextureCap((1920, 1080), (1280, 720)), (1280, 1080));
    });

    test('unknown size: the screen limit', () {
      expect(videoTextureCap((1600, 1000), null), (1600, 1000));
      expect(videoTextureCap((1600, 1000), (0, 0)), (1600, 1000));
    });
  });
}
