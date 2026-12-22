import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/context/compressor.dart';
import 'package:woi/core/context/context_manager.dart';
import 'package:woi/core/models/message.dart';
import 'package:woi/core/pipeline/turn_pipeline.dart';
import 'package:woi/core/pipeline/turn_screen_clips.dart';
import 'package:woi/core/settings/settings.dart' show kScreenVideoHalf;
import 'package:woi/core/storage/history_store.dart';
import 'package:woi/core/voice/voice_backend.dart';
import 'package:woi/platform/screen_clip_recorder.dart';
import 'package:woi/tools/tool_registry.dart';

import 'fakes/fakes.dart';

class _Recorder implements ScreenClipRecorder {
  final made = <_Recording>[];
  Completer<void>? gate;

  @override
  Future<ScreenClipRecording?> start({
    required String basePath,
    required int fps,
    required int height,
    required int kbps,
  }) async {
    final r = _Recording(basePath, fps, kbps, height);
    made.add(r);
    await gate?.future;
    return r;
  }
}

class _Recording implements ScreenClipRecording {
  _Recording(this.base, this.fps, this.kbps, this.height);
  final String base;
  final int fps, kbps, height;
  int stops = 0, discards = 0;

  @override
  Future<ScreenClip?> stop() async {
    stops++;
    for (final ext in ['mp4', 'jpg']) {
      final f = File('$base.$ext');
      f.parent.createSync(recursive: true);
      // 150 kB in 6 s: 200 kbit/s.
      f.writeAsBytesSync(List.filled(ext == 'mp4' ? 150000 : 1, 0));
    }
    return ScreenClip(
      path: '$base.mp4',
      poster: '$base.jpg',
      duration: const Duration(seconds: 6),
      width: 1280,
      height: 720,
    );
  }

  @override
  Future<void> discard() async => discards++;
}

class _VideoBackend extends ScriptedBackend implements ScreenVideoBackend {
  bool sends = true;
  @override
  bool get sendsScreenVideo => sends;
  @override
  bool get seesScreenVideo => sends;
}

class _Rig {
  _Rig._(this.fp, this.store, this.backend, this.recorder, this.pipeline);
  final FakePlatform fp;
  final HistoryStore store;
  final ScriptedBackend backend;
  final _Recorder recorder;
  final TurnPipeline pipeline;

  static Future<_Rig> create({ScriptedBackend? backend, bool autoScreenshot = false}) async {
    final fp = await FakePlatform.create();
    final store = HistoryStore(fp.services.paths);
    await store.init();
    final b = backend ?? _VideoBackend(), recorder = _Recorder();
    final pipeline = TurnPipeline(
      backendFactory: () => b,
      audio: fp.audio,
      screen: fp.screen,
      tools: ToolRegistry(),
      context: ContextManager(compressor: StubCompressor(latency: Duration.zero)),
      store: store,
      conversation: Conversation(),
      sessionConfig: (c) async => const SessionConfig(model: 'gpt-live-1.2', voice: 'marin', instructions: 'test'),
      options: () => PipelineOptions(autoScreenshot: autoScreenshot),
      screenClips: recorder,
      screenVideoKbps: () => 1500,
      screenVideoHeight: () => kScreenVideoHalf,
      screenVideoFps: () => 5,
    );
    await pipeline.start();
    return _Rig._(fp, store, b, recorder, pipeline);
  }

  List<Message> get users => [
    for (final m in pipeline.conversation.messages)
      if (m.kind == MessageKind.user) m,
  ];

  void ask(String words) {
    backend
      ..emit(const SpeechStarted())
      ..emit(const SpeechStopped())
      ..emit(UserTranscriptDone(words));
  }

  Future<void> dispose() async {
    await pipeline.shutdown();
    await fp.dispose();
  }
}

