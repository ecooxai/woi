// The side panels must not redo work whose result is already known.
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/clipboard/clipboard_history.dart';
import 'package:woi/core/notes/note_controller.dart';
import 'package:woi/core/notes/note_ops.dart';
import 'package:woi/core/notes/note_store.dart';
import 'package:woi/core/terminal/term_process.dart';
import 'package:woi/core/terminal/terminal_hub.dart';
import 'package:woi/platform/clipboard_access.dart';
import 'package:woi/ui/clipboard/clipboard_panel.dart';
import 'package:woi/ui/notes/markdown_view.dart';
import 'package:woi/ui/notes/note_editor.dart';
import 'package:woi/ui/notes/note_image_preview.dart';
import 'package:woi/ui/terminal/terminal_panel.dart';
import 'package:woi/ui/theme.dart';
import 'package:woi/ui/widgets/contextual_find.dart';
import 'package:xterm/xterm.dart';

class _Proc implements TermProcess {
  @override
  int get pid => 1;
  @override
  Stream<Uint8List> get output => const Stream.empty();
  @override
  Future<int> get exitCode => Completer<int>().future;
  @override
  void write(Uint8List data) {}
  @override
  void resize(int rows, int cols) {}
  @override
  void kill([ProcessSignal signal = ProcessSignal.sigterm]) {}
}

class _NoClipboard implements ClipboardAccess {
  @override
  Future<String?> readText() async => null;
  @override
  Future<void> writeText(String text) async {}
}

