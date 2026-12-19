// Performs real drags and wheel scrolls on a separate X display and checks what
// a window there receives. Never run it on the desktop you are working on:
//
//   Xvfb :97 -screen 0 1280x720x24 & (and a window that logs X events)
//   WOI_POINTER_DISPLAY=:97 DISPLAY=:97 flutter test tool/linux_pointer_trial_test.dart
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:woi/platform/input_control.dart';
import 'package:woi/platform/linux/linux_input_control.dart';

const _window = r'''
import tkinter as tk
t = tk.Tk(); t.geometry("600x400+100+50"); t.title("pointer trial")
def out(*a): print(*a, flush=True)
t.bind("<ButtonPress>", lambda e: out("down", e.num, e.x_root, e.y_root))
# Tk 9 reports wheel buttons 4 and 5 only as MouseWheel.
t.bind("<MouseWheel>", lambda e: out("down", 4 if e.delta > 0 else 5, e.x_root, e.y_root))
t.bind("<ButtonRelease>", lambda e: out("up", e.num, e.x_root, e.y_root))
t.bind("<Motion>", lambda e: out("move", int(bool(e.state & 0x700)), e.x_root, e.y_root))
t.after(300, lambda: out("ready")); t.mainloop()
''';

void main() {
  final display = Platform.environment['WOI_POINTER_DISPLAY'];
  test('drag and scroll reach the window', () async {
    expect(Platform.environment['DISPLAY'], display);
    final seen = <String>[];
    final window = await Process.start('python3', ['-c', _window]);
    addTearDown(window.kill);
    window.stdout.transform(const SystemEncoding().decoder).listen((s) => seen.addAll(s.trim().split('\n')));
    while (!seen.contains('ready')) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final input = LinuxInputControl();
    Future<List<String>> record(Future<void> Function() action) async {
      seen.clear();
      final watch = Stopwatch()..start();
      await action();
      stdout.writeln('took ${watch.elapsedMilliseconds} ms');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      return [...seen];
    }

    const path = [Point(150, 100), Point(150, 300), Point(600, 300), Point(600, 120)];
    for (final button in [MouseButton.left, MouseButton.right]) {
      final events = await record(() => input.drag(path, button: button));
      final n = button == MouseButton.left ? 1 : 3;
      expect(events.where((e) => e.startsWith('down')), ['down $n 150 100']);
      expect(events.last, 'up $n 600 120');
      final held = events.where((e) => e.startsWith('move 1')).toList();
      expect(held, containsAllInOrder(['move 1 150 300', 'move 1 600 300', 'move 1 600 120']));
      stdout.writeln('${held.length} moves while held');
    }
    final near = await record(
      () => input.scroll(direction: ScrollDirection.down, distance: 50, at: const Point(333, 222)),
    );
    expect(near.where((e) => e.startsWith('down')), ['down 5 333 222']);
    final up = await record(
      () => input.scroll(direction: ScrollDirection.up, distance: 530, at: const Point(333, 222)),
    );
    expect(up.where((e) => e == 'down 4 333 222'), hasLength(10));
  }, skip: display == null);
}
