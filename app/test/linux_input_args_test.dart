import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:woi/platform/input_control.dart';
import 'package:woi/platform/linux/linux_input_control.dart';

void main() {
  test('legacy Linux shortcuts use complete common chords', () {
    expect(normalizeKeyCombo('Ctrl+Alt+Shift+A'), 'ctrl+shift+alt+a');
    expect(normalizeKeyCombo('Meta+Control+Shift+V'), 'ctrl+shift+super+v');
    expect(normalizeKeyCombo('ctrl++'), 'ctrl+plus');
    expect(normalizeKeyCombo('shift'), 'Shift_L');
    expect(() => normalizeKeyCombo('ctrl+alt+shift'), throwsFormatException);
    expect(() => normalizeKeyCombo('ctrl+c ctrl+v'), throwsFormatException);
  });

  test('typeText releases modifiers with key-ups instead of --clearmodifiers', () {
    final a = LinuxInputControl.typeArgs('Hello, world');
    expect(a, isNot(contains('--clearmodifiers')));
    expect(a.first, 'keyup');
    expect(a.sublist(a.indexOf('type')), ['type', '--delay', '12', '--', 'Hello, world']);
    expect(a, containsAll(['Shift_L', 'Control_L', 'Alt_L', 'Super_L']));
  });

  test('a drag presses once, passes every point in small steps and releases once', () {
    final a = LinuxInputControl.dragArgs(const [Point(10, 10), Point(10, 110), Point(210, 110)]);
    expect(a.take(8), ['mousemove', '10', '10', 'sleep', '0.05', 'mousedown', '1', 'sleep']);
    expect(a.sublist(a.length - 2), ['mouseup', '1']);
    expect(a.where((s) => s == 'mousedown' || s == 'mouseup'), hasLength(2));
    final moves = [
      for (final (i, s) in a.indexed)
        if (s == 'mousemove') Point(int.parse(a[i + 1]), int.parse(a[i + 2])),
    ];
    expect(moves, containsAllInOrder(const [Point(10, 10), Point(10, 110), Point(210, 110)]));
    // About 0.1 s for each segment.
    final down = a.indexOf('mousedown') + 4;
    final pauses = [
      for (final (i, s) in a.indexed)
        if (s == 'sleep' && i > down && i < a.length - 4) double.parse(a[i + 1]),
    ];
    expect(pauses.fold<double>(0, (t, p) => t + p), closeTo(0.2, 0.02));
    for (var i = 1; i < moves.length; i++) {
      expect(moves[i].distanceTo(moves[i - 1]), lessThanOrEqualTo(16));
    }
    final far = LinuxInputControl.dragArgs(const [Point(0, 0), Point(9000, 0)], button: MouseButton.right, hold: true);
    expect(far.where((s) => s == 'mousemove').length, lessThan(250));
    expect(far, containsAllInOrder(['mousedown', '3', 'sleep', '0.6']));
    expect(() => LinuxInputControl.dragArgs(const [Point(1, 1)]), throwsArgumentError);
    expect(() => LinuxInputControl.dragArgs(const [Point(1, 1), Point(1, 1)]), throwsArgumentError);
  });

  test('a scroll distance becomes the nearest number of wheel notches', () {
    expect(LinuxInputControl.wheelArgs(ScrollDirection.down, 50), ['click', '--repeat', '1', '--delay', '8', '5']);
    expect(LinuxInputControl.wheelArgs(ScrollDirection.up, 530)[2], '10');
    expect(LinuxInputControl.wheelArgs(ScrollDirection.up, 1), contains('4'));
    expect(LinuxInputControl.wheelArgs(ScrollDirection.left, 1).last, '6');
    expect(LinuxInputControl.wheelArgs(ScrollDirection.right, 1).last, '7');
  });

  test('text starting with a dash is not parsed as an option', () {
    final a = LinuxInputControl.typeArgs('-rf');
    expect(a.sublist(a.length - 2), ['--', '-rf']);
  });
}
