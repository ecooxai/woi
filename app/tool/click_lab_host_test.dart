// Serves the real Model Click Lab with the Codex login for qa/click_lab_live_trial.py.
// Does nothing unless WOI_LAB_URL_FILE names a file for the local launch URL.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/auth/auth.dart';
import 'package:woi/core/lab/model_click_lab.dart';
import 'package:woi/core/lab/model_click_lab_backend.dart';
import 'package:woi/core/auth/pkce_login.dart';
import 'package:woi/core/settings/settings.dart';

class _WriteUrl implements PlatformUrlOpener {
  _WriteUrl(this.file);
  final File file;
  @override
  Future<bool> open(Uri url, {bool keepAlive = false}) async {
    await file.writeAsString('$url');
    return true;
  }
}

void main() {
  final path = Platform.environment['WOI_LAB_URL_FILE'];
  test(
    'serve the lab until the URL file is removed',
    () async {
      final file = File(path!);
      final evidence = await Directory.systemTemp.createTemp('woi-lab-live-');
      final manager = CodexAuthManager();
      final lab = ModelClickLab(
        backend: AppModelClickLabBackend(
          credentials: (mode) => resolveCredentials(mode, '', manager: manager),
          settings: () => const AppSettings(),
          evidenceDirectory: evidence,
        ),
        opener: _WriteUrl(file),
        loadAsset: (name) => File('assets/model_click_lab/$name').readAsBytes(),
      );
      await lab.open();
      final watch = Stopwatch()..start();
      while (file.existsSync() &&
          watch.elapsed < const Duration(seconds: 100)) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      await lab.close();
      await evidence.delete(recursive: true);
    },
    skip: path == null,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
