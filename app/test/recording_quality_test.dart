import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/audio/recording_track.dart';
import 'package:woi/core/audio/resample.dart';
import 'package:woi/core/audio/wav.dart';
import 'package:woi/core/context/compressor.dart';
import 'package:woi/core/context/context_manager.dart';
import 'package:woi/core/models/message.dart';
import 'package:woi/core/pipeline/turn_pipeline.dart';
import 'package:woi/core/storage/history_store.dart';
import 'package:woi/core/voice/live_rtc_transport.dart';
import 'package:woi/core/voice/voice_backend.dart';
import 'package:woi/platform/audio_io.dart';
import 'package:woi/tools/tool_registry.dart';

import 'fakes/fakes.dart';

/// Generated "speech": syllables of random length and loudness, with sound up
/// to 20 kHz. The same [seed] gives the same words at any rate.
Uint8List babble(int ms, {int rate = 48000, int seed = 1, double gain = 1}) {
  final r = Random(seed);
  final out = Uint8List(rate * ms ~/ 1000 * 2);
  final d = ByteData.sublistView(out);
  var at = 0.0; // ms
  while (at < ms) {
    final length = 60 + r.nextInt(160), level = 600 + r.nextInt(6000), pitch = 120 + r.nextInt(120);
    final quiet = r.nextInt(5) == 0;
    for (var i = (at * rate) ~/ 1000; i < min(ms, at + length) * rate ~/ 1000; i++) {
      final t = i / rate, x = (t * 1000 - at) / length;
      final shape = quiet ? 0.0 : sin(pi * x.clamp(0, 1));
      var v = sin(2 * pi * pitch * t) + 0.5 * sin(2 * pi * pitch * 9 * t);
      if (rate > 40000) v += 0.4 * sin(2 * pi * 16000 * t);
      d.setInt16(i * 2, (v * shape * level * gain).round().clamp(-32768, 32767), Endian.little);
    }
    at += length;
  }
  return out;
}

Uint8List hiss(int ms, {int rate = 48000, int amplitude = 25, int seed = 9}) {
  final r = Random(seed);
  final out = Uint8List(rate * ms ~/ 1000 * 2);
  final d = ByteData.sublistView(out);
  for (var i = 0; i < out.length ~/ 2; i++) {
    d.setInt16(i * 2, r.nextInt(2 * amplitude) - amplitude, Endian.little);
  }
  return out;
}

Uint8List join(List<Uint8List> parts) {
  final b = BytesBuilder();
  parts.forEach(b.add);
  return b.takeBytes();
}

/// Amplitude of the sine at [hz].
double tone(Uint8List pcm, int rate, double hz) {
  final d = ByteData.sublistView(pcm);
  final n = pcm.length ~/ 2;
  var re = 0.0, im = 0.0;
  for (var i = 0; i < n; i++) {
    final s = d.getInt16(i * 2, Endian.little);
    re += s * cos(2 * pi * hz * i / rate);
    im += s * sin(2 * pi * hz * i / rate);
  }
  return 2 * sqrt(re * re + im * im) / n;
}

Uint8List sine(double hz, int rate, {int ms = 500, int amplitude = 8000}) {
  final out = Uint8List(rate * ms ~/ 1000 * 2);
  final d = ByteData.sublistView(out);
  for (var i = 0; i < out.length ~/ 2; i++) {
    d.setInt16(i * 2, (amplitude * sin(2 * pi * hz * i / rate)).round(), Endian.little);
  }
  return out;
}

/// What the voice session hears: 24 kHz, louder, noise removed.
Uint8List call(Uint8List pcm48, {double gain = 1.6}) {
  final p = Uint8List.fromList(resamplePcm16(pcm48, 48000, 24000));
  final d = ByteData.sublistView(p);
  for (var i = 0; i < p.length ~/ 2; i++) {
    final s = d.getInt16(i * 2, Endian.little);
    d.setInt16(i * 2, s.abs() < 40 ? 0 : (s * gain).round().clamp(-32768, 32767), Endian.little);
  }
  return p;
}

void feed(RecordingTrack t, Uint8List pcm) {
  for (var i = 0; i < pcm.length; i += 5760) {
    t.add(Uint8List.sublistView(pcm, i, min(pcm.length, i + 5760)));
  }
}

