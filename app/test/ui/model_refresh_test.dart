import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/app_controller.dart';
import 'package:woi/core/auth/auth.dart';
import 'package:woi/core/models/model_catalog.dart';
import 'package:woi/core/responses/reasoning.dart';
import 'package:woi/core/settings/settings.dart';
import 'package:woi/ui/screens/home_screen.dart';
import 'package:woi/ui/theme.dart';

import '../fakes/fakes.dart';

void main() {
  late FakePlatform fp;
  late AppController c;
  late ModelCatalog Function() answer;
  var checks = 0;

  Future<void> start() async {
    checks = 0;
    fp = await FakePlatform.create();
    c = AppController(
      platform: fp.services,
      confirmations: FakeConfirmations(),
      backendFactory: ScriptedBackend.new,
      authManager: CodexAuthManager(path: '${fp.root.path}/no-auth.json'),
      modelCatalogLoader: (_) async {
        checks++;
        return answer();
      },
    );
    await c.init();
    await c.updateSettings(
      c.settings.copyWith(backendMode: BackendMode.apiKey, apiKey: 'test-key', delegateModel: 'gpt-6.1-sol'),
    );
    await c.refreshModels(force: true);
  }

  Future<void> stop() async {
    await c.shutdown();
    await fp.dispose();
    registerListedReasoningEfforts(const {});
  }

  test('a new version is selected and saved; a failed check keeps the list', () async {
    answer = () => ModelCatalog(
      text: const ['gpt-6.2-sol', 'gpt-6.1-sol', 'gpt-6-luna'],
      efforts: const {
        'gpt-6.2-sol': ['low', 'medium'],
      },
      textListed: true,
      checkedAt: DateTime.now(),
    );
    await start();
    expect(c.settings.delegateModel, 'gpt-6.2-sol');
    expect(c.settings.compressionModel, 'gpt-6-luna');
    expect(reasoningEffortChoices('gpt-6.2-sol'), ['low', 'medium']);
    // Going back by hand sticks.
    await c.updateSettings(c.settings.copyWith(delegateModel: 'gpt-6.1-sol'));
    await c.refreshModels(force: true);
    expect(c.settings.delegateModel, 'gpt-6.1-sol');
    final before = checks;
    await c.refreshModels();
    expect(checks, before, reason: 'a check within the last minute is reused');
    await c.refreshCodexAuth();
    await c.refreshModels(force: true);
    expect(checks, greaterThan(before));
    answer = () => throw StateError('offline');
    await c.refreshModels(force: true);
    expect(c.models.text.first, 'gpt-6.2-sol');
    expect(c.models.notice, contains('Could not check models'));
    await stop();
  });

  testWidgets('each switch to the Settings tab checks models', (t) async {
    // An old check, so the one-minute reuse does not apply.
    answer = () => ModelCatalog(textListed: true, checkedAt: DateTime(2026));
    await t.binding.setSurfaceSize(const Size(1600, 900));
    await t.runAsync(start);
    await t.pumpWidget(
      MaterialApp(
        theme: buildWoiTheme(),
        home: HomeScreen(controller: c),
      ),
    );
    Future<void> settle() async {
      for (var i = 0; i < 20; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await t.pump(const Duration(milliseconds: 20));
      }
    }

    await settle();
    for (var i = 0; i < 2; i++) {
      final before = checks;
      await t.tap(find.byKey(const ValueKey('view-settings')));
      await settle();
      expect(checks, before + 1);
      await t.tap(find.byKey(const ValueKey('view-note')));
      await settle();
    }
    await t.pumpWidget(const SizedBox());
    await t.runAsync(stop);
    await t.binding.setSurfaceSize(null);
  });
}
