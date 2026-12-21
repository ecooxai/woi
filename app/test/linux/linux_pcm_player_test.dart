@TestOn('linux')
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:woi/platform/linux/linux_audio_io.dart';

void main() {
  // Regression: close() racing a warm-up spawn made the player respawn
  // forever (pw-play ~35 times a second, the app's main thread mostly in
  // fork()), one more loop per held GPT-Live reply.
  test('stop() then close() spawns no more players', () async {
    var spawns = 0;
    final player = linuxPcmPlayerForTest(() {
      spawns++;
      return ('cat', <String>[]);
    });
    player.write(Uint8List(960));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(spawns, 1);
    await player.stop(); // starts a warm spare
    await player.close(); // lands while that spare is still starting
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(spawns, 2);
  });

  test('close() during the first spawn spawns nothing more', () async {
    var spawns = 0;
    final player = linuxPcmPlayerForTest(() {
      spawns++;
      return ('cat', <String>[]);
    });
    player.write(Uint8List(960));
    await player.close();
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(spawns, 1);
    player.write(Uint8List(960));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(spawns, 1);
  });

  test('stop() during a spawn leaves exactly one warm player', () async {
    var spawns = 0;
    final player = linuxPcmPlayerForTest(() {
      spawns++;
      return ('cat', <String>[]);
    });
    player.write(Uint8List(960));
    await player.stop();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(spawns, 2);
    player.write(Uint8List(960)); // goes to the warm player, no new spawn
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(spawns, 2);
    await player.close();
  });
}
