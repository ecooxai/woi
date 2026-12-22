import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/models/message.dart';
import 'package:woi/platform/clipboard_access.dart';
import 'package:woi/ui/theme.dart';
import 'package:woi/ui/widgets/chat_transcript.dart';
import 'package:woi/ui/widgets/clipboard_selection_area.dart';
import 'package:woi/ui/widgets/message_tile.dart';
import 'package:woi/ui/widgets/scroll_settle.dart';

import '../fakes/fakes.dart';

class _Clipboard extends SystemClipboardAccess {
  _Clipboard();
  final written = <String>[];
  @override
  Future<void> writeText(String text) async => written.add(text);
}

Message _reply(int i) => Message(
  id: 'm$i',
  kind: i.isEven ? MessageKind.user : MessageKind.assistant,
  text: i % 3 == 0 ? 'Reply $i\n```dart\nfinal a = $i;\n```' : 'Reply $i ${'with words ' * 20}',
  createdAt: DateTime(2025, 1, 1, 9, i % 60),
);

void main() {
  Future<ScrollController> open(WidgetTester tester, {_Clipboard? clipboard, TargetPlatform? platform}) async {
    await tester.binding.setSurfaceSize(const Size(800, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: buildWoiTheme(WoiPalette.light).copyWith(
          platform: platform,
          materialTapTargetSize: platform == TargetPlatform.android
              ? MaterialTapTargetSize.padded
              : MaterialTapTargetSize.shrinkWrap,
          visualDensity: platform == TargetPlatform.android ? VisualDensity.standard : VisualDensity.compact,
        ),
        home: Scaffold(
          body: ClipboardSelectionArea(
            clipboard: clipboard,
            child: ChatTranscript(
              conversationId: 'c',
              messages: [for (var i = 0; i < 50; i++) _reply(i)],
              tileBuilder: (context, m, i) => MessageTile(message: m, audio: FakeAudioIO(), viewer: FakeViewer()),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return tester.state<ChatTranscriptState>(find.byType(ChatTranscript)).scrollController;
  }

  Future<List<int>> pixels(WidgetTester tester) async {
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.ancestor(of: find.byType(Scaffold), matching: find.byType(RepaintBoundary)).first,
    );
    return (await tester.runAsync(() async {
      final image = await boundary.toImage();
      return (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
    }))!;
  }

  for (final platform in [TargetPlatform.linux, TargetPlatform.android]) {
    testWidgets('controls look the same while scrolling and get real when it settles: $platform', (tester) async {
      final scroll = await open(tester, platform: platform);
      expect(find.byType(RestingIconButton), findsNothing);
      scroll.jumpTo(3000);
      await tester.pump();
      expect(find.byType(RestingIconButton), findsWidgets);
      final sizes = [for (final e in find.byType(MessageTile).evaluate()) e.size];
      final moving = await pixels(tester);

      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(find.byType(RestingIconButton), findsNothing);
      expect(find.byType(PopupMenuButton<String>), findsWidgets);
      expect([for (final e in find.byType(MessageTile).evaluate()) e.size], sizes);
      final rested = await pixels(tester);
      // The desktop scrollbar at the right edge fades out in between.
      final differing = {
        for (var i = 0; i < moving.length; i++)
          if ((moving[i] - rested[i]).abs() > 2) (i ~/ 4) % 800,
      };
      expect(differing.where((x) => x < 788), isEmpty);
    });
  }

  testWidgets('copy and the menu work before the scrolling has settled', (tester) async {
    final clipboard = _Clipboard();
    final scroll = await open(tester, clipboard: clipboard);
    scroll.jumpTo(3000);
    await tester.pump();
    final semantics = tester.ensureSemantics();
    Finder resting(String tooltip) =>
        find.byWidgetPredicate((w) => w is RestingIconButton && w.tooltip == tooltip).hitTestable();
    await tester.pump();
    expect(tester.getSemantics(resting('More').first), isSemantics(isButton: true, tooltip: 'More', hasTapAction: true));
    await tester.tap(resting('Copy text').first);
    await tester.pump();
    expect(clipboard.written.single, startsWith('Reply'));
    await tester.tap(resting('More').first);
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.byType(PopupMenuItem<String>), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('waiting work is spread over frames, pauses while scrolling and can be cancelled', (tester) async {
    final settle = ScrollSettle(perFrame: 2);
    addTearDown(settle.dispose);
    final ran = <int>[];
    settle.scrolled();
    final callbacks = [for (var i = 0; i < 6; i++) () => ran.add(i)];
    callbacks.forEach(settle.whenSettled);
    settle.forget(callbacks[5]);
    await tester.pump(const Duration(milliseconds: 100));
    settle.scrolled();
    await tester.pump(const Duration(milliseconds: 100));
    expect(ran, isEmpty);
    await tester.pump(const Duration(milliseconds: 60));
    expect(ran.length, lessThan(5));
    settle.scrolled();
    final before = ran.length;
    await tester.pump(const Duration(milliseconds: 10));
    expect(ran.length, before);
    await tester.pump(const Duration(milliseconds: 160));
    await tester.pump();
    await tester.pump();
    expect(ran, [0, 1, 2, 3, 4]);
  });

  testWidgets('compaction fades a message in place, with no layer before', (tester) async {
    final m = _reply(1);
    late StateSetter rebuild;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, set) {
              rebuild = set;
              return MessageTile(message: m, audio: FakeAudioIO(), viewer: FakeViewer());
            },
          ),
        ),
      ),
    );
    final fade = find.descendant(of: find.byType(MessageTile), matching: find.byWidgetPredicate((w) => w is Opacity));
    RenderOpacity render() => tester.renderObject<RenderOpacity>(fade);
    expect((render().opacity, render().alwaysNeedsCompositing), (1, false));
    // Opened details stay open through the fade.
    await tester.tap(find.byKey(const ValueKey('message-bubble-m1')));
    await tester.pump();
    rebuild(() => m.compacted = true);
    await tester.pump();
    await tester.pump(WoiMotion.slow ~/ 2);
    expect(render().opacity, inExclusiveRange(0.45, 1));
    expect(render().alwaysNeedsCompositing, isTrue);
    await tester.pumpAndSettle();
    expect(render().opacity, closeTo(0.45, 1e-9));
    expect(find.byKey(const ValueKey('message-started-m1')), findsOneWidget);
    rebuild(() => m.compacted = false);
    await tester.pumpAndSettle();
    expect((render().opacity, render().alwaysNeedsCompositing), (1, false));
  });

  testWidgets('a tool card shows arguments and results that changed in place', (tester) async {
    final tool = ToolCallInfo(callId: 'c', name: 'run_bash', argsJson: jsonEncode({'command': 'first'}));
    final m = Message(id: 't', kind: MessageKind.tool, tool: tool);
    late StateSetter rebuild;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: StatefulBuilder(
              builder: (context, set) {
                rebuild = set;
                return ToolCallCard(message: m, initiallyExpanded: true);
              },
            ),
          ),
        ),
      ),
    );
    expect(find.text('first'), findsOneWidget);
    void finish(String out) => rebuild(() {
      tool
        ..argsJson = jsonEncode({'command': 'second'})
        ..status = ToolStatus.success
        ..resultJson = jsonEncode({'exit_code': 0, 'stdout': out});
    });
    finish('output one');
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('second'), findsOneWidget);
    expect(find.textContaining('output one', findRichText: true), findsOneWidget);
    // Closed, changed, opened again: the new result is shown.
    await tester.tap(find.text('Shell command'));
    await tester.pumpAndSettle();
    finish('output two');
    await tester.pump();
    await tester.tap(find.text('Shell command'));
    await tester.pumpAndSettle();
    expect(find.textContaining('output two', findRichText: true), findsOneWidget);
  });
}
