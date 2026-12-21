import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/app_controller.dart';
import 'package:woi/platform/android/android_bridge.dart';
import 'package:woi/platform/media_capture.dart';
import 'package:woi/platform/file_picker.dart';
import 'package:woi/core/auth/auth.dart';
import 'package:woi/core/context/compressor.dart';
import 'package:woi/core/models/message.dart';
import 'package:woi/core/pipeline/turn_pipeline.dart';
import 'package:woi/core/settings/settings.dart';
import 'package:woi/core/voice/backend_factory.dart';
import 'package:woi/core/voice/voice_backend.dart';
import 'package:woi/core/storage/history_store.dart';
import 'package:woi/ui/notes/note_editor.dart';
import 'package:woi/ui/notes/note_tabs.dart';
import 'package:woi/ui/screens/home_screen.dart';
import 'package:woi/ui/screens/settings_screen.dart';
import 'package:woi/ui/login/login_screen.dart';
import 'package:woi/ui/theme.dart';
import 'package:woi/ui/widgets/tab_strip.dart';
import 'package:woi/ui/widgets/banner.dart';
import 'package:woi/ui/widgets/voice_status.dart';
import 'package:woi/ui/widgets/input_bar.dart';
import 'package:woi/ui/widgets/contextual_find.dart';

import '../fakes/fakes.dart';

class _GateCompressor implements Compressor {
  final gate = Completer<CompressionResult>();
  @override
  Future<CompressionResult> compress(List<Message> messages, {required String model, String? previousSummary}) =>
      gate.future;
}

class _Env {
  late FakePlatform fp;
  late AppController c;
  ScriptedBackend? backend;
  Compressor? compressor;

  Future<void> start(WidgetTester t, {AppSettings? savedSettings}) async {
    await t.runAsync(() async {
      fp = await FakePlatform.create();
      if (savedSettings != null) await SettingsStore(fp.services.paths.settingsFile).save(savedSettings);
      c = AppController(
        platform: fp.services,
        confirmations: FakeConfirmations(),
        backendFactory: () => backend = ScriptedBackend(),
        authManager: CodexAuthManager(path: '${fp.root.path}/no-auth.json'),
        compressor: compressor,
      );
      await c.init();
    });
    expect(c.initError, isNull);
  }

  /// Saves [n] note-only conversations ("Note 1".."Note n", oldest first)
  /// and ends on a fresh, empty one.
  Future<void> seedNotes(WidgetTester t, int n) async {
    await t.runAsync(() async {
      for (var i = 1; i <= n; i++) {
        c.notes.setText('# Note $i\n\nbody $i\n');
        await c.notes.flush();
        await c.history.flush(c.pipeline.conversation);
        await Future<void>.delayed(const Duration(milliseconds: 5));
        await c.newConversation();
      }
    });
  }

  Future<void> stop(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    // An autosave can start during the last fake-time pump. Its file I/O is
    // real, but its continuation needs another fake-zone pump. Shutdown waits
    // for that write, so awaiting it entirely inside runAsync would deadlock.
    var stopped = false;
    Object? failure;
    StackTrace? failureStack;
    late Future<void> stopping;
    await t.runAsync(() async {
      stopping = c.shutdown().then<void>(
        (_) => stopped = true,
        onError: (Object error, StackTrace stack) {
          failure = error;
          failureStack = stack;
          stopped = true;
        },
      );
    });
    final watch = Stopwatch()..start();
    while (!stopped) {
      if (watch.elapsed >= const Duration(seconds: 15)) {
        fail('Controller shutdown did not finish while draining file I/O and widget callbacks.');
      }
      await t.runAsync(() => Future.any<void>([stopping, Future<void>.delayed(const Duration(milliseconds: 15))]));
      await t.pump(const Duration(milliseconds: 20));
    }
    if (failure != null) Error.throwWithStackTrace(failure!, failureStack!);
    await t.runAsync(fp.dispose);
    await t.pump(const Duration(seconds: 5));
  }
}

/// Lets real file IO (history, notes, settings) progress: each IO hop
/// completes in real time and continues on the next fake-time pump.
Future<void> _settle(WidgetTester t, [int ms = 300]) async {
  for (var i = 0; i < ms ~/ 15; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
    await t.pump(const Duration(milliseconds: 20));
  }
  await t.pump(const Duration(milliseconds: 400));
}

