import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:woi/platform/linux/linux_input_control.dart';
import 'package:woi/tools/keyboard_tool.dart';
import 'package:woi/tools/tool_registry.dart';

/// Real XTest input through libxcb, on a private X server only:
///   Xvfb :117 & WOI_XVFB_TEST=1 DISPLAY=:117 flutter test test/linux_key_hold_native_test.dart
void main() {
  final display = Platform.environment['DISPLAY'] ?? '';
  final skip = Platform.environment['WOI_XVFB_TEST'] != '1'
      ? 'needs WOI_XVFB_TEST=1 and a private Xvfb DISPLAY'
      : const {':0', ':101', ':102', ':103'}.contains(display)
      ? 'never on a display someone uses'
      : null;

  Future<Set<int>> held() async {
    final r = await Process.run('xinput', ['query-state', 'Virtual core XTEST keyboard']);
    return {for (final m in RegExp(r'key\[(\d+)\]=down').allMatches('${r.stdout}')) int.parse(m.group(1)!)};
  }

  test('the keyboard tool holds keys down until key up, also pressed twice, and on its own lets go', () async {
    final tool = keyboardTool(LinuxInputControl(), holdLimit: const Duration(seconds: 2));
    Future<void> run(Map<String, Object?> args) async {
      await tool.handler(args, ToolInvocation(callId: 'c', name: 'keyboard'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }

    // Control_L 37, Shift_L 50, a 38 in the default Xvfb keymap.
    await run({'action': 'down', 'keys': 'ctrl+shift'});
    expect(await held(), {37, 50});
    await run({'action': 'down', 'keys': 'ctrl'});
    expect(await held(), {37, 50}, reason: 'the second press keeps it down');
    await run({'action': 'up'});
    expect(await held(), isEmpty);
    await run({'action': 'down', 'keys': 'a'});
    expect(await held(), {38});
    await run({'action': 'up', 'keys': 'a'});
    expect(await held(), isEmpty);
    await run({'action': 'down', 'keys': 'shift'});
    expect(await held(), {50});
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(await held(), isEmpty, reason: 'let go after the hold limit');
    await run({'keys': 'ctrl+shift'});
    expect(await held(), isEmpty, reason: 'a click of modifiers lets go');
  }, skip: skip);

  test('typed text reaches a real window, including characters the layout lacks', () async {
    final out = File('${Directory.systemTemp.path}/woi_xvfb_typed.txt');
    if (out.existsSync()) out.deleteSync();
    // xterm runs `cat` into the file; the window has focus without a WM.
    final term = await Process.start('xterm', ['-geometry', '80x10+0+0', '-e', 'sh', '-c', 'cat > ${out.path}']);
    try {
      await Future<void>.delayed(const Duration(seconds: 2));
      final c = LinuxInputControl();
      await c.click(100, 60);
      const text = 'Hello, World! ~/a-b_c "q" é€ 1+1=2';
      await c.typeText('$text\n');
      await c.keyCombo('ctrl+d');
      for (var i = 0; i < 30 && (!out.existsSync() || out.readAsStringSync().isEmpty); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(out.readAsStringSync(), '$text\n');
      expect(await held(), isEmpty);
    } finally {
      term.kill();
    }
  }, skip: skip ?? (Process.runSync('which', ['xterm']).exitCode != 0 ? 'xterm missing' : null));
}
