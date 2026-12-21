import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/app_controller.dart';
import 'package:woi/core/auth/auth.dart';
import 'package:woi/core/settings/settings.dart';
import 'package:woi/ui/screens/settings_screen.dart';
import 'package:woi/ui/theme.dart';
import 'package:woi/ui/widgets/contextual_find.dart';

import '../fakes/fakes.dart';

typedef _Controller = AppController;

Future<void> _stop(WidgetTester tester, _Controller controller, FakePlatform platform) async {
  await tester.pumpWidget(const SizedBox());
  // File persistence runs in real time but may resume in the widget fake zone.
  // Drain both while shutdown waits for any in-flight Settings autosave.
  var stopped = false;
  Object? failure;
  StackTrace? failureStack;
  late Future<void> stopping;
  await tester.runAsync(() async {
    stopping = controller.shutdown().then<void>(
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
      fail('Settings controller did not finish shutdown.');
    }
    await tester.runAsync(() => Future.any<void>([stopping, Future<void>.delayed(const Duration(milliseconds: 15))]));
    await tester.pump(const Duration(milliseconds: 20));
  }
  if (failure != null) Error.throwWithStackTrace(failure!, failureStack!);
  await tester.runAsync(platform.dispose);
  await tester.pump(const Duration(seconds: 5));
}

Future<void> _show(WidgetTester tester, Finder target) async {
  final list = find
      .descendant(of: find.byKey(const ValueKey('settings-list')), matching: find.byType(Scrollable))
      .first;
  tester.state<ScrollableState>(list).position.jumpTo(0);
  await tester.pump();
  await tester.scrollUntilVisible(target, 200, scrollable: list);
  await Scrollable.ensureVisible(tester.element(target), alignment: 0.5);
  await tester.pump();
}

void main() {
  testWidgets('Advanced settings add extra instructions and show the whole prompt with tools', (tester) async {
    late FakePlatform platform;
    late AppController controller;
    await tester.runAsync(() async {
      platform = await FakePlatform.create();
      await SettingsStore(platform.services.paths.settingsFile)
          .save(const AppSettings(backendMode: BackendMode.apiKey, apiKey: 'qa-key', micMode: MicMode.muted));
      controller = AppController(
        platform: platform.services,
        confirmations: FakeConfirmations(),
        backendFactory: () => ScriptedBackend(),
        authManager: CodexAuthManager(path: '${platform.root.path}/no-auth.json'),
      );
      await controller.init();
    });
    expect(controller.initError, isNull);
    addTearDown(() => _stop(tester, controller, platform));
    await tester.binding.setSurfaceSize(const Size(1000, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final search = ContextualFindController();
    addTearDown(search.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildWoiTheme(),
        home: Scaffold(
          body: SettingsView(controller: controller, find: search),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    expect(controller.contextInstructions, isNot(contains('Additional instructions from the user')));

    search.setQuery('system prompt');
    await tester.pump();
    final edit = find.byKey(const ValueKey('edit-extra-instructions'));
    await _show(tester, edit);
    expect(find.text('Add instructions'), findsOneWidget);
    await tester.tap(edit);
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('extra-instructions-field')), '  Answer in German.  ');
    await tester.tap(find.byKey(const ValueKey('save-extra-instructions')));
    await tester.pumpAndSettle();
    expect(controller.settings.extraInstructions, 'Answer in German.');
    expect(controller.contextInstructions, contains('Additional instructions from the user:\nAnswer in German.'));
    expect(find.byKey(const ValueKey('extra-instructions-preview')), findsOneWidget);
    expect(find.text('Edit instructions'), findsOneWidget);

    final view = find.byKey(const ValueKey('view-system-prompt'));
    await _show(tester, view);
    await tester.tap(view);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('system-prompt-view')), findsOneWidget);
    expect(find.textContaining('Voice model instructions'), findsOneWidget);
    expect(find.textContaining(RegExp(r'^Tools \(\d+\)')), findsOneWidget);
    expect(find.textContaining('Answer in German.'), findsWidgets);
    final tool = controller.contextTools.first.name;
    expect(find.textContaining('"name": "$tool"'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('system-prompt-view')), findsNothing);
  });
}
