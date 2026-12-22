import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/app_controller.dart';
import 'package:woi/core/auth/auth.dart';
import 'package:woi/platform/platform_services.dart';

import 'fakes/fakes.dart';

void main() {
  late FakePlatform fp;
  late AppController c;
  final backends = <ScriptedBackend>[];
  (int, int)? screen;

  Future<void> start() async {
    final s = fp.services;
    c = AppController(
      platform: PlatformServices(
        paths: s.paths,
        audio: s.audio,
        screen: s.screen,
        input: s.input,
        shell: s.shell,
        files: s.files,
        viewer: s.viewer,
        screenSize: () async => screen,
      ),
      confirmations: FakeConfirmations(),
      backendFactory: () {
        final b = ScriptedBackend();
        backends.add(b);
        return b;
      },
      authManager: CodexAuthManager(path: '${fp.root.path}/no-auth.json'),
    );
    await c.init();
  }

  Future<String> saved() async {
    final file = File(fp.services.paths.settingsFile);
    return (jsonDecode(await file.readAsString()) as Map)['screenSize'] as String;
  }

  setUp(() async {
    fp = await FakePlatform.create();
    backends.clear();
    screen = (1000, 750);
  });
  tearDown(() async {
    await c.shutdown();
    await fp.dispose();
  });

  test('the first size is saved and named in the environment, without a change note', () async {
    await start();
    expect(c.settings.screenSize, '1000x750');
    expect(await saved(), '1000x750');
    expect(c.environmentNote(), contains('The screen is 1000 x 750 pixels.'));
    await c.checkScreenSize();
    for (final b in backends) {
      expect(b.resizes, isEmpty);
    }
  });

  test('a size changed while Woi was off is named at launch', () async {
    await start();
    await c.shutdown();
    screen = (800, 600);
    await start();
    expect(c.settings.screenSize, '800x600');
    expect(c.environmentNote(), contains('The screen is 800 x 600 pixels (changed from 1000x750 since Woi last ran).'));
  });

  test('a size changed while Woi runs is saved and told to the running session', () async {
    await start();
    final shot = c.toolEnv.lastScreenshot;
    screen = (800, 600);
    await c.checkScreenSize();
    expect(c.settings.screenSize, '800x600');
    expect(await saved(), '800x600');
    expect(c.environmentNote(), contains('The screen is 800 x 600 pixels.'));
    expect(c.toolEnv.lastScreenshot, isNull, reason: 'positions measured on the old screen are dropped (was $shot)');
    expect(backends, isNotEmpty);
    final told = [for (final b in backends) ...b.resizes];
    expect(told, hasLength(1));
    expect((told.single.$1, told.single.$2), (800, 600));
    expect(told.single.$3, contains('changed from 1000x750 to 800x600'));
    await c.checkScreenSize();
    expect(
      [for (final b in backends) ...b.resizes],
      hasLength(told.length),
      reason: 'the same size again says nothing',
    );
  });
}
