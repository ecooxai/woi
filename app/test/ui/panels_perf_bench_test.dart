// Timings of the side panels with long content. Not part of the normal suite:
//   WOI_BENCH=1 flutter test test/ui/panels_perf_bench_test.dart
// Tests run in debug mode (JIT, asserts on), so the numbers only compare one
// version of the code with another on the same machine.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/app_controller.dart';
import 'package:woi/core/auth/auth.dart';
import 'package:woi/core/clipboard/clipboard_history.dart';
import 'package:woi/core/notes/note_controller.dart';
import 'package:woi/core/notes/note_ops.dart';
import 'package:woi/core/notes/note_store.dart';
import 'package:woi/core/settings/settings.dart';
import 'package:woi/core/terminal/term_process.dart';
import 'package:woi/core/terminal/terminal_hub.dart';
import 'package:woi/platform/clipboard_access.dart';
import 'package:woi/ui/clipboard/clipboard_panel.dart';
import 'package:woi/ui/notes/note_editor.dart';
import 'package:woi/ui/notes/note_image_preview.dart';
import 'package:woi/ui/screens/settings_screen.dart';
import 'package:woi/ui/terminal/terminal_panel.dart';
import 'package:woi/ui/theme.dart';

import '../fakes/fakes.dart';

final _skip = Platform.environment['WOI_BENCH'] == '1' ? null : 'set WOI_BENCH=1 to run';

void _report(String what, Stopwatch sw, int n) =>
    // ignore: avoid_print
    print('BENCH $what: ${(sw.elapsedMicroseconds / n / 1000).toStringAsFixed(2)} ms each ($n)');

String _longNote(int sections) => [
  for (var i = 0; i < sections; i++)
    '## Section $i\n\nSome *intro* text with `code`, **bold** words and a [link](https://x.dev/$i) in one paragraph.\n\n'
        '- item one of $i\n  - nested item\n- [ ] an open todo\n- [x] a done todo\n\n'
        '```dart\nfinal value$i = compute($i); // comment\n```\n',
].join('\n');

