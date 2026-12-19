import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/gestures.dart' show kPressTimeout;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/models/message.dart';
import 'package:woi/ui/theme.dart';
import 'package:woi/ui/widgets/clipboard_selection_area.dart';
import 'package:woi/ui/widgets/message_tile.dart';

import '../fakes/fakes.dart';

void main() {
  Widget app(Widget child) => MaterialApp(
    theme: buildWoiTheme(),
    home: Scaffold(
      body: ClipboardSelectionArea(
        child: Center(child: SizedBox(width: 900, child: child)),
      ),
    ),
  );
  final started = DateTime(2026, 12, 19, 9, 2, 5);

  for (final kind in [MessageKind.user, MessageKind.assistant]) {
    for (final device in [PointerDeviceKind.mouse, PointerDeviceKind.touch]) {
      testWidgets('${kind.name}: a ${device.name} tap on the words shows the start with seconds', (tester) async {
        final m = Message(kind: kind, text: 'Open the mail please', createdAt: started);
        await tester.pumpWidget(app(MessageTile(message: m, audio: FakeAudioIO(), viewer: FakeViewer())));
        final words = find.textContaining('Open the mail', findRichText: true).first;
        final exact = find.text('Started 2026-12-19 09:02:05');
        expect(find.text('09:02'), findsOneWidget);
        expect(exact, findsNothing);
        await tester.tap(words, kind: device);
        await tester.pump(const Duration(milliseconds: 500));
        expect(exact, findsOneWidget);
        expect(find.text('09:02'), findsNothing);
        await tester.tap(words, kind: device);
        await tester.pump(const Duration(milliseconds: 500));
        expect(exact, findsNothing);
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('dragging over the words selects them and opens nothing', (tester) async {
    final m = Message(kind: MessageKind.assistant, text: 'Open the mail please', createdAt: started);
    await tester.pumpWidget(app(MessageTile(message: m, audio: FakeAudioIO(), viewer: FakeViewer())));
    final box = tester.getRect(find.textContaining('Open the mail', findRichText: true).first);
    final mouse = await tester.startGesture(box.centerLeft + const Offset(1, 0), kind: PointerDeviceKind.mouse);
    await tester.pump(kPressTimeout);
    await mouse.moveTo(box.centerLeft + const Offset(60, 0));
    await tester.pump();
    await mouse.moveTo(box.centerRight);
    await tester.pump();
    await mouse.up();
    await tester.pump(const Duration(milliseconds: 500));
    final area = tester.widget<SelectionArea>(find.byType(SelectionArea));
    expect(area, isNotNull);
    final region = tester.state<SelectableRegionState>(find.byType(SelectableRegion));
    expect(region.contextMenuButtonItems.map((b) => b.type), contains(ContextMenuButtonType.copy));
    expect(find.textContaining('Started'), findsNothing);
  });

  group('tool card', () {
    Future<void> open(WidgetTester tester, ToolStatus status, {DateTime? finished}) async {
      final m = Message(
        kind: MessageKind.tool,
        tool: ToolCallInfo(
          callId: 'c1',
          name: 'run_bash',
          argsJson: '{"command":"ls"}',
          resultJson: status == ToolStatus.running ? null : '{"ok":true,"exit_code":0,"stdout":"","stderr":""}',
          status: status,
          startedAt: started,
          finishedAt: finished,
        ),
        createdAt: started,
      );
      await tester.pumpWidget(app(ToolCallCard(message: m)));
      expect(find.textContaining('Started'), findsNothing);
      await tester.tap(find.text('Shell command'));
      await tester.pump(const Duration(milliseconds: 500));
    }

    testWidgets('shows start and finish with seconds', (tester) async {
      await open(tester, ToolStatus.success, finished: DateTime(2026, 12, 19, 9, 2, 17));
      expect(find.text('Started   2026-12-19 09:02:05\nFinished  2026-12-19 09:02:17'), findsOneWidget);
    });
    testWidgets('a running one has no finish yet', (tester) async {
      await open(tester, ToolStatus.running);
      expect(find.text('Started   2026-12-19 09:02:05\nFinished  not yet'), findsOneWidget);
    });
    testWidgets('an old one without a finish says so', (tester) async {
      await open(tester, ToolStatus.success);
      expect(find.textContaining('not recorded'), findsOneWidget);
    });
  });
}