Future<void> _pumpHome(WidgetTester t, AppController c, Size size, {ValueListenable<double>? textScale}) async {
  await t.binding.setSurfaceSize(size);
  addTearDown(() => t.binding.setSurfaceSize(null));
  // Pumped in the real zone so the note tabs' history read (file IO)
  // completes.
  await t.runAsync(() async {
    await t.pumpWidget(
      MaterialApp(
        theme: buildWoiTheme(),
        builder: textScale == null
            ? null
            : (context, child) => ValueListenableBuilder<double>(
                valueListenable: textScale,
                child: child,
                builder: (context, scale, child) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
                  child: child!,
                ),
              ),
        home: HomeScreen(controller: c),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
  });
  await _settle(t);
}

/// Taps in the real zone so file IO started by the tap completes.
Future<void> _tapIo(WidgetTester t, Finder f) async {
  await t.runAsync(() async {
    await t.tap(f);
    await Future<void>.delayed(const Duration(milliseconds: 300));
  });
  await _settle(t);
}

Finder _tabs() => find.byWidgetPredicate((w) {
  final k = w.key;
  return k is ValueKey<String> && k.value.startsWith('note-tab-') && k.value != 'note-tab-more';
});

ConversationSummary _sum(String id, int minutesAgo) => ConversationSummary(
  id: id,
  title: 'T $id',
  updatedAt: DateTime(2026, 11, 3, 12).subtract(Duration(minutes: minutesAgo)),
  messageCount: 0,
);

/// Full diagnostics of a caught layout error (null when there was none).
String? _err(Object? e) => e == null ? null : (e is FlutterError ? e.toStringDeep() : '$e');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Match real compact/accessibility geometry instead of the test-only Ahem font.
  setUpAll(() async {
    for (final (family, asset) in [
      ('Inter', 'assets/fonts/Inter-Variable.ttf'),
      ('JetBrainsMono', 'assets/fonts/JetBrainsMono-Regular.ttf'),
    ]) {
      await (FontLoader(family)..addFont(rootBundle.load(asset))).load();
    }
  });

  testWidgets('a window wider than 700 always shows the chat on the right', (t) async {
    final env = _Env();
    await env.start(t, savedSettings: const AppSettings(micMode: MicMode.muted));
    addTearDown(() => env.stop(t));
    await _pumpHome(t, env.c, const Size(701, 800));
    await _settle(t);
    final pane = find.byKey(const ValueKey('chat-pane'));
    expect(pane, findsOneWidget);
    expect(t.getRect(pane).right, closeTo(701, 1));
    await _pumpHome(t, env.c, const Size(700, 800));
    await _settle(t);
    expect(pane, findsNothing, reason: '700 and narrower: one view at a time');
  });

  testWidgets('selected tab stays visible through viewport and text-scale changes without following manual scroll', (
    t,
  ) async {
    final env = _Env();
    await env.start(t, savedSettings: const AppSettings(micMode: MicMode.muted));
    final scale = ValueNotifier(1.0);
    addTearDown(scale.dispose);
    addTearDown(() => env.stop(t));
    await _pumpHome(t, env.c, const Size(1400, 900), textScale: scale);
    env.c.actions.showView(HomeView.settings);
    await _settle(t);
    final tab = find.byKey(const ValueKey('view-settings'));
    final viewport = find.ancestor(of: find.byType(HomeTabs), matching: find.byType(SingleChildScrollView));
    void expectSelectedVisible() {
      final bounds = t.getRect(viewport);
      final selected = t.getRect(tab);
      expect(selected.left, greaterThanOrEqualTo(bounds.left - .5));
      expect(selected.right, lessThanOrEqualTo(bounds.right + .5));
      expect(tab.hitTestable(), findsOneWidget);
    }

    expectSelectedVisible();
    await t.binding.setSurfaceSize(const Size(360, 860));
    await _settle(t, 150);
    expectSelectedVisible();
    scale.value = 2;
    await _settle(t, 150);
    expectSelectedVisible();

    final scroll = t.state<ScrollableState>(find.descendant(of: viewport, matching: find.byType(Scrollable)));
    scroll.position.jumpTo(0);
    await t.pump();
    expect(t.getRect(tab).right, greaterThan(t.getRect(viewport).right));
    await t.runAsync(() => env.c.updateSettings(env.c.settings.copyWith(echoCancellation: true)));
    await _settle(t, 150);
    expect(scroll.position.pixels, closeTo(0, .5), reason: 'Unrelated rebuilds respect deliberate tab scrolling.');
    for (final key in [LogicalKeyboardKey.digit1, LogicalKeyboardKey.digit4]) {
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(key);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await _settle(t, 150);
    }
    expectSelectedVisible();
    expect(env.c.actions.view.value, HomeView.settings);
    expect(t.takeException(), isNull);
  });

  testWidgets('short scaled chat keeps error actions reachable and diagnostics preserve draft and explicit recovery', (
    t,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final env = _Env();
    await env.start(
      t,
      savedSettings: const AppSettings(backendMode: BackendMode.direct, micMode: MicMode.muted),
    );
    final scale = ValueNotifier(2.0);
    addTearDown(scale.dispose);
    try {
      await _pumpHome(t, env.c, const Size(320, 400), textScale: scale);
      env.c.actions.showView(HomeView.chat);
      await _settle(t);
      expect(env.c.pipeline.status, SessionStatus.connected);
      final input = t.widget<InputBar>(find.byType(InputBar));
      final draft = input.draft!;
      final focus = input.focusNode!;
      await t.enterText(find.byKey(const ValueKey('composer-field')), 'Synthetic layout draft — no dispatch.');
      final value = draft.text.value;
      const detail =
          'Native capture release was not confirmed. Reconnect to recover the voice session. '
          'Diagnostic detail: SocketException: Failed host lookup: synthetic.invalid '
          '(OS Error: Name or service not known, errno = -2). The full diagnostic must remain available.';
      final oldBackend = env.backend!;
      oldBackend.emit(const BackendError(detail, fatal: true, code: 'live_capture_release_failed'));
      await _settle(t);
      expect(env.c.pipeline.status, SessionStatus.error);
      final banner = find.byType(WoiBanner);
      final pane = t.getRect(find.byKey(const ValueKey('chat-panel')));
      expect(
        t.getRect(banner).bottom,
        lessThanOrEqualTo(pane.bottom),
        reason: 'The whole banner must fit above the draft.',
      );
      for (final control in [find.text('Retry'), find.text('Details'), find.byTooltip('Dismiss')]) {
        expect(control.hitTestable(), findsOneWidget);
        expect(t.getRect(control).bottom, lessThanOrEqualTo(pane.bottom));
      }
      expect(focus.hasFocus, isTrue);
      expect(await t.runAsync(() => env.c.pipeline.sendText('Must not bypass capture recovery')), isFalse);
      expect(oldBackend.texts, isEmpty);

      await t.tap(find.text('Details'));
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.byWidgetPredicate((w) => w is SelectableText && w.data == detail), findsOneWidget);
      expect(find.text('Close').hitTestable(), findsOneWidget);
      final dialogScroll = find.descendant(of: find.byType(AlertDialog), matching: find.byType(SingleChildScrollView));
      await t.drag(dialogScroll, const Offset(0, -160));
      await t.pumpAndSettle();
      final dialogPosition = t
          .state<ScrollableState>(find.descendant(of: dialogScroll, matching: find.byType(Scrollable)).first)
          .position;
      expect(dialogPosition.pixels, greaterThan(0), reason: 'Long diagnostics remain scrollable at 200% text.');
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(draft.text.value, value);
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.keyK);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await t.pumpAndSettle();
      expect(focus.hasFocus, isTrue);
      expect(banner, findsOneWidget, reason: 'Reading details does not dismiss the error.');

      // The same route must also preserve pending attachments and keyboard
      // navigation when the composer moves back to the wide layout.
      await t.binding.setSurfaceSize(const Size(1400, 900));
      draft.addFiles([
        PickedFile(bytes: Uint8List.fromList([65, 66]), name: 'pending.txt', mimeType: 'text/plain'),
      ]);
      await _settle(t);
      final attachment = draft.attachments.single;
      Focus.of(t.element(find.text('Details'))).requestFocus();
      await t.pump();
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      Focus.of(t.element(find.text('Close'))).requestFocus();
      await t.pump();
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(Focus.of(t.element(find.text('Details'))).hasFocus, isTrue);
      expect(draft.attachments.single, same(attachment));
      expect(draft.text.value, value);
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.keyK);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await t.pumpAndSettle();
      expect(focus.hasFocus, isTrue);

      await t.tap(find.text('Retry'));
      await _settle(t);
      expect(env.c.pipeline.status, SessionStatus.connected, reason: 'Retry must perform explicit capture recovery.');
      expect(identical(env.backend, oldBackend), isFalse);
      expect(env.backend!.texts, isEmpty);
      expect(draft.attachments.single, same(attachment));
      expect(banner, findsNothing);
      expect(draft.text.value, value);
      expect(t.takeException(), isNull);
    } finally {
      debugDefaultTargetPlatformOverride = null;
      await env.stop(t);
    }
  });

  testWidgets('Android short scaled chat can scroll every error action into view above the composer', (t) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final env = _Env();
    await env.start(
      t,
      savedSettings: const AppSettings(backendMode: BackendMode.direct, micMode: MicMode.muted),
    );
    final scale = ValueNotifier(2.0);
    addTearDown(scale.dispose);
    addTearDown(() => env.stop(t));
    await _pumpHome(t, env.c, const Size(320, 400), textScale: scale);
    env.c.actions.showView(HomeView.chat);
    await _settle(t);
    final input = t.widget<InputBar>(find.byType(InputBar));
    await t.enterText(find.byKey(const ValueKey('composer-field')), 'Synthetic layout draft — no dispatch.');
    final value = input.draft!.text.value;
    env.backend!.emit(const BackendError('Synthetic connection diagnostic for a short Android pane.', fatal: true));
    await _settle(t);
    final bounds = t.getRect(find.byType(BannerStack));
    expect(bounds.height, greaterThanOrEqualTo(kTouchTarget));
    for (final control in [
      find.ancestor(of: find.text('Retry'), matching: find.byType(TextButton)),
      find.ancestor(of: find.text('Details'), matching: find.byType(TextButton)),
      find.byTooltip('Dismiss'),
    ]) {
      await t.ensureVisible(control);
      await t.pumpAndSettle();
      final rect = t.getRect(control);
      expect(rect.top, greaterThanOrEqualTo(bounds.top - .5));
      expect(rect.bottom, lessThanOrEqualTo(bounds.bottom + .5));
      expect(control.hitTestable(), findsOneWidget);
    }
    expect(find.byKey(const ValueKey('composer-field')).hitTestable(), findsOneWidget);
    expect(find.byKey(const ValueKey('send')).hitTestable(), findsOneWidget);
    expect(find.byKey(const ValueKey('screen-share')).hitTestable(), findsOneWidget);
    await t.tap(find.text('Details'));
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(input.draft!.text.value, value);
    await t.ensureVisible(find.byTooltip('Dismiss'));
    await t.tap(find.byTooltip('Dismiss'));
    await t.pumpAndSettle();
    expect(find.byType(WoiBanner), findsNothing);
    expect(input.draft!.text.value, value);
    expect(env.backend!.texts, isEmpty);
    expect(t.takeException(), isNull);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('Android screen share and attachment controls precede camera and keep native behavior', (t) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final calls = <String>[];
    final bridge = AndroidBridge.instance;
    bridge.sharing.value = false;
    bridge.screenCapture.value = const MediaCaptureState();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(AndroidBridge.method, (
      call,
    ) async {
      calls.add(call.method);
      if (call.method == 'shareStart') return {'state': 'active', 'revision': 1, 'frames': 1};
      if (call.method == 'shareStop') return {'state': 'inactive', 'revision': 2};
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        AndroidBridge.method,
        null,
      );
      bridge.sharing.value = false;
      bridge.screenCapture.value = const MediaCaptureState();
    });
    final env = _Env();
    await env.start(t, savedSettings: const AppSettings(micMode: MicMode.muted));
    for (final width in [320.0, 360.0, 600.0, 1200.0]) {
      await _pumpHome(t, env.c, Size(width, 850));
      final share = find.byKey(const ValueKey('screen-share'));
      final camera = find.byKey(const ValueKey('camera-toggle'));
      final attach = find.byKey(const ValueKey('attach-files'));
      expect(share, findsOneWidget);
      expect(find.ancestor(of: share, matching: find.byKey(const ValueKey('input-bar'))), findsOneWidget);
      expect(t.getRect(share).right, closeTo(t.getRect(attach).left, 0.1));
      expect(t.getRect(attach).right, closeTo(t.getRect(camera).left, 0.1));
      expect(t.getCenter(share).dy, closeTo(t.getCenter(camera).dy, 0.1));
      expect(t.getSize(share).width, greaterThanOrEqualTo(48));
      expect(find.byKey(const ValueKey('contextual-find-button')), findsOneWidget);
      expect(t.takeException(), isNull, reason: 'Android composer must fit at $width logical pixels.');
    }
    await t.tap(find.byKey(const ValueKey('screen-share')));
    await t.pump();
    expect(calls, ['shareStart']);
    expect(bridge.sharing.value, isTrue);
    await t.tap(find.byKey(const ValueKey('screen-share')));
    await t.pump();
    expect(calls, ['shareStart', 'shareStop']);
    expect(bridge.sharing.value, isFalse);

    await t.pumpWidget(
      MaterialApp(
        theme: buildWoiTheme(),
        home: Scaffold(body: WoiTabs(controller: env.c, embedded: true)),
      ),
    );
    await _settle(t);
    expect(
      find.byKey(const ValueKey('screen-share')),
      findsNothing,
      reason: 'The assist panel keeps its existing gate.',
    );
    await env.stop(t);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('filtered Settings controls remain usable when the find input loses focus', (t) async {
    final env = _Env();
    await env.start(t, savedSettings: const AppSettings(micMode: MicMode.muted, echoCancellation: true));
    addTearDown(() => env.stop(t));
    await _pumpHome(t, env.c, const Size(390, 850));
    env.c.actions.showView(HomeView.settings);
    await _settle(t);
    await t.tap(find.byKey(const ValueKey('contextual-find-button')));
    await t.pump();
    final input = find.byKey(const ValueKey('contextual-find-input'));
    await t.enterText(input, 'echo cancellation');
    await _settle(t);
    final settings = t.widget<SettingsView>(find.byType(SettingsView));
    final toggle = find.byType(Switch);
    expect(toggle.hitTestable(), findsOneWidget);
    await t.tap(toggle);
    await _settle(t);
    expect(env.c.settings.echoCancellation, isFalse);
    expect(settings.find!.query, 'echo cancellation');
    expect(find.text('Echo cancellation'), findsOneWidget);
    expect(input, findsOneWidget);
    final editable = t.widget<EditableText>(find.descendant(of: input, matching: find.byType(EditableText)));
    expect(editable.focusNode.hasFocus, isFalse);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pump();
    expect(input, findsNothing);
    expect(settings.find!.query, isEmpty);
    expect(t.takeException(), isNull);
  });

  testWidgets('top-bar find follows the current tab with Ctrl+F and no duplicate Settings field', (t) async {
    final env = _Env();
    await env.start(t, savedSettings: const AppSettings(micMode: MicMode.muted));
    env.c.notes.setText('# Plan\nunique note target');
    env.c.pipeline.conversation.messages.add(Message(kind: MessageKind.user, text: 'unique chat target'));
    await _pumpHome(t, env.c, const Size(320, 850));
    env.c.actions.showView(HomeView.settings);
    await _settle(t);
    expect(find.byKey(const ValueKey('settings-search')), findsNothing);
    expect(find.byKey(const ValueKey('contextual-find-button')), findsOneWidget);

    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyF);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await t.pump();
    final input = find.byKey(const ValueKey('contextual-find-input'));
    expect(input, findsOneWidget);
    await t.enterText(input, 'stop words');
    await _settle(t);
    final settings = t.widget<SettingsView>(find.byType(SettingsView));
    expect(settings.find!.matchCount, greaterThan(0));
    expect(find.text('Stop words'), findsOneWidget);
    final button = t.getRect(find.byKey(const ValueKey('contextual-find-button')));
    final popup = t.getRect(find.byKey(const ValueKey('contextual-find-popover')));
    expect(popup.top, greaterThanOrEqualTo(button.bottom));
    expect(popup.left, greaterThanOrEqualTo(0));
    expect(popup.right, lessThanOrEqualTo(320));

    env.c.actions.showView(HomeView.note);
    await _settle(t);
    expect(input, findsNothing);
    expect(settings.find!.query, isEmpty);
    await t.tap(find.byKey(const ValueKey('contextual-find-button')));
    await t.pump();
    await t.enterText(input, 'unique note');
    await _settle(t);
    final editor = t.state<NoteEditorState>(find.byType(NoteEditor));
    expect(editor.textController.selection.textInside(env.c.notes.text), 'unique note');

    env.c.actions.showView(HomeView.chat);
    await _settle(t);
    expect(input, findsNothing);
    await t.tap(find.byKey(const ValueKey('contextual-find-button')));
    await t.pump();
    await t.enterText(input, 'unique chat');
    await _settle(t);
    expect(find.byKey(const ValueKey('chat-find-current')), findsOneWidget);
    expect(find.text('1 / 1'), findsOneWidget);
    expect(
      t.getRect(find.byKey(const ValueKey('chat-find-current'))).top,
      greaterThanOrEqualTo(t.getRect(find.byKey(const ValueKey('contextual-find-popover'))).bottom),
      reason: 'The current match is readable below the floating panel at 320px.',
    );
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pump();
    expect(input, findsNothing);
    expect(find.byKey(const ValueKey('chat-find-current')), findsNothing);

    await _pumpHome(t, env.c, const Size(1200, 850));
    await t.tap(find.byKey(const ValueKey('note-editor-field')));
    await t.pump();
    await t.tap(find.byKey(const ValueKey('contextual-find-button')));
    await t.pump();
    await t.enterText(input, 'unique note');
    await _settle(t);
    expect(
      t.state<NoteEditorState>(find.byType(NoteEditor)).textController.selection.textInside(env.c.notes.text),
      'unique note',
    );
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pump();
    await t.tap(find.byKey(const ValueKey('composer-field')));
    await t.pump();
    await t.tap(find.byKey(const ValueKey('contextual-find-button')));
    await t.pump();
    await t.enterText(input, 'unique chat');
    await _settle(t);
    expect(
      find.byKey(const ValueKey('chat-find-current')),
      findsOneWidget,
      reason: 'The focused split pane owns find.',
    );
    expect(t.takeException(), isNull);
    await env.stop(t);
  });

  group('note tabs model', () {
    test('four most recent; the rest go to More', () {
      final all = [for (var i = 0; i < 7; i++) _sum('n$i', i)];
      final (tabs, rest) = splitNoteTabs(all, currentId: 'n0', currentTitle: 'Current');
      expect(tabs.map((t) => t.id), ['n0', 'n1', 'n2', 'n3']);
      expect(tabs.first.title, 'Current');
      expect(tabs.first.current, isTrue);
      expect(rest.map((t) => t.id), ['n4', 'n5', 'n6']);
    });

    test('an older current note replaces the last tab; an unsaved one comes first', () {
      final all = [for (var i = 0; i < 6; i++) _sum('n$i', i)];
      var (tabs, rest) = splitNoteTabs(all, currentId: 'n5', currentTitle: 'Old');
      expect(tabs.map((t) => t.id), ['n0', 'n1', 'n2', 'n5']);
      expect(rest.map((t) => t.id), ['n3', 'n4']);

      (tabs, rest) = splitNoteTabs(all, currentId: 'new', currentTitle: 'New note');
      expect(tabs.map((t) => t.id), ['new', 'n0', 'n1', 'n2']);
      expect(rest, hasLength(3));
    });
  });

  group('Run text', () {
    test('selection wins, else the cursor line, trimmed', () {
      const text = '# Plan\n  ls -la  \n\nlast';
      expect(runTextFor(const TextEditingValue(text: text, selection: TextSelection.collapsed(offset: 10))), 'ls -la');
      expect(
        runTextFor(const TextEditingValue(text: text, selection: TextSelection(baseOffset: 2, extentOffset: 6))),
        'Plan',
      );
      expect(
        runTextFor(
          TextEditingValue(
            text: text,
            selection: TextSelection.collapsed(offset: text.length),
          ),
        ),
        'last',
      );
      expect(runTextFor(const TextEditingValue(text: text, selection: TextSelection.collapsed(offset: 18))), '');
    });
  });

  group('HomeScreen layout', () {
    testWidgets('minimal header and an input bar with the status row', (t) async {
      final env = _Env();
      await env.start(t);
      await _pumpHome(t, env.c, const Size(1400, 900));

      for (final k in [
        'view-note',
        'view-terminal',
        'view-settings',
        'pane-divider',
        'chat-pane',
        'open-history',
        'input-bar',
        'composer-field',
        'mic-button',
        'voice-status-button',
        'context-indicator',
        'composer-controls',
      ]) {
        expect(find.byKey(ValueKey(k)), findsOneWidget, reason: k);
      }
      // The status lives inside the input bar.
      final bar = find.byKey(const ValueKey('input-bar'));
      for (final k in ['voice-status-button', 'context-indicator', 'mic-button', 'send']) {
        expect(
          find.descendant(of: bar, matching: find.byKey(ValueKey(k))),
          findsOneWidget,
          reason: k,
        );
      }
      expect(find.descendant(of: bar, matching: find.textContaining('gpt-live')), findsNothing);
      // No "Woi" title: the tabs start at the left edge, in order.
      expect(find.text('Woi'), findsNothing);
      // Wide: no Chat tab (the chat is docked on the right).
      final xs = [
        for (final v in kHomeTabs.keys)
          if (v != HomeView.chat) t.getTopLeft(find.byKey(ValueKey('view-${v.name}'))).dx,
      ];
      expect(xs.first, lessThan(24));
      for (var i = 1; i < xs.length; i++) {
        expect(xs[i], greaterThan(xs[i - 1]));
      }
      for (final l in ['Note', 'Terminal', 'Settings']) {
        expect(
          find.descendant(of: find.byType(HomeTabs), matching: find.text(l)),
          findsOneWidget,
          reason: l,
        );
      }

      // Mic mode toggle changes the setting.
      await t.tap(find.byKey(const ValueKey('mic-button')));
      await _settle(t);
      expect(env.c.settings.micMode, MicMode.muted);

      // Tapping the meter shows the breakdown.
      await t.tap(find.byKey(const ValueKey('context-indicator')));
      await t.pump(const Duration(milliseconds: 500));
      expect(find.textContaining('Compact now'), findsWidgets);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pump(const Duration(milliseconds: 500));

      await env.stop(t);
    });

    testWidgets('"Compacting memory…" ends with the compaction (no endless animation)', (t) async {
      final gated = _GateCompressor();
      final env = _Env()..compressor = gated;
      await env.start(t);
      await _pumpHome(t, env.c, const Size(1400, 900));
      final conv = env.c.pipeline.conversation;
      for (var i = 0; i < 6; i++) {
        conv.add(Message(kind: MessageKind.user, text: 'q' * 800));
        conv.add(Message(kind: MessageKind.assistant, text: 'a' * 800));
      }
      env.c.compactNow();
      await t.pump(const Duration(milliseconds: 100));
      expect(env.c.contextManager.compressing, isTrue);
      expect(t.widget<VoiceStatusButton>(find.byType(VoiceStatusButton)).mode, VoiceMode.compacting);
      gated.gate.completeError(Exception('Responses API error 429: The usage limit has been reached'));
      await _settle(t);
      expect(env.c.contextManager.compressing, isFalse);
      expect(t.widget<VoiceStatusButton>(find.byType(VoiceStatusButton)).mode, isNot(VoiceMode.compacting));
      await env.stop(t);
    });

    testWidgets('saved legacy PTT starts visibly off and one mic tap enables listening', (t) async {
      final env = _Env();
      await env.start(t, savedSettings: AppSettings.fromJson({'micMode': 'pushToTalk'}));
      await _pumpHome(t, env.c, const Size(400, 860));
      expect(env.c.settings.micMode, MicMode.pushToTalk);
      expect(t.widget<VoiceStatusButton>(find.byType(VoiceStatusButton)).mode, VoiceMode.idle);
      final mic = find.byKey(const ValueKey('mic-button'));
      expect(find.descendant(of: mic, matching: find.byIcon(Icons.mic_off_outlined)), findsOneWidget);
      await t.tap(mic);
      await _settle(t);
      expect(env.c.settings.micMode, MicMode.handsFree);
      expect(t.widget<VoiceStatusButton>(find.byType(VoiceStatusButton)).mode, VoiceMode.listening);
      expect(find.descendant(of: mic, matching: find.byIcon(Icons.mic_none_rounded)), findsOneWidget);
      expect(t.takeException(), isNull);
      await env.stop(t);
    });

    testWidgets('phone: compact controls keep 48dp targets and tap toggles microphone', (t) async {
      final env = _Env();
      await env.start(t);
      await _pumpHome(t, env.c, const Size(400, 860));
      expect(find.byKey(const ValueKey('mic-mode-menu')), findsNothing);
      expect(find.byKey(const ValueKey('split-toggle')), findsNothing);
      for (final k in ['voice-status-button', 'mic-button', 'note-new', 'note-tab-more', 'context-indicator', 'send']) {
        final f = find.byKey(ValueKey(k));
        final size = t.getSize(f);
        expect(size.height, greaterThanOrEqualTo(kTouchTarget), reason: k);
        expect(size.width, greaterThanOrEqualTo(kTouchTarget), reason: k);
      }
      await t.tap(find.byKey(const ValueKey('mic-button')));
      await _settle(t);
      expect(env.c.settings.micMode, MicMode.muted);
      await t.tap(find.byKey(const ValueKey('mic-button')));
      await _settle(t);
      expect(env.c.settings.micMode, MicMode.handsFree);
      expect(t.takeException(), isNull);
      await env.stop(t);
    });

    for (final size in const [Size(360, 740), Size(400, 860)]) {
      testWidgets('phone ${size.width.toInt()}x${size.height.toInt()}: tab strip fits, every tab opens', (t) async {
        final env = _Env();
        await env.start(t);
        await _pumpHome(t, env.c, size);
        expect(_err(t.takeException()), isNull);
        final strip = find.byType(HomeTabs);
        expect(t.getTopLeft(strip).dx, lessThan(8));
        // Six touch-size tabs are wider than 360: the strip scrolls next to the search button.
        final view = find.ancestor(of: strip, matching: find.byType(Scrollable)).first;
        expect(t.getTopRight(view).dx, lessThanOrEqualTo(size.width - kTouchTarget));
        // Actions stay together; status may wrap above on the narrowest phones.
        final status = find.byKey(const ValueKey('voice-status-button'));
        final mic = find.byKey(const ValueKey('mic-button'));
        final send = find.byKey(const ValueKey('send'));
        final field = find.byKey(const ValueKey('composer-field'));
        expect(find.byKey(const ValueKey('voice-label')), findsNothing);
        expect(find.byKey(const ValueKey('connection-status')), findsNothing);
        expect(t.getCenter(status).dy, lessThanOrEqualTo(t.getCenter(send).dy));
        expect(t.getCenter(mic).dy, closeTo(t.getCenter(send).dy, 1));
        expect(t.getTopLeft(send).dx, greaterThan(t.getTopLeft(mic).dx));
        expect(t.getBottomLeft(field).dy, lessThanOrEqualTo(t.getTopLeft(send).dy));
        expect(find.textContaining('gpt-live'), findsNothing);
        expect(find.byType(VoiceStatusButton), findsOneWidget);
        // Only the selected tab shows its label.
        expect(find.descendant(of: strip, matching: find.text('Note')), findsOneWidget);
        expect(find.descendant(of: strip, matching: find.text('Chat')), findsNothing);
        for (final v in HomeView.values) {
          final f = find.byKey(ValueKey('view-${v.name}'));
          expect(t.getSize(f).height, greaterThanOrEqualTo(kTouchTarget), reason: v.name);
          expect(t.getSize(f).width, greaterThanOrEqualTo(kTouchTarget), reason: v.name);
        }
        for (final (v, panel) in [
          (HomeView.chat, 'chat-panel'),
          (HomeView.clipboard, 'clipboard-view'),
          (HomeView.settings, 'settings-view'),
          (HomeView.terminal, 'terminal-view'),
          (HomeView.note, 'note-panel'),
        ]) {
          await t.ensureVisible(find.byKey(ValueKey('view-${v.name}')));
          await _tapIo(t, find.byKey(ValueKey('view-${v.name}')));
          expect(env.c.actions.view.value, v);
          expect(find.byKey(ValueKey(panel)), findsOneWidget, reason: panel);
          expect(find.descendant(of: strip, matching: find.text(kHomeTabs[v]!.$2)), findsOneWidget);
          expect(_err(t.takeException()), isNull, reason: v.name);
        }
        await env.stop(t);
      });
    }

    testWidgets('Settings is a tab: Ctrl+4, Ctrl+, and voice select it, Esc goes back', (t) async {
      final env = _Env();
      await env.start(t);
      await _pumpHome(t, env.c, const Size(700, 900));
      final a = env.c.actions;
      Future<void> ctrl(LogicalKeyboardKey k) async {
        await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await t.sendKeyEvent(k);
        await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await _settle(t, 150);
      }

      await ctrl(LogicalKeyboardKey.digit2);
      expect(a.view.value, HomeView.chat);
      await ctrl(LogicalKeyboardKey.digit4);
      expect(a.view.value, HomeView.settings);
      expect(find.byKey(const ValueKey('settings-view')), findsOneWidget);
      expect(find.byKey(const ValueKey('settings-group-connection')), findsOneWidget);
      // Inline: no route was pushed and the input bar stays.
      expect(find.byKey(const ValueKey('input-bar')), findsOneWidget);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(t, 150);
      expect(a.view.value, HomeView.chat);
      await ctrl(LogicalKeyboardKey.digit3);
      expect(a.view.value, HomeView.terminal);
      await ctrl(LogicalKeyboardKey.digit1);
      expect(a.view.value, HomeView.note);
      await ctrl(LogicalKeyboardKey.comma);
      expect(a.view.value, HomeView.settings);
      // Ctrl+N from Settings starts a note and shows it (QA P3).
      await ctrl(LogicalKeyboardKey.keyN);
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await _settle(t, 150);
      expect(a.view.value, HomeView.note);
      expect(find.byKey(const ValueKey('settings-view')), findsNothing);
      await ctrl(LogicalKeyboardKey.comma);
      expect(a.view.value, HomeView.settings);

      // Voice: "show chat" / "open settings" select the tabs.
      final r1 = await t.runAsync(() => env.c.tools.dispatch('app_control', '{"action":"show_view","view":"chat"}'));
      await _settle(t, 150);
      expect(r1!.json, contains('"ok":true'));
      expect(find.byKey(const ValueKey('chat-panel')), findsOneWidget);
      await t.runAsync(() => env.c.tools.dispatch('app_control', '{"action":"show_view","view":"settings"}'));
      await _settle(t, 150);
      expect(find.byKey(const ValueKey('settings-view')), findsOneWidget);
      expect(find.byKey(const ValueKey('chat-panel')), findsNothing);
      await env.stop(t);
    });

    // Android starts the app in a bottom freeform window (100% x 70%): on a
    // MI 8 (393x817 dp) that is 393x572 dp with only the nav bar inset, and
    // the keyboard takes about half of it.
    testWidgets('phone: freeform window at 70% height, with and without the keyboard', (t) async {
      final env = _Env();
      await env.start(t);
      const dpr = 2.75;
      t.view.devicePixelRatio = dpr;
      t.view.physicalSize = const Size(393 * dpr, 572 * dpr);
      t.view.padding = const FakeViewPadding(bottom: 48 * dpr);
      t.view.viewPadding = const FakeViewPadding(bottom: 48 * dpr);
      addTearDown(t.view.reset);
      await t.runAsync(() async {
        await t.pumpWidget(
          MaterialApp(
            theme: buildWoiTheme(),
            home: HomeScreen(controller: env.c),
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await _settle(t);
      expect(t.takeException(), isNull);
      final mic = t.getRect(find.byKey(const ValueKey('mic-button')));
      expect(mic.bottom, lessThanOrEqualTo(572 - 48 + 0.5), reason: 'input bar above the nav bar');
      expect(mic.top, greaterThanOrEqualTo(0));

      // Keyboard up: ~260 dp of the 572.
      t.view.viewInsets = const FakeViewPadding(bottom: 260 * dpr);
      t.view.padding = FakeViewPadding.zero;
      await t.pump();
      await _settle(t);
      expect(t.takeException(), isNull);
      expect(t.getRect(find.byKey(const ValueKey('mic-button'))).bottom, lessThanOrEqualTo(572 - 260 + 0.5));
      // The note text keeps the room (tabs, toolbar and footer step aside).
      expect(t.getSize(find.byKey(const ValueKey('note-editor-field'))).height, greaterThan(60));

      // Maximized again (full screen with the status bar).
      t.view.viewInsets = FakeViewPadding.zero;
      t.view.physicalSize = const Size(393 * dpr, 817 * dpr);
      t.view.padding = const FakeViewPadding(top: 30 * dpr, bottom: 48 * dpr);
      await t.pump();
      await _settle(t);
      expect(t.takeException(), isNull);

      await env.stop(t);
    });

    testWidgets('note tabs, More picker with search, and New note', (t) async {
      final env = _Env();
      await env.start(t);
      await env.seedNotes(t, 6);
      await _pumpHome(t, env.c, const Size(1400, 900));

      expect(find.byKey(const ValueKey('note-panel')), findsOneWidget);
      // Current (empty) note + the 3 most recent saved ones.
      expect(_tabs(), findsNWidgets(4));
      expect(find.text('New note'), findsOneWidget);
      expect(find.text('Note 6'), findsOneWidget);
      expect(find.text('Note 1'), findsNothing);
      expect(find.text('More (3)'), findsOneWidget);

      await _tapIo(t, find.byKey(const ValueKey('note-tab-more')));
      expect(find.byKey(const ValueKey('note-more-search')), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('note-more-item-'),
        ),
        findsNWidgets(3),
      );
      await t.enterText(find.byKey(const ValueKey('note-more-search')), 'note 1');
      await t.pump();
      expect(find.text('Note 1'), findsOneWidget);
      expect(find.text('Note 2'), findsNothing);
      await _tapIo(t, find.text('Note 1'));
      expect(env.c.notes.text, contains('body 1'));
      expect(find.byKey(const ValueKey('note-more-search')), findsNothing);

      // Clicking a tab opens that note.
      await _tapIo(t, find.text('Note 5'));
      expect(env.c.notes.text, contains('body 5'));

      // New note starts an empty one.
      final before = env.c.pipeline.conversation.id;
      await _tapIo(t, find.byKey(const ValueKey('note-new')));
      expect(env.c.pipeline.conversation.id, isNot(before));
      expect(env.c.notes.text, isEmpty);

      await env.stop(t);
    });

    testWidgets('Run sends the cursor line as a user turn shown in the chat', (t) async {
      final env = _Env();
      await env.start(t);
      await _pumpHome(t, env.c, const Size(700, 900));
      expect(env.c.pipeline.status, SessionStatus.connected);

      final editor = t.state<NoteEditorState>(find.byType(NoteEditor));
      env.c.notes.setText('# Plan\nlist the files in /tmp\n');
      await t.pump();
      editor.textController.selection = const TextSelection.collapsed(offset: 10);
      await t.pump();

      await t.tap(find.byKey(const ValueKey('note-run')));
      await _settle(t);
      final msgs = env.c.pipeline.conversation.messages;
      expect(msgs.last.kind, MessageKind.user);
      expect(msgs.last.text, 'list the files in /tmp');
      expect(env.backend!.texts, contains('list the files in /tmp'));

      // It is in the chat history.
      await t.tap(find.byKey(const ValueKey('view-chat')));
      await t.pump(const Duration(milliseconds: 500));
      expect(find.text('list the files in /tmp'), findsOneWidget);
      // Message text is plain Text, selectable through the transcript's
      // SelectionArea (no SelectableText per bubble).
      expect(
        find.ancestor(of: find.text('list the files in /tmp'), matching: find.byType(SelectionArea)),
        findsOneWidget,
      );

      await env.stop(t);
    });
  });

  group('Settings', () {
    late ContextualFindController settingsFind;

    Future<void> pumpSettings(WidgetTester t, _Env env, Size size) async {
      settingsFind = ContextualFindController();
      addTearDown(settingsFind.dispose);
      await t.binding.setSurfaceSize(size);
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(
        MaterialApp(
          theme: buildWoiTheme(),
          home: Scaffold(
            body: SettingsView(controller: env.c, find: settingsFind),
          ),
        ),
      );
      await _settle(t);
    }

    Future<void> choose(WidgetTester t, String id, String label) async {
      final field = find.byKey(ValueKey('select-$id'));
      await _showInSettings(t, field);
      await t.tap(field);
      await _settle(t);
      await t.tap(find.text(label).hitTestable().last);
      await _settle(t);
    }

    Future<void> search(WidgetTester t, String query) async {
      settingsFind.setQuery(query);
      await _settle(t);
    }

    testWidgets('backend and audio choices preserve saved models and compatible voices', (t) async {
      GptLiveHook.register((_) => ScriptedBackend());
      addTearDown(GptLiveHook.unregister);
      final env = _Env();
      await env.start(
        t,
        savedSettings: const AppSettings(
          backendMode: BackendMode.apiKey,
          apiKey: 'qa-only-key',
          realtimeModel: 'custom-realtime-id',
          voice: 'echo',
          liveVoice: 'maple',
          micMode: MicMode.muted,
        ),
      );
      await pumpSettings(t, env, const Size(1000, 1000));
      expect(find.byKey(const ValueKey('codex-login-status')), findsNothing);
      expect(find.byKey(const ValueKey('setting-api-key')), findsOneWidget);
      final live = find.byKey(const ValueKey('radio-audio-model-gpt-live-1.2'));
      await _showInSettings(t, live);
      expect(t.widget<InkWell>(live).onTap, isNotNull);
      await _tapInSettings(t, live);
      expect(env.c.settings.backendMode, BackendMode.apiKeyLive);
      expect((env.c.settings.voiceModel, env.c.settings.realtimeModel), ('gpt-live-1.2', 'custom-realtime-id'));
      expect((env.c.settings.voice, env.c.settings.liveVoice), ('echo', 'maple'));
      expect(find.byKey(const ValueKey('setting-api-key')), findsOneWidget);
      final newer = find.byKey(const ValueKey('select-audio-model'));
      await _showInSettings(t, newer);
      for (final item in t.widget<DropdownButton<(AudioModelFamily, String)>>(newer).items!) {
        final (family, id) = item.value!;
        expect(item.enabled, family == AudioModelFamily.realtime || liveModelSeesVideo(id), reason: id);
      }
      unawaited(env.c.updateSettings(env.c.settings.copyWith(backendMode: BackendMode.apiKey)));
      await _settle(t);

      await _tapInSettings(t, find.byKey(const ValueKey('radio-backend-codex')));
      expect(env.c.settings.backendMode, BackendMode.direct);
      expect(find.byKey(const ValueKey('codex-login-status')), findsOneWidget);
      expect(find.byKey(const ValueKey('setting-api-key')), findsNothing);
      expect(find.text('No usage data yet'), findsOneWidget);
      expect(env.c.settings.realtimeModel, 'custom-realtime-id');
      final audio = find.byKey(const ValueKey('select-audio-model'));
      await _showInSettings(t, audio);
      expect(t.widget<DropdownButton<(AudioModelFamily, String)>>(audio).value, (
        AudioModelFamily.realtime,
        'custom-realtime-id',
      ));
      await _tapInSettings(t, live);
      expect(env.c.settings.backendMode, BackendMode.gptLive);
      expect(env.c.settings.liveVoice, 'maple');
      final marin = find.byKey(const ValueKey('radio-voice-marin'));
      await _showInSettings(t, marin);
      expect(t.widget<InkWell>(marin).onTap, isNull);
      expect(env.c.settings.voice, 'echo');
      await choose(t, 'voice', 'Cove');
      expect(env.c.settings.liveVoice, 'cove');
      expect(env.c.settings.voiceModel, 'gpt-live-1.2');
      expect(env.c.settings.backendMode, BackendMode.gptLive);
      // 1.2 clicks by itself: the pointer switch starts off, the one for realtime is kept.
      final luna = find.byKey(const ValueKey('use-luna-pointer-switch'));
      await _showInSettings(t, luna);
      expect(t.widget<Switch>(luna).value, isFalse);
      await _tapInSettings(t, luna);
      expect(env.c.settings.livePointerAgent, isTrue);
      expect(env.c.settings.useLunaPointer, isTrue);
      await _tapInSettings(t, find.byKey(const ValueKey('radio-audio-model-gpt-realtime-2.1')));
      await _tapInSettings(t, find.byKey(const ValueKey('radio-voice-marin')));
      expect(env.c.settings.backendMode, BackendMode.direct);
      expect(env.c.settings.realtimeModel, 'gpt-realtime-2.1');
      expect(env.c.settings.voice, 'marin');
      expect(env.c.settings.liveVoice, 'cove');
      final saved = await t.runAsync(() => SettingsStore(env.fp.services.paths.settingsFile).load());
      expect(saved!.toJson(), env.c.settings.toJson());
      expect(t.takeException(), isNull);
      await env.stop(t);
    });

    testWidgets('the screen video bitrate is set with a slider, off without a key', (t) async {
      final supported = screenVideoSupported;
      addTearDown(() => screenVideoSupported = supported);
      screenVideoSupported = true;
      final env = _Env();
      await env.start(
        t,
        savedSettings: const AppSettings(
          backendMode: BackendMode.apiKeyLive,
          voiceModel: 'gpt-live-1.2',
          apiKey: 'qa-only-key',
          micMode: MicMode.muted,
        ),
      );
      await pumpSettings(t, env, const Size(400, 800));
      await search(t, 'bitrate');
      final slider = find.byType(Slider);
      expect(slider, findsOneWidget);
      expect(find.text('1 Mbit/s'), findsOneWidget);
      t.widget<Slider>(slider).onChangeEnd!(8);
      await _settle(t);
      expect(env.c.settings.screenVideoKbps, 2000);
      expect(find.text('2 Mbit/s'), findsOneWidget);
      unawaited(env.c.updateSettings(env.c.settings.copyWith(liveScreenVideo: false)));
      await _settle(t);
      expect(t.widget<Slider>(slider).onChanged, isNull);
      expect(t.takeException(), isNull);
      await env.stop(t);
    });

    testWidgets('the screen video size is a choice, native by default, off without a key', (t) async {
      final supported = screenVideoSupported;
      addTearDown(() => screenVideoSupported = supported);
      screenVideoSupported = true;
      final env = _Env();
      await env.start(
        t,
        savedSettings: const AppSettings(
          backendMode: BackendMode.apiKeyLive,
          voiceModel: 'gpt-live-1.2',
          apiKey: 'qa-only-key',
          micMode: MicMode.muted,
        ),
      );
      await pumpSettings(t, env, const Size(400, 800));
      await search(t, 'video size');
      final size = find.byKey(const ValueKey('select-screen-video-size'));
      expect(t.widget<DropdownButton<int>>(size).value, 0);
      expect(find.text('Native (screen size)'), findsOneWidget);
      t.widget<DropdownButton<int>>(size).onChanged!(720);
      await _settle(t);
      expect(env.c.settings.screenVideoHeight, 720);
      expect(t.widget<DropdownButton<int>>(size).value, 720);
      unawaited(env.c.updateSettings(env.c.settings.copyWith(liveScreenVideo: false)));
      await _settle(t);
      expect(t.widget<DropdownButton<int>>(size).onChanged, isNull);
      expect(t.takeException(), isNull);
      await env.stop(t);
    });

    testWidgets('the screen video fps is typed, 10 by default, off without the video', (t) async {
      final supported = screenVideoSupported;
      addTearDown(() => screenVideoSupported = supported);
      screenVideoSupported = true;
      final env = _Env();
      await env.start(
        t,
        savedSettings: const AppSettings(
          backendMode: BackendMode.apiKeyLive,
          voiceModel: 'gpt-live-1.2',
          apiKey: 'qa-only-key',
          micMode: MicMode.muted,
        ),
      );
      await pumpSettings(t, env, const Size(400, 800));
      await search(t, 'video fps');
      final fps = find.byKey(const ValueKey('setting-screen-video-fps'));
      expect(t.widget<TextField>(fps).controller!.text, '10');
      await t.enterText(fps, '5');
      await t.pump(const Duration(milliseconds: 800));
      await _settle(t);
      expect(env.c.settings.screenVideoFps, 5);
      await t.enterText(fps, '');
      await t.pump(const Duration(milliseconds: 800));
      await _settle(t);
      expect(env.c.settings.screenVideoFps, 5, reason: 'an empty field keeps the last number');
      unawaited(env.c.updateSettings(env.c.settings.copyWith(liveScreenVideo: false)));
      await _settle(t);
      expect(t.widget<TextField>(fps).enabled, isFalse);
      expect(t.takeException(), isNull);
      await env.stop(t);
    });

    testWidgets('who clicks and types with GPT-Live is a choice, off without the video', (t) async {
      final supported = screenVideoSupported;
      addTearDown(() => screenVideoSupported = supported);
      screenVideoSupported = true;
      final env = _Env();
      await env.start(
        t,
        savedSettings: const AppSettings(
          backendMode: BackendMode.apiKeyLive,
          voiceModel: 'gpt-live-1.2',
          apiKey: 'qa-only-key',
          micMode: MicMode.muted,
        ),
      );
      await pumpSettings(t, env, const Size(360, 740));
      await search(t, 'clicks and typing');
      final only = find.byKey(const ValueKey('radio-live-pointer-liveOnly'));
      expect(
        t.widget<RadioGroup<LivePointerControl>>(find.byType(RadioGroup<LivePointerControl>)).groupValue,
        LivePointerControl.both,
      );
      await t.tap(only);
      await _settle(t);
      expect(env.c.settings.livePointerControl, LivePointerControl.liveOnly);
      expect(find.textContaining('may stop early'), findsOneWidget);
      unawaited(env.c.updateSettings(env.c.settings.copyWith(liveScreenVideo: false)));
      await _settle(t);
      expect(t.widget<InkWell>(only).onTap, isNull);
      expect(t.takeException(), isNull);
      await env.stop(t);
    });

    testWidgets('recording quality offers what this device can record', (t) async {
      final env = _Env();
      await env.start(t, savedSettings: const AppSettings(micMode: MicMode.muted));
      await pumpSettings(t, env, const Size(360, 740));
      await search(t, 'khz');
      // The fake device has one microphone rate.
      expect(env.c.recordingRates, [24000, 16000]);
      expect(find.text('Standard (24 kHz)'), findsOneWidget);
      await t.tap(find.text('Standard (24 kHz)'));
      await _settle(t);
      expect(find.text('High (48 kHz)'), findsNothing);
      await t.tap(find.text('Small files (16 kHz)').last);
      await _settle(t);
      expect(env.c.settings.recordingRate, 16000);
      expect(t.takeException(), isNull);
      await env.stop(t);
    });

    testWidgets('image output and pointer settings save cleanly at phone width', (t) async {
      final env = _Env();
      await env.start(
        t,
        savedSettings: const AppSettings(backendMode: BackendMode.direct, micMode: MicMode.muted),
      );
      // Startup restores a previously muted mic unless WOI_MIC_MODE overrides it.
      final launchMicMode = env.c.settings.micMode;
      await pumpSettings(t, env, const Size(360, 740));
      expect(env.c.settings.imageModel, 'gpt-image-2.6-flare');
      expect(env.c.settings.imageQuality, 'low');
      await search(t, 'Image size');
      final size = find.byKey(const ValueKey('select-image-size'));
      expect(t.widget<DropdownButton<String>>(size).value, '1024x1024');
      await choose(t, 'image-size', '1536 × 1024');
      expect(env.c.settings.imageSize, '1536x1024');
      await search(t, 'Image format');
      expect(find.text('JPG'), findsOneWidget);
      expect(env.c.settings.imageFormat, 'jpeg');
      await _tapInSettings(t, find.byKey(const ValueKey('radio-image-format-webp')));
      expect(env.c.settings.imageFormat, 'webp');
      await search(t, 'pointer actions');
      final pointer = find.byKey(const ValueKey('use-luna-pointer-switch'));
      expect(t.widget<Switch>(pointer).value, isTrue);
      await _tapInSettings(t, pointer);
      expect(env.c.settings.lunaPointerActive, isFalse);
      expect(t.widget<Switch>(pointer).value, isFalse);
      final saved = await t.runAsync(() => SettingsStore(env.fp.services.paths.settingsFile).load());
      expect(saved!.imageSize, '1536x1024');
      expect(saved.imageFormat, 'webp');
      expect(saved.imageQuality, 'low');
      expect(saved.lunaPointerActive, isFalse);
      expect(saved.micMode, launchMicMode, reason: 'Image/pointer edits preserve the startup mic setting');
      expect(t.takeException(), isNull);
      await env.stop(t);
    });

    testWidgets('custom text and compression model edits persist independently', (t) async {
      final env = _Env();
      await env.start(t);
      await pumpSettings(t, env, const Size(1000, 900));
      await search(t, 'delegated');
      await choose(t, 'delegate-model', 'Custom model…');
      await t.enterText(find.byKey(const ValueKey('custom-delegate-model')), 'private-reasoner-v2');
      await t.pump(const Duration(milliseconds: 701));
      await _settle(t);
      expect(env.c.settings.delegateModel, 'private-reasoner-v2');
      expect(env.c.settings.compressionModel, 'gpt-6-luna');
      await search(t, 'Compression model');
      await choose(t, 'compression-model', 'Custom model…');
      await t.enterText(find.byKey(const ValueKey('custom-compression-model')), 'private-compactor-v3');
      await t.pump(const Duration(milliseconds: 701));
      await _settle(t);
      expect(env.c.settings.delegateModel, 'private-reasoner-v2');
      expect(env.c.settings.compressionModel, 'private-compactor-v3');
      await t.pumpWidget(const SizedBox());
      await _settle(t);
      final saved = await t.runAsync(() => SettingsStore(env.fp.services.paths.settingsFile).load());
      expect(saved!.delegateModel, 'private-reasoner-v2');
      expect(saved.compressionModel, 'private-compactor-v3');
      await env.stop(t);
    });

    testWidgets('one Advanced fold keeps tuning reachable and search opens only matching rows', (t) async {
      final env = _Env();
      await env.start(t);
      await pumpSettings(t, env, const Size(1000, 900));
      for (final id in ['connection', 'model', 'preferences']) {
        await _showInSettings(t, find.byKey(ValueKey('settings-group-$id')));
      }
      final advanced = find.byKey(const ValueKey('advanced-settings'));
      await _showInSettings(t, advanced);
      expect(advanced, findsOneWidget);
      expect(find.byKey(const ValueKey('setting-workspace')), findsNothing);
      expect(find.byKey(const ValueKey('settings-group-android')), findsNothing);
      await _tapInSettings(t, advanced);
      await _showInSettings(t, find.byKey(const ValueKey('setting-workspace')));
      expect(find.byKey(const ValueKey('setting-workspace')), findsOneWidget);
      await _tapInSettings(t, advanced);
      expect(find.byKey(const ValueKey('setting-workspace')), findsNothing);
      await search(t, 'stop word');
      expect(find.text('Stop word detection'), findsOneWidget);
      expect(find.byKey(const ValueKey('setting-stop-words')), findsOneWidget);
      expect(find.byKey(const ValueKey('settings-group-connection')), findsNothing);
      expect(advanced, findsOneWidget);
      await search(t, 'workspace');
      expect(find.byKey(const ValueKey('setting-workspace')), findsOneWidget);
      await search(t, 'delegated');
      expect(find.byKey(const ValueKey('select-delegate-model')), findsOneWidget);
      expect(advanced, findsNothing);
      await search(t, 'zzzz');
      expect(find.textContaining('No settings match'), findsOneWidget);
      await search(t, '');
      expect(find.byKey(const ValueKey('setting-workspace')), findsNothing);
      await env.stop(t);
    });

    testWidgets('the text model can be disabled and keeps its choice', (t) async {
      final env = _Env();
      await env.start(
        t,
        savedSettings: const AppSettings(backendMode: BackendMode.direct, delegateModel: 'gpt-6.1-sol'),
      );
      await pumpSettings(t, env, const Size(1000, 1000));
      await choose(t, 'delegate-model', 'Disabled');
      expect((env.c.settings.textModelEnabled, env.c.settings.delegateModel), (false, 'gpt-6.1-sol'));
      expect(find.byKey(const ValueKey('text-model-off-notice')), findsOneWidget);
      expect(find.textContaining('uses its own tools'), findsOneWidget);
      expect(env.c.tools.specs.map((s) => s.name), isNot(anyOf(contains('delegate_task'), contains('web_search'))));
      expect(env.c.tools.specs.map((s) => s.name), containsAll(['click_screen', 'type_text', 'read_file']));
      expect(env.c.contextInstructions, isNot(anyOf(contains('delegate_task'), contains('web_search'))));
      await choose(t, 'delegate-model', 'gpt-6-luna');
      expect((env.c.settings.textModelEnabled, env.c.settings.delegateModel), (true, 'gpt-6-luna'));
      expect(find.byKey(const ValueKey('text-model-off-notice')), findsNothing);
      expect(env.c.tools.specs.map((s) => s.name), containsAll(['delegate_task', 'web_search']));
      await env.stop(t);
    });

    testWidgets('effective text model and full usage reason update while Advanced is closed', (t) async {
      final env = _Env();
      await env.start(t, savedSettings: const AppSettings(delegateModel: 'gpt-6.1-sol'));
      await pumpSettings(t, env, const Size(1000, 1000));
      await _showInSettings(t, find.byKey(const ValueKey('select-delegate-model')));
      expect(find.byKey(const ValueKey('effective-text-model')), findsNothing);
      env.c.usage.updateFromHeaders({'x-codex-primary-used-percent': '90', 'x-codex-primary-window-minutes': '300'});
      await t.pump();
      expect(find.text('Active text model: gpt-6-luna'), findsOneWidget);
      expect(
        find.text('5h usage window has 10% left (< 20%): using gpt-6-luna instead of gpt-6.1-sol'),
        findsOneWidget,
      );
      expect(env.c.settings.delegateModel, 'gpt-6.1-sol');
      expect(find.byKey(const ValueKey('settings-group-diagnostics')), findsNothing);
      env.c.usage.updateFromHeaders({'x-codex-primary-used-percent': '30', 'x-codex-primary-window-minutes': '300'});
      await t.pump();
      expect(find.byKey(const ValueKey('effective-text-model')), findsNothing);
      await env.stop(t);
    });

    testWidgets('pending model draft and caret survive auth notifications and unrelated external settings', (t) async {
      final env = _Env();
      await env.start(t, savedSettings: const AppSettings(delegateModel: 'stored-custom-model'));
      await pumpSettings(t, env, const Size(1000, 900));
      await search(t, 'delegated');
      final field = find.byKey(const ValueKey('custom-delegate-model'));
      await t.enterText(field, 'pending-custom-model');
      final editor = t.widget<TextField>(field).controller!;
      editor.selection = const TextSelection.collapsed(offset: 7);
      await t.runAsync(
        () => env.c.updateSettings(env.c.settings.copyWith(theme: AppTheme.dark, confirmBeforeBash: false)),
      );
      await t.runAsync(env.c.refreshCodexAuth);
      env.c.usage.debugSet(null);
      await t.pump();
      expect(editor.text, 'pending-custom-model');
      expect(editor.selection, const TextSelection.collapsed(offset: 7));
      expect(env.c.settings.delegateModel, 'stored-custom-model');
      await t.pump(const Duration(milliseconds: 699));
      expect(env.c.settings.delegateModel, 'stored-custom-model');
      await t.pump(const Duration(milliseconds: 1));
      expect(env.c.settings.delegateModel, 'pending-custom-model');
      expect(env.c.settings.theme, AppTheme.dark);
      expect(env.c.settings.confirmBeforeBash, isFalse);
      expect(editor.selection, const TextSelection.collapsed(offset: 7));
      await _settle(t);
      final saved = await t.runAsync(() => SettingsStore(env.fp.services.paths.settingsFile).load());
      expect(saved!.delegateModel, 'pending-custom-model');
      expect(saved.theme, AppTheme.dark);
      await env.stop(t);
    });

    testWidgets('leaving Settings flushes a pending API key without losing an external backend change', (t) async {
      final env = _Env();
      await env.start(
        t,
        savedSettings: const AppSettings(backendMode: BackendMode.apiKey, apiKey: 'old-qa-key'),
      );
      await pumpSettings(t, env, const Size(1000, 900));
      final field = find.byKey(const ValueKey('setting-api-key'));
      await t.enterText(field, '  new-qa-key  ');
      await t.runAsync(() => env.c.updateSettings(env.c.settings.copyWith(backendMode: BackendMode.direct)));
      await t.pump();
      expect(field, findsNothing);
      expect(env.c.settings.apiKey, 'old-qa-key');
      await t.pumpWidget(const SizedBox());
      expect(env.c.settings.apiKey, 'new-qa-key');
      expect(env.c.settings.backendMode, BackendMode.direct);
      await _settle(t);
      final saved = await t.runAsync(() => SettingsStore(env.fp.services.paths.settingsFile).load());
      expect(saved!.apiKey, 'new-qa-key');
      expect(saved.backendMode, BackendMode.direct);
      await env.stop(t);
    });

    testWidgets('selected model dropdown remains a full touch target on narrow and desktop layouts', (t) async {
      final env = _Env();
      await env.start(t);
      for (final size in [const Size(360, 740), const Size(1000, 900)]) {
        await pumpSettings(t, env, size);
        await search(t, 'delegated');
        final button = find.byKey(const ValueKey('select-delegate-model'));
        await _showInSettings(t, button);
        final bounds = t.getRect(button);
        expect(
          bounds.height,
          greaterThanOrEqualTo(kTouchTarget),
          reason: 'actual dropdown hit area at ${size.width}px',
        );
        // A decorated box can be tall while its child button stays too small.
        // The lower edge must actually open a menu and accept a new selection.
        await t.tapAt(Offset(bounds.center.dx, bounds.bottom - 2));
        await _settle(t);
        expect(find.text('Custom model…').hitTestable(), findsOneWidget);
        final selected = size.width < 600 ? 'gpt-6.1-sol' : 'gpt-6-luna';
        await t.tap(find.text(selected).hitTestable().last);
        await _settle(t);
        expect(env.c.settings.delegateModel, selected);
        expect(t.takeException(), isNull);
      }
      await env.stop(t);
    });

    testWidgets('Codex sign-in can be dismissed by Back or Escape without changing settings', (t) async {
      final env = _Env();
      await env.start(
        t,
        savedSettings: const AppSettings(backendMode: BackendMode.direct, realtimeModel: 'saved-audio'),
      );
      await pumpSettings(t, env, const Size(1000, 900));
      final before = env.c.settings.toJson();
      await t.tap(find.text('Sign in'));
      await _settle(t);
      expect(find.byType(LoginScreen), findsOneWidget);
      await t.tap(find.byType(BackButton));
      await _settle(t);
      expect(find.byType(LoginScreen), findsNothing);
      await t.tap(find.text('Sign in'));
      await _settle(t);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(t);
      expect(find.byType(LoginScreen), findsNothing);
      expect(env.c.settings.toJson(), before);
      expect(t.takeException(), isNull);
      await env.stop(t);
    });

    testWidgets('narrow settings preserve long custom values and reach Advanced controls without overflow', (t) async {
      GptLiveHook.register((_) => ScriptedBackend());
      addTearDown(GptLiveHook.unregister);
      const liveModel = 'private-audio-model-with-a-long-customer-specific-release-identifier-2026-11';
      const realtimeModel = 'another-private-realtime-model-with-a-long-release-identifier-2026-11';
      const unknownVoice = 'preserved-legacy-voice-with-a-long-identifier';
      final env = _Env();
      await env.start(
        t,
        savedSettings: const AppSettings(
          voiceModel: liveModel,
          realtimeModel: realtimeModel,
          liveVoice: unknownVoice,
          delegateModel: 'private-reasoning-model-with-a-long-release-identifier-2026-11',
          compressionModel: 'private-compression-model-with-a-long-release-identifier-2026-11',
        ),
      );
      await pumpSettings(t, env, const Size(360, 740));
      final audio = find.byKey(const ValueKey('select-audio-model'));
      await _showInSettings(t, audio);
      expect(t.widget<DropdownButton<(AudioModelFamily, String)>>(audio).value, (AudioModelFamily.live, liveModel));
      await t.tap(audio);
      await _settle(t);
      expect(t.takeException(), isNull);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(t);
      final voice = find.byKey(const ValueKey('select-voice'));
      await _showInSettings(t, voice);
      expect(t.widget<DropdownButton<String>>(voice).value, unknownVoice);
      await t.tap(voice);
      await _settle(t);
      expect(t.takeException(), isNull);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(t);
      for (final query in ['Compression model', 'Screenshot tiers', 'workspace']) {
        await search(t, query);
        expect(t.takeException(), isNull, reason: query);
      }
      await t.enterText(find.byKey(const ValueKey('setting-workspace')), ' /qa/custom/project ');
      await t.pumpWidget(const SizedBox());
      expect(env.c.settings.workspaceDir, '/qa/custom/project');
      expect(env.c.settings.voiceModel, liveModel);
      expect(env.c.settings.realtimeModel, realtimeModel);
      expect(env.c.settings.liveVoice, unknownVoice);
      await _settle(t);
      await pumpSettings(t, env, const Size(600, 740));
      await _tapInSettings(t, find.byKey(const ValueKey('advanced-settings')));
      await _showInSettings(t, find.byKey(const ValueKey('run-in-terminal-switch')));
      expect(t.takeException(), isNull);
      await _showInSettings(t, find.byKey(const ValueKey('settings-shortcuts')));
      expect(t.takeException(), isNull);
      await env.stop(t);
    });
  });
}

/// The settings list (the search field above it has a Scrollable too).
final _settingsList = find
    .descendant(of: find.byKey(const ValueKey('settings-list')), matching: find.byType(Scrollable))
    .first;

Future<void> _showInSettings(WidgetTester t, Finder f) async {
  t.state<ScrollableState>(_settingsList).position.jumpTo(0);
  await t.pump();
  await t.scrollUntilVisible(f, 200, scrollable: _settingsList);
  await Scrollable.ensureVisible(t.element(f), alignment: 0.5);
  await t.pump();
}

Future<void> _tapInSettings(WidgetTester t, Finder f) async {
  await _showInSettings(t, f);
  await t.tap(f);
  await _settle(t);
}