class _HighMic extends FakeAudioIO implements RecordingMicCapable {
  final opened = <(int, bool, FakeMic)>[];
  @override
  int get maxRecordingRate => 48000;
  @override
  Future<MicStream?> openRecordingMic(int sampleRate, {required bool managed}) async {
    final m = FakeMic();
    opened.add((sampleRate, managed, m));
    return m;
  }
}

void main() {
  test('resampling keeps speech and folds nothing back', () {
    final down = resamplePcm16(sine(3000, 48000), 48000, 24000);
    expect(down.length, 24000);
    expect(tone(down, 24000, 3000), closeTo(8000, 100));
    // 15 kHz would come back as 9 kHz.
    final high = resamplePcm16(sine(15000, 48000), 48000, 24000);
    expect(tone(high, 24000, 9000), lessThan(20));
    expect(tone(resamplePcm16(sine(5000, 24000), 24000, 16000), 16000, 5000), closeTo(8000, 100));
    expect(tone(resamplePcm16(sine(1000, 44100), 44100, 24000), 24000, 1000), closeTo(8000, 100));
    expect(resamplePcm16(down, 24000, 24000), same(down));
  });

  group('the recording track', () {
    final before = hiss(3000), words = babble(2400), after = hiss(900, seed: 4);

    void expectWords(Uint8List? clip, {int ms = 2400}) {
      expect(clip, isNotNull);
      expect(pcmDurationMs(clip!.length, sampleRate: 48000), closeTo(ms, 40));
      expect(tone(clip, 48000, 16000), greaterThan(100), reason: 'the sound above 12 kHz is there');
    }

    test('finds the turn the session heard, at its level', () {
      final t = RecordingTrack(48000);
      feed(t, join([before, words, after]));
      final heard = call(words);
      final clip = t.cut(heard);
      expectWords(clip);
      expect(pcm16Rms(clip!) / pcm16Rms(heard), closeTo(1, 0.15));
    });

    test('finds each of two turns, also the same words twice', () {
      final t = RecordingTrack(48000), other = babble(1500, seed: 7);
      feed(t, join([before, words, after]));
      expectWords(t.cut(call(words)));
      feed(t, join([other, after, words, after]));
      expectWords(t.cut(call(other)), ms: 1500);
      expectWords(t.cut(call(words)));
    });

    test('something else is no match', () {
      final t = RecordingTrack(48000);
      feed(t, join([before, words, after]));
      expect(t.cut(call(babble(2400, seed: 33))), isNull);
      expect(t.cut(Uint8List(48000)), isNull);
      expect(RecordingTrack(48000).cut(call(words)), isNull);
    });

    test('the first moments may be missing only when they are quiet', () {
      final late = RecordingTrack(48000);
      feed(late, join([words, after]));
      expectWords(late.cut(call(join([hiss(200), words]))));
      final cutOff = RecordingTrack(48000);
      feed(cutOff, join([Uint8List.sublistView(words, 96 * 280), after]));
      expect(cutOff.cut(call(words)), isNull);
    });

    test('a wake turn reaches the session sped up and is taken from its mark', () {
      final t = RecordingTrack(48000);
      feed(t, join([before, Uint8List.sublistView(words, 0, 96 * 800)]));
      t.markStart(1200);
      feed(t, join([Uint8List.sublistView(words, 96 * 800), after]));
      // 1.7 times as fast: the samples of every 17th of 10 ms frames.
      final fast = resamplePcm16(words, 48000, 28235);
      final clip = t.cut(call(fast));
      expect(clip, isNotNull);
      expect(pcmDurationMs(clip!.length, sampleRate: 48000), inInclusiveRange(2200, 3000));
      expect(tone(clip, 48000, 16000), greaterThan(100));
    });

    test('holds twenty seconds, and all of a long turn', () {
      final t = RecordingTrack(48000);
      feed(t, hiss(25000));
      expect(t.bufferedMs, inInclusiveRange(20000, 20100));
      t.speaking = true;
      final long = babble(60000, seed: 5);
      feed(t, join([long, after]));
      final heard = call(long);
      final time = Stopwatch()..start();
      final clip = t.cut(heard);
      expect(time.elapsedMilliseconds, lessThan(1500));
      expectWords(clip, ms: 60000);
    });
  });

  test('recordings of any usual rate are read back for a voice session', () async {
    final at48 = encodeWav(sine(1000, 48000), sampleRate: 48000);
    final pcm = await decodeRecordingForVoice(at48);
    expect(pcm.length, 24000);
    expect(tone(pcm, 24000, 1000), closeTo(8000, 100));
    final at24 = sine(1000, 24000);
    expect(await decodeRecordingForVoice(encodeWav(at24)), at24);
    expect(() => decodePcm16Wav(at48), throwsFormatException);
  });

  test('a call asks for better microphone audio', () {
    const answer =
        'v=0\r\na=rtpmap:111 opus/48000/2\r\na=fmtp:111 minptime=10;useinbandfec=1\r\na=rtpmap:0 PCMU/8000\r\n';
    expect(
      withOpusBitrate(answer, 64),
      answer.replaceFirst('useinbandfec=1', 'useinbandfec=1;maxaveragebitrate=64000'),
    );
    expect(withOpusBitrate(withOpusBitrate(answer, 32), 64), withOpusBitrate(answer, 64));
    expect(
      withOpusBitrate('a=rtpmap:96 opus/48000/2\r\na=ptime:20\r\n', 64),
      'a=rtpmap:96 opus/48000/2\r\na=fmtp:96 maxaveragebitrate=64000\r\na=ptime:20\r\n',
    );
    expect(withOpusBitrate('v=0\r\n', 64), 'v=0\r\n');
  });

  test('the screen video is sent at the chosen size, never larger', () {
    expect(screenVideoScale(1080, 0), 1.0, reason: 'native keeps the screen size');
    expect(screenVideoScale(2160, 0), 1.0);
    expect(screenVideoScale(2160, 1080), 2.0);
    expect(screenVideoScale(1080, 720), 1.5);
    expect(screenVideoScale(1440, 540), closeTo(2.667, 0.001));
    expect(screenVideoScale(1080, 1440), 1.0, reason: 'a small screen is not scaled up');
    expect(screenVideoScale(0, 720), 1.0, reason: 'no display known');
    expect(screenVideoScale(1080, kScreenVideoHalf), 2.0, reason: 'half: 540 lines of a 1080-line screen');
    expect(screenVideoScale(900, kScreenVideoHalf), 2.0);
    expect(screenVideoScale(0, kScreenVideoHalf), 1.0);
    expect(screenFrameSizeFor(1920, 1080, kScreenVideoHalf), (width: 960, height: 540));
    expect(screenFrameSizeFor(1920, 1080, 0), (width: 1920, height: 1080));
    expect(screenFrameSizeFor(1920, 1080, 720), (width: 1280, height: 720));
    expect(screenFrameSizeFor(0, 0, 720), isNull, reason: 'no display known');
    expect(const LiveRtcOptions().screenVideoHeight, 0);
    expect(const LiveRtcOptions().screenVideoFps, 10);
  });

  test('the screen video starts at full speed', () {
    const answer =
        'a=rtpmap:111 opus/48000/2\r\na=fmtp:111 minptime=10\r\na=rtpmap:103 H264/90000\r\n'
        'a=fmtp:103 packetization-mode=1\r\na=rtpmap:96 VP8/90000\r\na=rtpmap:104 rtx/90000\r\na=fmtp:104 apt=103\r\n';
    expect(
      withVideoStartBitrate(answer, 250),
      answer
          .replaceFirst('mode=1', 'mode=1;x-google-start-bitrate=250')
          .replaceFirst('VP8/90000\r\n', 'VP8/90000\r\na=fmtp:96 x-google-start-bitrate=250\r\n'),
    );
    expect(withVideoStartBitrate('a=rtpmap:111 opus/48000/2\r\n', 250), 'a=rtpmap:111 opus/48000/2\r\n');
  });

  group('a turn is saved', () {
    late FakePlatform platform;
    late _HighMic audio;
    late HistoryStore store;
    late ScriptedBackend backend;
    late TurnPipeline pipeline;
    var options = const PipelineOptions(autoScreenshot: false, recordingRate: 48000);

    Future<void> start() async {
      platform = await FakePlatform.create();
      audio = _HighMic();
      store = HistoryStore(platform.services.paths);
      await store.init();
      pipeline = TurnPipeline(
        backendFactory: () => backend = ScriptedBackend(),
        audio: audio,
        screen: platform.screen,
        tools: ToolRegistry(),
        context: ContextManager(compressor: StubCompressor(latency: Duration.zero)),
        store: store,
        conversation: Conversation(),
        sessionConfig: (_) async => const SessionConfig(model: 'm', voice: 'v', instructions: '', tools: []),
        options: () => options,
      );
      addTearDown(() async {
        pipeline.dispose();
        await platform.dispose();
      });
      await pipeline.start();
      await pumpEventQueue();
    }

    Future<void> say(Uint8List pcm48) async {
      final low = call(pcm48);
      for (var i = 0; i < low.length; i += 960) {
        audio.mic!.push(Uint8List.sublistView(low, i, min(low.length, i + 960)));
        if (audio.opened.isNotEmpty) {
          audio.opened.last.$3.push(Uint8List.sublistView(pcm48, i * 2, min(pcm48.length, i * 2 + 1920)));
        }
      }
      await pumpEventQueue();
    }

    Future<(int, Uint8List)> saved() async {
      final m = pipeline.conversation.messages.last;
      for (var i = 0; i < 200 && m.audio == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final bytes = await File(m.audio!.path).readAsBytes();
      final rate = ByteData.sublistView(bytes).getUint32(24, Endian.little);
      expect(m.audio!.durationMs, closeTo(pcmDurationMs(bytes.length - 44, sampleRate: rate), 2));
      return (rate, Uint8List.sublistView(bytes, 44));
    }

    test('as the microphone at 48 kHz heard it, also when it goes on after a pause', () async {
      options = const PipelineOptions(autoScreenshot: false, recordingRate: 48000);
      await start();
      expect(audio.opened.single.$1, 48000);
      await say(hiss(1500));
      backend.emit(const SpeechStarted(itemId: 'a'));
      await say(babble(1600));
      backend.emit(const SpeechStopped(itemId: 'a'));
      final (rate, pcm) = await saved();
      expect((rate, pipeline.highRateClips), (48000, 1));
      expect(tone(pcm, 48000, 16000), greaterThan(100));

      await say(hiss(400, seed: 3));
      backend.emit(const SpeechStarted(itemId: 'a'));
      await say(babble(1200, seed: 8));
      backend.emit(const SpeechStopped(itemId: 'a'));
      await pumpEventQueue();
      final (_, both) = await saved();
      expect(pipeline.highRateClips, 2);
      expect(pipeline.conversation.messages, hasLength(1));
      expect(both.length, greaterThan(pcm.length + 96 * 1100));
    });

    test('at the old quality when the two recordings do not match', () async {
      options = const PipelineOptions(autoScreenshot: false, recordingRate: 48000);
      await start();
      backend.emit(const SpeechStarted(itemId: 'a'));
      final low = call(babble(1500));
      audio.opened.last.$3.push(babble(1500, seed: 70));
      audio.mic!.push(low);
      await pumpEventQueue();
      backend.emit(const SpeechStopped(itemId: 'a'));
      final (rate, pcm) = await saved();
      expect((rate, pipeline.highRateClips), (24000, 0));
      expect(pcm.length, greaterThanOrEqualTo(low.length));
    });

    test('with one microphone only at 24 and 16 kHz, and the setting works at once', () async {
      options = const PipelineOptions(autoScreenshot: false, recordingRate: 16000);
      await start();
      expect(audio.opened, isEmpty);
      backend.emit(const SpeechStarted(itemId: 'a'));
      await say(babble(1000));
      backend.emit(const SpeechStopped(itemId: 'a'));
      expect((await saved()).$1, 16000);

      options = const PipelineOptions(autoScreenshot: false, recordingRate: 48000);
      await pipeline.reopenRecordingMic();
      expect(audio.opened, hasLength(1));
      options = const PipelineOptions(autoScreenshot: false, recordingRate: 24000);
      await pipeline.reopenRecordingMic();
      expect((audio.opened.length, audio.opened.single.$3.closed), (1, true));
    });
  });
}