class _Proc implements TermProcess {
  final out = StreamController<Uint8List>();
  final _exit = Completer<int>();
  @override
  int get pid => 1;
  @override
  Stream<Uint8List> get output => out.stream;
  @override
  Future<int> get exitCode => _exit.future;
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

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('woi_bench'));
  tearDown(() => dir.deleteSync(recursive: true));

  Future<void> show(WidgetTester t, Widget child, {Size size = const Size(1100, 800)}) async {
    await t.binding.setSurfaceSize(size);
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
      MaterialApp(
        theme: buildWoiTheme(),
        home: Scaffold(body: child),
      ),
    );
    await t.pump();
  }

  testWidgets(
    'note editor',
    (t) async {
      final notes = NoteController(store: NoteStore(dir.path), autosaveDelay: const Duration(days: 1));
      notes.setText(_longNote(150));
      // ignore: avoid_print
      print('BENCH note length ${notes.text.length}');
      await show(t, NoteEditor(notes: notes, initialMode: NoteViewMode.edit));
      final state = t.state<NoteEditorState>(find.byType(NoteEditor));
      final c = state.textController;
      final sw = Stopwatch();
      final set = Stopwatch();
      for (var i = 0; i < 40; i++) {
        final at = notes.text.length ~/ 2 + i;
        sw.start();
        set.start();
        c.value = TextEditingValue(
          text: c.text.replaceRange(at, at, 'x'),
          selection: TextSelection.collapsed(offset: at + 1),
        );
        set.stop();
        await t.pump(const Duration(milliseconds: 30));
        sw.stop();
      }
      _report('editor keystroke', sw, 40);
      _report('  of which listeners', set, 40);
      final field = t.state<EditableTextState>(find.byType(EditableText)).renderEditable;
      final painter = TextPainter(text: field.text, textDirection: TextDirection.ltr);
      sw.reset();
      for (var i = 0; i < 10; i++) {
        painter.markNeedsLayout();
        sw.start();
        painter.layout(maxWidth: field.size.width);
        sw.stop();
      }
      painter.dispose();
      _report('  one plain layout of the same text', sw, 10);
      sw.reset();
      for (var i = 0; i < 40; i++) {
        sw.start();
        c.selection = TextSelection.collapsed(offset: 1000 + i);
        await t.pump(const Duration(milliseconds: 30));
        sw.stop();
      }
      _report('editor caret move', sw, 40);
      sw.reset();
      for (var i = 0; i < 20; i++) {
        sw.start();
        noteImageTargets('${notes.text}$i');
        sw.stop();
      }
      _report('image link scan', sw, 20);
      sw.reset();
      var notified = 0;
      c.addListener(() => notified++);
      notes.applyEdit(NoteEditMode.append, text: 'An AI line');
      await t.pump();
      notified = 0;
      sw.start();
      for (var i = 0; i < 56; i++) {
        await t.pump(const Duration(milliseconds: 16));
      }
      sw.stop();
      _report('editor frame during the 900 ms after an AI edit ($notified text notifications)', sw, 56);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 3));
      await t.runAsync(notes.flush);
      notes.dispose();
    },
    skip: _skip != null,
    semanticsEnabled: false,
  );

  testWidgets(
    'note preview',
    (t) async {
      final notes = NoteController(store: NoteStore(dir.path), autosaveDelay: const Duration(days: 1));
      notes.setText(_longNote(400));
      await show(t, NoteEditor(notes: notes, initialMode: NoteViewMode.preview));
      final sw = Stopwatch()..start();
      for (var i = 0; i < 20; i++) {
        t.element(find.byKey(const ValueKey('note-preview'))).markNeedsBuild();
        await t.pump(const Duration(milliseconds: 16));
      }
      sw.stop();
      _report('preview rebuild', sw, 20);
      final list = find.descendant(of: find.byKey(const ValueKey('note-preview')), matching: find.byType(Scrollable));
      final pos = t.state<ScrollableState>(list.first).position;
      sw.reset();
      sw.start();
      for (var i = 0; i < 60; i++) {
        pos.jumpTo(pos.pixels + 200);
        await t.pump(const Duration(milliseconds: 16));
      }
      sw.stop();
      _report('preview scroll frame', sw, 60);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 3));
      await t.runAsync(notes.flush);
      notes.dispose();
    },
    skip: _skip != null,
    semanticsEnabled: false,
  );

  TerminalHub hubFor(List<_Proc> procs) => TerminalHub(
    starter: (exe, args, {workingDirectory, environment, rows = 24, columns = 80}) {
      final p = _Proc();
      procs.add(p);
      return p;
    },
    shell: '/bin/sh',
    workingDirectory: () => '/tmp',
  );

  testWidgets(
    'terminal panel',
    (t) async {
      final procs = <_Proc>[];
      final hub = hubFor(procs);
      await show(t, TerminalPanel(hub: hub));
      await t.pump();
      final term = hub.sessions.single.terminal;
      for (var i = 0; i < 12000; i++) {
        term.write('\x1b[${31 + i % 7}mline $i\x1b[0m some ordinary output with words and /a/path/$i.txt\r\n');
      }
      await t.pump();
      final sw = Stopwatch();
      for (var i = 0; i < 30; i++) {
        hub.sessions.single.rename('title $i');
        sw.start();
        await t.pump(const Duration(milliseconds: 16));
        sw.stop();
      }
      _report('terminal frame after a title change', sw, 30);
      sw.reset();
      for (var i = 0; i < 30; i++) {
        term.write('more $i\r\n');
        sw.start();
        await t.pump(const Duration(milliseconds: 16));
        sw.stop();
      }
      _report('terminal frame after one line', sw, 30);
      sw.reset();
      sw.start();
      for (var i = 0; i < 5; i++) {
        findTerminalMatches(term, '/a/path/9999');
      }
      sw.stop();
      _report('terminal find over ${term.buffer.lines.length} lines', sw, 5);
      await t.pumpWidget(const SizedBox());
      hub.dispose();
    },
    skip: _skip != null,
    semanticsEnabled: false,
  );

  test('terminal flood', () async {
    final procs = <_Proc>[];
    final hub = hubFor(procs);
    final s = hub.newShell();
    final line = 'src/some/file.dart:123: \x1b[31mwarning\x1b[0m: some text that fills the row a bit more\r\n';
    final data = utf8.encode(line * 60000);
    // One event per 1 KiB, as the PTY reader delivers it.
    var notified = 0;
    s.terminal.addListener(() => notified++);
    final all = Stopwatch()..start();
    for (var i = 0; i < data.length; i += 1024) {
      final part = Uint8List.fromList(data.sublist(i, i + 1024 > data.length ? data.length : i + 1024));
      Timer.run(() => procs.single.out.add(part));
    }
    Timer.run(() => procs.single.out.add(Uint8List.fromList(utf8.encode('THE END'))));
    var worst = 0;
    var turns = 0;
    var last = all.elapsedMicroseconds;
    // A frame asked for now runs after what is queued already.
    while (!s.terminal.buffer.getText().trimRight().endsWith('THE END')) {
      await Future<void>.delayed(Duration.zero);
      final now = all.elapsedMicroseconds;
      if (now - last > worst) worst = now - last;
      last = now;
      turns++;
    }
    // ignore: avoid_print
    print(
      'BENCH flood ${data.length ~/ 1024} KiB: ${all.elapsedMilliseconds} ms, longest wait for a turn '
      '${(worst / 1000).toStringAsFixed(1)} ms, $turns turns, $notified view notifications',
    );
    hub.dispose();
  }, skip: _skip);

  testWidgets(
    'clipboard panel',
    (t) async {
      late ClipboardHistoryController history;
      await t.runAsync(() async {
        history = ClipboardHistoryController(clipboard: _NoClipboard(), directory: dir);
        for (var i = 0; i < 50; i++) {
          await history.remember(ClipboardContent(text: 'Entry $i\n${'some longer clipboard text ' * 20}'));
        }
      });
      await show(
        t,
        ClipboardPanel(history: history, onSendToAi: (_) async {}, onPaste: (_) async {}),
        size: const Size(420, 800),
      );
      final mounted = find.byWidgetPredicate(
        (w) => w.key is ValueKey && '${(w.key! as ValueKey).value}'.startsWith('clipboard-menu-'),
        skipOffstage: false,
      );
      // ignore: avoid_print
      print('BENCH clipboard items mounted: ${mounted.evaluate().length} of 50');
      final sw = Stopwatch();
      for (var i = 0; i < 30; i++) {
        // What each 2 s clipboard check does twice.
        // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
        history.notifyListeners();
        sw.start();
        await t.pump(const Duration(milliseconds: 16));
        sw.stop();
      }
      _report('clipboard frame per notification', sw, 30);
      await t.pumpWidget(const SizedBox());
      history.dispose();
      await t.runAsync(history.flush);
    },
    skip: _skip != null,
    semanticsEnabled: false,
  );

  testWidgets(
    'settings',
    (t) async {
      late FakePlatform platform;
      late AppController c;
      await t.runAsync(() async {
        platform = await FakePlatform.create();
        await SettingsStore(platform.services.paths.settingsFile)
            .save(const AppSettings(backendMode: BackendMode.direct, micMode: MicMode.muted));
        c = AppController(
          platform: platform.services,
          confirmations: FakeConfirmations(),
          backendFactory: () => ScriptedBackend(),
          authManager: CodexAuthManager(path: '${platform.root.path}/no-auth.json'),
        );
        await c.init();
      });
      await show(t, SettingsView(controller: c));
      for (var i = 0; i < 5; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await t.pump(const Duration(milliseconds: 100));
      }
      final sw = Stopwatch();
      for (var i = 0; i < 30; i++) {
        t.element(find.byType(SettingsView)).markNeedsBuild();
        sw.start();
        await t.pump(const Duration(milliseconds: 16));
        sw.stop();
      }
      _report('settings rebuild', sw, 30);
      final slider = t.widgetList<Slider>(find.byType(Slider, skipOffstage: false)).firstOrNull;
      if (slider != null) {
        sw.reset();
        for (var i = 0; i < 30; i++) {
          sw.start();
          slider.onChanged!(slider.min + (slider.max - slider.min) * (i % 2 == 0 ? 0.2 : 0.4));
          await t.pump(const Duration(milliseconds: 16));
          sw.stop();
        }
        _report('settings slider step', sw, 30);
        slider.onChangeEnd!(slider.value);
      }
      await t.pumpWidget(const SizedBox());
      await t.runAsync(() async {
        await c.shutdown();
        await platform.dispose();
      });
      await t.pump(const Duration(seconds: 5));
    },
    skip: _skip != null,
    semanticsEnabled: false,
  );
}
