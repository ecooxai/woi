// Chat scrolling benchmark: about 200 mixed messages, scrolled quickly.
// Skipped in the normal suite; run it with
//   WOI_PERF=1 flutter test test/ui/chat_scroll_benchmark_test.dart
// Tests run in debug mode without a GPU: the numbers only compare two
// versions of the code on the same machine, they are not app frame times.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/models/message.dart';
import 'package:woi/ui/theme.dart';
import 'package:woi/ui/widgets/chat_transcript.dart';
import 'package:woi/ui/widgets/clipboard_selection_area.dart';
import 'package:woi/ui/widgets/message_tile.dart';

import '../fakes/fakes.dart';

class _Pipeline extends ChangeNotifier {
  void ping() => notifyListeners();
}

final _start = DateTime(2025, 3, 1, 8);

String _code(int i) => [
  '```dart',
  for (var l = 0; l < 24; l++) "final value$l = compute($i, 'text $l', other: $l * 3.5); // step $l",
  '```',
].join('\n');

String _prose(int i) => List.filled(
  6,
  'Message $i explains the `scroll` path with **bold words** and a longer sentence that wraps over some lines.',
).join(' ');

Message _message(int i, String imagePath, [int? kind]) {
  final at = _start.add(Duration(minutes: 17 * i));
  final meta = <String, Object?>{'model': 'gpt-6-luna', 'reasoning': 'low'};
  return switch (kind ?? i % 8) {
    0 => Message(id: 'm$i', kind: MessageKind.user, text: 'Question $i: ${_prose(i)}', createdAt: at),
    1 => Message(id: 'm$i', kind: MessageKind.assistant, text: '${_prose(i)}\n\n${_code(i)}\n\n${_prose(i)}', createdAt: at, meta: meta),
    2 || 3 => Message(
      id: 'm$i',
      kind: MessageKind.tool,
      createdAt: at,
      tool: ToolCallInfo(
        callId: 'c$i',
        name: 'run_bash',
        argsJson: jsonEncode({'command': 'grep -rn "needle $i" lib test'}),
        caller: 'gpt-6-luna',
        status: ToolStatus.success,
        startedAt: at,
        finishedAt: at.add(const Duration(seconds: 2)),
        resultJson: jsonEncode({'exit_code': 0, 'ms': 40, 'stdout': List.filled(400, 'lib/some/file.dart:12: "needle" \\ x').join('\n')}),
      ),
    ),
    4 => Message(
      id: 'm$i',
      kind: MessageKind.user,
      text: 'Look at this picture $i',
      createdAt: at,
      image: ImageAttachment(path: imagePath, width: 1600, height: 900, originalWidth: 1600, originalHeight: 900),
    ),
    5 => Message(id: 'm$i', kind: MessageKind.assistant, text: 'Plain spoken answer $i. ' * 12, createdAt: at, meta: meta),
    6 => Message(id: 'm$i', kind: MessageKind.system, text: 'Compacted 46212 → 4477 tokens', createdAt: at, meta: {'type': 'compaction'}),
    _ => Message(id: 'm$i', kind: MessageKind.assistant, text: '${_prose(i)}\n${_prose(i)}', createdAt: at, meta: meta, audio: const AudioClip(path: '/nonexistent.wav', durationMs: 2400)),
  };
}

Widget _app(List<Message> messages, Listenable pipeline) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: buildWoiTheme(WoiPalette.dark),
  home: Scaffold(
    body: ClipboardSelectionArea(
      child: ChatTranscript(
        conversationId: 'bench',
        messages: messages,
        initialWindow: 200,
        padding: const EdgeInsets.fromLTRB(22, 16, 22, 8),
        tileBuilder: (context, m, i) =>
            LiveMessageTile(listenable: pipeline, message: m, audio: FakeAudioIO(), viewer: FakeViewer()),
      ),
    ),
  ),
);

double _percentile(List<int> sorted, double p) => sorted[((sorted.length - 1) * p).round()] / 1000;

Map<String, int> _layers(Layer? layer, [Map<String, int>? into]) {
  final out = into ?? {};
  for (var l = layer; l != null; l = l.nextSibling) {
    out.update('${l.runtimeType}', (n) => n + 1, ifAbsent: () => 1);
    if (l is ContainerLayer) _layers(l.firstChild, out);
  }
  return out;
}