/// The straightforward mapping: one cell per UTF-16 unit of the whole buffer.
List<({CellOffset start, CellOffset end})> _everyCell(Terminal terminal, String query) {
  final text = StringBuffer();
  final starts = <CellOffset>[], ends = <CellOffset>[];
  final lines = terminal.buffer.lines;
  for (var y = 0; y < lines.length; y++) {
    final line = lines[y];
    if (y > 0 && !line.isWrapped) {
      text.write('\n');
      starts.add(CellOffset(0, y));
      ends.add(CellOffset(0, y));
    }
    for (var x = 0; x < line.length;) {
      final code = line.getCodePoint(x);
      final width = max(1, line.getWidth(x));
      final character = code == 0 ? ' ' : String.fromCharCode(code);
      text.write(character);
      for (var unit = 0; unit < character.length; unit++) {
        starts.add(CellOffset(x, y));
        ends.add(CellOffset(x + width, y));
      }
      x += width;
    }
  }
  return [for (final r in findTextRanges(text.toString(), query)) (start: starts[r.start], end: ends[r.end - 1])];
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('woi_panels'));
  tearDown(() => dir.deleteSync(recursive: true));

  Future<void> show(WidgetTester t, Widget child, {ThemeData? theme}) => t.pumpWidget(
    MaterialApp(
      theme: theme ?? buildWoiTheme(),
      home: Scaffold(body: child),
    ),
  );

  testWidgets('a terminal title change keeps the theme and style objects; new colours replace them', (t) async {
    final hub = TerminalHub(
      starter: (exe, args, {workingDirectory, environment, rows = 24, columns = 80}) => _Proc(),
      shell: '/bin/sh',
      workingDirectory: () => '/tmp',
    );
    await show(t, TerminalPanel(hub: hub));
    await t.pump();
    TerminalView view() => t.widget<TerminalView>(find.byType(TerminalView));
    final first = view();
    hub.sessions.single.rename('renamed');
    await t.pump();
    expect(find.text('renamed'), findsOneWidget);
    expect(view(), isNot(same(first)));
    expect(view().theme, same(first.theme));
    expect(view().textStyle, same(first.textStyle));

    await show(
      t,
      TerminalPanel(hub: hub, fontSize: 18),
      theme: ThemeData(brightness: Brightness.light),
    );
    await t.pumpAndSettle();
    expect(view().theme.foreground, terminalThemeFor(ThemeData(brightness: Brightness.light)).foreground);
    expect(view().textStyle.fontSize, 18);
    await t.pumpWidget(const SizedBox());
    hub.dispose();
  });

  test('terminal find gives the same cells as mapping every cell', () {
    final random = Random(7);
    const pieces = ['ab', 'a', 'b', ' ', '界', '🙂', 'needle', '\r\n', '\r\n\r\n', '\x1b[31m', '\x1b[0m', 'AB'];
    for (var round = 0; round < 40; round++) {
      final terminal = Terminal(maxLines: 30)..resize(5 + random.nextInt(12), 4);
      for (var i = 0; i < 150; i++) {
        terminal.write(pieces[random.nextInt(pieces.length)]);
      }
      for (final query in ['ab', 'a', 'needle', '界', '🙂', 'b ', 'b\n', '\na', 'missing']) {
        expect(findTerminalMatches(terminal, query), _everyCell(terminal, query), reason: 'round $round "$query"');
      }
    }
  });

  testWidgets('an AI edit is tinted at once and does not touch the text again', (t) async {
    final notes = NoteController(store: NoteStore(dir.path), autosaveDelay: const Duration(days: 1))..setText('one');
    await show(t, NoteEditor(notes: notes, initialMode: NoteViewMode.edit));
    final controller = t.state<NoteEditorState>(find.byType(NoteEditor)).textController;
    notes.applyEdit(NoteEditMode.append, text: 'An AI line');
    await t.pump();
    final tints = <Color>{};
    t.state<EditableTextState>(find.byType(EditableText)).renderEditable.text!.visitChildren((span) {
      final tint = span.style?.backgroundColor;
      if (tint != null) tints.add(tint);
      return true;
    });
    expect(tints, {WoiColors.violet.withValues(alpha: 0.20)});
    var notified = 0;
    controller.addListener(() => notified++);
    await t.pump(const Duration(milliseconds: 300));
    await t.pump(const Duration(milliseconds: 900));
    expect(notified, 0);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 3));
    await t.runAsync(notes.flush);
    notes.dispose();
  });

  testWidgets('a caret move while finding keeps the highlighted span; typing and stepping update it', (t) async {
    final notes = NoteController(store: NoteStore(dir.path), autosaveDelay: const Duration(days: 1))
      ..setText('# alpha\nbeta alpha\n- gamma');
    final finder = ContextualFindController();
    await show(t, NoteEditor(notes: notes, initialMode: NoteViewMode.edit, find: finder));
    finder.setQuery('alpha');
    await t.pumpAndSettle();
    final controller = t.state<NoteEditorState>(find.byType(NoteEditor)).textController;
    InlineSpan span() => t.state<EditableTextState>(find.byType(EditableText)).renderEditable.text!;
    List<String> marked() {
      final out = <String>[];
      span().visitChildren((s) {
        if (s is TextSpan && s.style?.backgroundColor == WoiColors.cyan.withValues(alpha: 0.3)) out.add(s.text!);
        return true;
      });
      return out;
    }

    expect(marked(), ['alpha']);
    expect(span().toPlainText(), notes.text);
    final before = span();
    controller.selection = const TextSelection.collapsed(offset: 3);
    await t.pump();
    expect(span(), same(before));
    controller.value = const TextEditingValue(text: 'x\n# alpha\nbeta', selection: TextSelection.collapsed(offset: 1));
    await t.pumpAndSettle();
    expect(marked(), ['alpha']);
    expect(span().toPlainText(), 'x\n# alpha\nbeta');
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 3));
    await t.runAsync(notes.flush);
    notes.dispose();
    finder.dispose();
  });

  testWidgets('preview links work after scrolling away and back, and after the text changes', (t) async {
    final opened = <String>[];
    Widget view(String target) => MarkdownView(
      markdown: '[go]($target)\n\n${List.generate(200, (i) => 'Paragraph $i').join('\n\n')}',
      onLink: opened.add,
    );
    GestureRecognizer link() {
      GestureRecognizer? found;
      for (final text in t.widgetList<RichText>(find.byType(RichText))) {
        text.text.visitChildren((s) {
          if (s is TextSpan && s.recognizer != null) found = s.recognizer;
          return true;
        });
      }
      return found!;
    }

    await show(t, view('https://a.dev'));
    final first = link();
    final position = t.state<ScrollableState>(find.byType(Scrollable).first).position;
    position.jumpTo(3000);
    await t.pump();
    expect(find.text('go', findRichText: true), findsNothing);
    position.jumpTo(0);
    await t.pump();
    expect(link(), isNot(same(first)));
    await t.tapAt(t.getTopLeft(find.text('go', findRichText: true)) + const Offset(6, 10));
    await show(t, view('https://b.dev'));
    await t.tapAt(t.getTopLeft(find.text('go', findRichText: true)) + const Offset(6, 10));
    expect(opened, ['https://a.dev', 'https://b.dev']);
  });

  testWidgets('the clipboard mounts what is visible, and every match while finding', (t) async {
    late ClipboardHistoryController history;
    await t.runAsync(() async {
      history = ClipboardHistoryController(clipboard: _NoClipboard(), directory: dir);
      for (var i = 0; i < 40; i++) {
        await history.remember(ClipboardContent(text: 'Entry $i\nsecond line'));
      }
    });
    final finder = ContextualFindController();
    await show(t, ClipboardPanel(history: history, onSendToAi: (_) async {}, onPaste: (_) async {}, find: finder));
    await t.pump();
    final items = find.byWidgetPredicate(
      (w) => w.key is ValueKey && '${(w.key! as ValueKey).value}'.startsWith('clipboard-menu-'),
      skipOffstage: false,
    );
    expect(items.evaluate().length, inExclusiveRange(2, 25));
    final list = find.byKey(const PageStorageKey('clipboard-history-scroll'));
    await t.scrollUntilVisible(
      find.textContaining('Entry 0\n'),
      300,
      scrollable: find.descendant(of: list, matching: find.byType(Scrollable)).first,
    );
    finder.setQuery('entry');
    await t.pumpAndSettle();
    expect(items.evaluate().length, 40);
    await t.pumpWidget(const SizedBox());
    finder.dispose();
    history.dispose();
    await t.runAsync(history.flush);
  });

  test('image links: fences, bare links, paths and trailing punctuation', () {
    expect(
      noteImageTargets(
        '  /tmp/a.png\n~~~\n/tmp/no.png\n~~~\nsee https://x.dev/b.jpg, and ![c](/tmp/c)\n[d](/tmp/d.txt) text /tmp/e.png',
      ),
      ['/tmp/a.png', '/tmp/c', 'https://x.dev/b.jpg'],
    );
  });
}