Future<void> _until(bool Function() ok) async {
  for (var i = 0; i < 300 && !ok(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(ok(), isTrue);
}

void main() {
  test('no screenshot is taken, sent or shown while the model sees the screen as video', () async {
    final r = await _Rig.create(autoScreenshot: true);
    final b = r.backend as _VideoBackend;
    r.ask('what is on my screen');
    await _until(() => r.users.isNotEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(r.users.single.image, isNull);
    expect(r.pipeline.screenshotsSent, 0);
    // Without the video, the turn gets its screenshot as before.
    b.sends = false;
    r.ask('and now');
    await _until(() => r.pipeline.screenshotsSent == 1);
    expect(r.users.last.image, isNotNull);
    await r.dispose();
  });

  group('per turn', () {
    test('a spoken turn keeps the video the model got, once the reply is over', () async {
      final r = await _Rig.create();
      r.ask('what is on my screen');
      await _until(() => r.recorder.made.isNotEmpty);
      final made = r.recorder.made.single;
      expect((made.fps, made.kbps, made.height), (5, 1500, kScreenVideoHalf), reason: 'the clip follows the settings');
      // Still waiting for the answer: the clip goes on.
      await Future<void>.delayed(const Duration(milliseconds: 1900));
      expect(r.recorder.made.single.stops, 0);
      r.backend
        ..emit(const AssistantTranscriptDelta('A browser.'))
        ..emit(const AssistantTranscriptDone('A browser.'))
        ..emit(const ResponseDone());
      await _until(() => r.users.single.video != null);
      final v = r.users.single.video!;
      expect((v.durationMs, v.width, v.height, v.fps, v.kbps, v.avgKbps), (6000, 1280, 720, 5, 1500, 200));
      expect(v.path, '${r.store.paths.videosDir}/${r.users.single.id}.mp4');
      await r.store.save(r.pipeline.conversation);
      final saved = await r.store.load(r.pipeline.conversation.id);
      expect(saved!.messages.firstWhere((m) => m.kind == MessageKind.user).video!.toJson(), v.toJson());
      await r.dispose();
    });

    test('the next request ends the clip and starts its own; a typed one counts too', () async {
      final r = await _Rig.create();
      r.ask('open the file');
      await _until(() => r.recorder.made.length == 1);
      expect(await r.pipeline.sendText('and close it'), isTrue);
      await _until(() => r.recorder.made.length == 2 && r.users.first.video != null);
      expect(r.recorder.made.last.base, endsWith(r.users.last.id));
      expect(r.recorder.made.last.stops, 0);
      // Closing the app keeps the running one.
      await r.pipeline.shutdown();
      expect(r.users.last.video, isNotNull);
      final saved = await r.store.load(r.pipeline.conversation.id);
      expect([for (final m in saved!.messages) ?m.video], hasLength(2));
      await r.fp.dispose();
    });

    test('video that starts after the turn is still recorded; none is when it is not sent', () async {
      final b = _VideoBackend()..sends = false;
      final r = await _Rig.create(backend: b);
      r.ask('hello');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(r.recorder.made, isEmpty);
      b.sends = true;
      await _until(() => r.recorder.made.length == 1);
      b.sends = false;
      await _until(() => r.users.single.video != null);
      await r.dispose();

      final voiceOnly = await _Rig.create(backend: ScriptedBackend());
      voiceOnly.ask('hello');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(voiceOnly.recorder.made, isEmpty);
      expect(voiceOnly.users.single.video, isNull);
      await voiceOnly.dispose();
    });
  });

  group('clips', () {
    late FakePlatform fp;
    late HistoryStore store;
    late _Recorder recorder;
    late TurnScreenClips clips;
    late Conversation conv;
    var changes = 0;

    setUp(() async {
      fp = await FakePlatform.create();
      store = HistoryStore(fp.services.paths);
      await store.init();
      recorder = _Recorder();
      conv = Conversation();
      changes = 0;
      clips = TurnScreenClips(
        recorder: recorder,
        store: store,
        kbps: () => 1000,
        sending: () => true,
        idle: () => false,
        onClip: (_) => changes++,
      );
    });
    tearDown(() => fp.dispose());

    test('a turn continued after a pause stays one clip', () async {
      final m = conv.add(Message(kind: MessageKind.user, text: 'a'));
      clips
        ..begin(conv, m)
        ..begin(conv, m);
      await clips.close();
      expect((recorder.made.single.stops, changes), (1, 1));
      clips.begin(conv, m);
      await clips.close();
      expect(recorder.made, hasLength(1));
    });

    test('a dropped turn leaves nothing, even when ffmpeg was still starting', () async {
      final m = conv.add(Message(kind: MessageKind.user, text: 'echo'));
      recorder.gate = Completer();
      clips.begin(conv, m);
      conv.messages.remove(m);
      final closed = clips.close();
      recorder.gate!.complete();
      await closed;
      expect((recorder.made.single.stops, recorder.made.single.discards), (0, 1));
      expect((m.video, changes), (null, 0));
    });

    test('deleting the conversation deletes its clips, finished or not', () async {
      final first = conv.add(Message(kind: MessageKind.user, text: 'a'));
      clips.begin(conv, first);
      await clips.close();
      await store.save(conv);
      final second = conv.add(Message(kind: MessageKind.user, text: 'b'));
      clips.begin(conv, second);
      expect(Directory(store.paths.videosDir).listSync(), hasLength(2));
      await store.delete(conv.id);
      await clips.close();
      expect(Directory(store.paths.videosDir).listSync(), isEmpty);
      expect(second.video, isNull);
    });
  });
}