void main() {
  final skip = Platform.environment['WOI_PERF'] != '1';
  late Directory dir;
  late String imagePath;

  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('woi-perf');
    imagePath = '${dir.path}/shot.png';
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawPaint(Paint()..color = Colors.teal);
    final image = await recorder.endRecording().toImage(1600, 900);
    File(imagePath).writeAsBytesSync((await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List());
  });
  tearDownAll(() => dir.deleteSync(recursive: true));

  Future<void> open(WidgetTester tester, List<Message> messages, Listenable pipeline) async {
    WoiColors.use(WoiPalette.dark);
    addTearDown(() => WoiColors.use(WoiPalette.light));
    await tester.binding.setSurfaceSize(const Size(1000, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_app(messages, pipeline));
    await tester.pump(const Duration(seconds: 1));
  }

  // Desktop Linux runs without semantics unless assistive technology asks for it.
  testWidgets('scroll 200 mixed messages', skip: skip, semanticsEnabled: Platform.environment['WOI_PERF_SEMANTICS'] == '1', (tester) async {
    final messages = [for (var i = 0; i < 200; i++) _message(i, imagePath)];
    final pipeline = _Pipeline();
    await open(tester, messages, pipeline);
    final scroll = tester.state<ChatTranscriptState>(find.byType(ChatTranscript)).scrollController;
    Future<List<int>> run(double step) async {
      final times = <int>[];
      for (var offset = 0.0; offset < 24000; offset += step) {
        scroll.jumpTo(offset);
        final sw = Stopwatch()..start();
        await tester.pump(const Duration(milliseconds: 16));
        times.add(sw.elapsedMicroseconds);
      }
      return times;
    }

    // Every round shows the same frames: the fastest time of each frame
    // leaves out most of the noise of other programs.
    await run(900); // warm-up
    for (final step in [120.0, 900.0]) {
      List<int>? best;
      var layoutUs = double.infinity, paintUs = double.infinity, builds = 0;
      for (var round = 0; round < 6; round++) {
        scroll.jumpTo(0);
        await tester.pump();
        builds = 0;
        if (round == 5) debugOnRebuildDirtyWidget = (_, _) => builds++;
        FlutterTimeline.debugReset();
        FlutterTimeline.debugCollectionEnabled = true;
        final times = await run(step);
        final blocks = FlutterTimeline.debugCollect();
        FlutterTimeline.debugCollectionEnabled = false;
        debugOnRebuildDirtyWidget = null;
        final previous = best;
        best = previous == null ? times : [for (var i = 0; i < times.length; i++) math.min(times[i], previous[i])];
        layoutUs = math.min(layoutUs, blocks.getAggregated('LAYOUT').duration / times.length);
        paintUs = math.min(paintUs, blocks.getAggregated('PAINT').duration / times.length);
      }
      final sorted = best!..sort();
      final mean = sorted.reduce((a, b) => a + b) / sorted.length / 1000;
      debugPrint(
        'PERF step ${step.round()}: mean ${mean.toStringAsFixed(2)} ms/frame, p50 ${_percentile(sorted, 0.5)}, '
        'p90 ${_percentile(sorted, 0.9)}, p99 ${_percentile(sorted, 0.99)}; '
        'build+layout ${(layoutUs / 1000).toStringAsFixed(2)}, paint ${(paintUs / 1000).toStringAsFixed(2)}; '
        '$builds widget builds in ${sorted.length} frames',
      );
    }
    var elements = 0;
    void count(Element e) {
      elements++;
      e.visitChildren(count);
    }

    tester.element(find.byType(ListView)).visitChildren(count);
    // ignore: invalid_use_of_protected_member
    debugPrint('PERF mounted elements $elements, layers ${_layers(tester.binding.renderViews.first.debugLayer)}');
    final sw = Stopwatch()..start();
    for (var i = 0; i < 1000; i++) {
      pipeline.ping();
    }
    debugPrint('PERF pipeline notification ${(sw.elapsedMicroseconds / 1000).toStringAsFixed(1)} us (all mounted tiles)');
  });

  testWidgets('mount cost by message kind', skip: skip, (tester) async {
    const names = ['user', 'markdown+code', 'tool', '', 'image', 'plain reply', 'system', 'audio reply'];
    for (final kind in [0, 1, 2, 4, 5, 6, 7]) {
      final messages = [for (var i = 0; i < 40; i++) _message(i, imagePath, kind)];
      final times = <int>[];
      var elements = 0;
      for (var round = 0; round < 6; round++) {
        await tester.pumpWidget(const SizedBox());
        final sw = Stopwatch()..start();
        await tester.pumpWidget(
          MaterialApp(
            theme: buildWoiTheme(WoiPalette.dark),
            home: Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  children: [for (final m in messages) MessageTile(message: m, audio: FakeAudioIO(), viewer: FakeViewer())],
                ),
              ),
            ),
          ),
        );
        if (round > 1) times.add(sw.elapsedMicroseconds);
        elements = 0;
        void count(Element e) {
          elements++;
          e.visitChildren(count);
        }

        tester.element(find.byType(MessageTile).first).visitChildren(count);
      }
      times.sort();
      debugPrint('PERF mount ${names[kind]}: ${(times.first / 40000).toStringAsFixed(2)} ms/tile, $elements elements');
    }
  });
}
