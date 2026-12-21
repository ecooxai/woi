import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:woi/platform/linux/linux_input_control.dart';
import 'package:woi/tools/keyboard_tool.dart';
import 'package:woi/tools/tool_registry.dart';

/// Real key holds through xdotool, on a private X server only:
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

  test('xdotool hold arguments let go by themselves', () {
    expect(LinuxInputControl.holdArgs('ctrl+shift', const Duration(seconds: 11)), [
      'keydown',
      'ctrl+shift',
      'sleep',
      '11.0',
      'keyup',
      'ctrl+shift',
    ]);
  });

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
}
