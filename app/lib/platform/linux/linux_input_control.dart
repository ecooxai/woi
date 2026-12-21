import 'dart:math';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../control_feedback.dart';

import '../input_control.dart';
import 'exec_util.dart';
import 'x11_key_target.dart';

/// X11 input injection through xdotool.
class LinuxInputControl implements InputControl, DragInput, ScreenScrollInput, PasteKeysInput, KeyHoldInput {
  LinuxInputControl({X11Windows? windows, this.control}) : targets = KeyTargetResolver(windows ?? XpropWindows());

  final ControlGuard? control;
  ControlLease? _lease;

  /// Default `send_keys` target selection (active / remembered non-Woi window).
  final KeyTargetResolver targets;

  @override
  PasteKeys pasteKeys = PasteKeys.ctrlShiftV;

  String get _xdo => which('xdotool') ?? (throw MissingTool(['xdotool']));

  Future<String> _run(List<String> args) async {
    final lease = _lease;
    if (lease == null) {
      final r = await runChecked(_xdo, args, environment: x11Env());
      return '${r.stdout}';
    }
    await lease.check();
    final process = await Process.start(_xdo, args, environment: x11Env());
    final stdout = process.stdout.transform(utf8.decoder).join();
    final stderr = process.stderr.transform(utf8.decoder).join();
    final exit = process.exitCode;
    final code = await Future.any<int?>([exit, lease.whenCancelled.then((_) => null)]);
    if (code == null || lease.cancelled) {
      process.kill(ProcessSignal.sigkill);
      await exit;
      await Future.wait([stdout, stderr]);
      // Do not restore user's modifiers after a takeover.
      try {
        await runChecked(_xdo, ['keyup', ...typeReleases], environment: x11Env());
      } catch (_) {
        // Preserve takeover even if the target/display disappeared.
      }
      throw const ControlInterrupted();
    }
    final output = await stdout;
    final error = await stderr;
    if (code != 0) throw CommandFailed('xdotool', code, error);
    await lease.check();
    return output;
  }

  Future<T> _visible<T>(String kind, Future<T> Function() action, {String keys = '', int? x, int? y}) async {
    if (control == null) return action();
    return control!.run(
      kind,
      (lease) async {
        _lease = lease;
        try {
          return await action();
        } finally {
          _lease = null;
        }
      },
      keys: keys,
      x: x,
      y: y,
    );
  }

  static String _button(MouseButton b) => switch (b) {
    MouseButton.left => '1',
    MouseButton.middle => '2',
    MouseButton.right => '3',
  };

  @override
  Future<void> moveMouse(int x, int y) => _visible(
    'pointer',
    () async {
      await _run(['mousemove', '--sync', '$x', '$y']);
    },
    x: x,
    y: y,
  );

  @override
  Future<void> click(int x, int y, {MouseButton button = MouseButton.left}) => _visible(
    'pointer',
    () async {
      await _run(['mousemove', '--sync', '$x', '$y']);
      await _lease?.update(button: button.name);
      await _run(['click', _button(button)]);
    },
    x: x,
    y: y,
  );

  @override
  Future<void> doubleClick(int x, int y, {MouseButton button = MouseButton.left}) => _visible(
    'pointer',
    () async {
      await _run(['mousemove', '--sync', '$x', '$y']);
      await _lease?.update(button: button.name);
      await _run(['click', '--repeat', '2', '--delay', '80', _button(button)]);
    },
    x: x,
    y: y,
  );

  @override
  Future<void> drag(List<Point<int>> points, {MouseButton button = MouseButton.left, bool hold = false}) async {
    final args = dragArgs(points, button: button, hold: hold);
    await _visible(
      'pointer',
      () async {
        await _lease?.update(button: button.name);
        try {
          await _run(args);
        } catch (_) {
          // Stopped halfway: never leave the button pressed.
          try {
            await runChecked(_xdo, ['mouseup', _button(button)], environment: x11Env());
          } catch (_) {
            // The first error says more.
          }
          rethrow;
        }
      },
      x: points.first.x,
      y: points.first.y,
    );
  }

  /// One xdotool run for the whole drag. Small steps, because apps only start
  /// a drag (and drop targets only react) when they see the pointer travel;
  /// each requested point is reached about 0.1 s after the one before.
  static List<String> dragArgs(List<Point<int>> points, {MouseButton button = MouseButton.left, bool hold = false}) {
    if (points.length < 2) throw ArgumentError('A drag needs at least two points');
    var length = 0.0;
    for (var i = 1; i < points.length; i++) {
      length += points[i].distanceTo(points[i - 1]);
    }
    if (length == 0) throw ArgumentError('The drag points are all the same');
    final stride = max(15.0, length / 200);
    List<String> move(num x, num y) => ['mousemove', '${x.round()}', '${y.round()}'];
    return [
      ...move(points.first.x, points.first.y),
      ...['sleep', '0.05', 'mousedown', _button(button), 'sleep', hold ? '0.6' : '0.05'],
      for (var i = 1; i < points.length; i++)
        for (var n = max(1, (points[i].distanceTo(points[i - 1]) / stride).ceil()), k = 1; k <= n; k++) ...[
          ...move(
            points[i - 1].x + (points[i].x - points[i - 1].x) * k / n,
            points[i - 1].y + (points[i].y - points[i - 1].y) * k / n,
          ),
          // About 0.1 s from one requested point to the next, so that apps see the travel.
          ...['sleep', _stepPause(n)],
        ],
      ...['sleep', '0.08', 'mouseup', _button(button)],
    ];
  }

  /// Pause after each of the [steps] moves of one segment of a drag.
  static String _stepPause(int steps) => max(0.004, 0.1 / steps).toStringAsFixed(3);

  /// What one wheel notch scrolls in common apps (browsers: 53 px). X11 has no
  /// pixel scrolling for injected input, so a distance is only approximate.
  static const wheelNotch = 53;

  static List<String> wheelArgs(ScrollDirection direction, int distance) => [
    'click',
    '--repeat',
    '${max(1, (distance / wheelNotch).round())}',
    '--delay',
    '8',
    switch (direction) {
      ScrollDirection.up => '4',
      ScrollDirection.down => '5',
      ScrollDirection.left => '6',
      ScrollDirection.right => '7',
    },
  ];

  @override
  Future<Map<String, Object?>> scroll({
    required ScrollDirection direction,
    double amount = 1,
    int? distance,
    Point<int>? at,
    String strategy = 'auto',
  }) async {
    if (distance == null ? !(amount >= 0.1 && amount <= 5) : distance < 1 || distance > 10000) {
      throw ArgumentError('Scroll 0.1 to 5 viewports or 1 to 10000 pixels');
    }
    var point = at;
    var pixels = distance;
    if (point == null || pixels == null) {
      // The window the user works in: its middle, its size.
      final (win, active) = await targets.resolve(const KeyTarget());
      if (point == null && active?.id != win.id) await _run(['windowactivate', '--sync', win.id]);
      final out = await _run(['getwindowgeometry', '--shell', win.id]);
      int read(String key) => int.parse(
        RegExp('^$key=(-?\\d+)', multiLine: true).firstMatch(out)?[1] ?? (throw StateError('no window size')),
      );
      final width = read('WIDTH'), height = read('HEIGHT');
      point ??= Point(max(0, read('X') + width ~/ 2), max(0, read('Y') + height ~/ 2));
      final vertical = direction == ScrollDirection.up || direction == ScrollDirection.down;
      // A little less than the window, so a line or two stays in view.
      pixels ??= ((vertical ? height : width) * amount * 0.9).round();
    }
    final wheel = wheelArgs(direction, pixels);
    final target = point;
    await _visible(
      'pointer',
      () async {
        await _run(['mousemove', '--sync', '${target.x}', '${target.y}']);
        await _run(wheel);
      },
      x: target.x,
      y: target.y,
    );
    final steps = int.parse(wheel[2]);
    return {
      'direction': direction.name,
      if (distance == null) 'amount': amount else 'requested_distance': distance,
      'wheel_steps': steps,
      'approximate_distance': steps * wheelNotch,
      'delivery': 'dispatched',
      'backend': 'mouse_wheel',
    };
  }

  @override
  Future<void> typeText(String text) async {
    if (text.isEmpty) return;
    await _visible('keyboard', () async {
      await _run(typeArgs(text));
    }, keys: text);
  }

  /// Modifier keys released (and not restored) before typing.
  static const typeReleases = [
    'Shift_L',
    'Shift_R',
    'Control_L',
    'Control_R',
    'Alt_L',
    'Alt_R',
    'Super_L',
    'Super_R',
    'ISO_Level3_Shift',
  ];

  /// xdotool arguments for [typeText]. Not `type --clearmodifiers`: that saves
  /// and *restores* every active modifier, Caps Lock and held mouse button
  /// around the text (re-pressing them afterwards), which injected stray key
  /// events into the target (QA saw `2⌫Hello, world`) and can leave a button
  /// stuck after a click. Plain key-ups of the modifiers give clean text.
  static List<String> typeArgs(String text) => ['keyup', ...typeReleases, 'type', '--delay', '12', '--', text];

  /// The X server lets go of the keys a client pressed when it disconnects,
  /// so a held chord needs an xdotool that stays: it lets go by itself after
  /// [keyHoldBackstop], in case nothing else does.
  final _holders = <String, Process>{};
  static const keyHoldBackstop = Duration(seconds: 11);

  /// xdotool arguments that hold [chord] for [limit], then let it go.
  static List<String> holdArgs(String chord, Duration limit) => [
    'keydown',
    chord,
    'sleep',
    (limit.inMilliseconds / 1000).toStringAsFixed(1),
    'keyup',
    chord,
  ];

  Future<void> _stopHolder(Process? holder) async {
    if (holder == null) return;
    holder.kill();
    await holder.exitCode.timeout(const Duration(seconds: 2), onTimeout: () => -1);
  }

  @override
  Future<void> keyDown(KeyChord chord) => _visible('keyboard', () async {
    final name = xdotoolChord(chord);
    // Pressed again: the old holder goes first, or its exit would let go.
    await _stopHolder(_holders.remove(name));
    await _lease?.check();
    final holder = await Process.start(_xdo, holdArgs(name, keyHoldBackstop), environment: x11Env());
    _holders[name] = holder;
    final errors = holder.stderr.transform(utf8.decoder).join();
    unawaited(holder.stdout.drain<void>());
    unawaited(
      holder.exitCode.then((_) {
        if (identical(_holders[name], holder)) _holders.remove(name);
      }),
    );
    // A chord xdotool cannot press fails at once.
    final early = await holder.exitCode.timeout(const Duration(milliseconds: 150), onTimeout: () => -1);
    if (early > 0) throw CommandFailed('xdotool', early, await errors);
  }, keys: '$chord down');

  @override
  Future<void> keyUp(KeyChord chord) => _visible('keyboard', () async {
    final name = xdotoolChord(chord);
    final holder = _holders.remove(name);
    try {
      await _run(['keyup', name]);
    } finally {
      await _stopHolder(holder);
    }
  }, keys: '$chord up');

  @override
  Future<void> keyCombo(String combo) async {
    if (combo.trim().isEmpty) return;
    final chords = parseKeySequence(combo);
    await _visible('keyboard', () async {
      await _run(sendKeysArgs(chords));
    }, keys: chords.join(' '));
  }

  @override
  Future<SendKeysResult> sendKeys({String? keys, KeyAction? action, KeyTarget target = const KeyTarget()}) async {
    if (keys == null && action == null) {
      throw ArgumentError('keys or action required');
    }
    final List<KeyChord>? parsed = keys == null ? null : parseKeySequence(keys);
    final (win, active) = await targets.resolve(target);
    final chords = parsed ?? chordsForAction(action!, windowClass: win.wmClass, paste: pasteKeys);
    final needsFocus = active?.id != win.id;
    final restore = needsFocus && active != null && targets.isWoi(active) && shouldRestoreFocus(chords);
    await _visible('keyboard', () async {
      await _run(sendKeysArgs(chords, activate: needsFocus ? win.id : null, restore: restore ? active.id : null));
    }, keys: chords.join(' '));
    if (!needsFocus || !restore) targets.remembered = win.id;
    return SendKeysResult(
      chords: chords,
      windowTitle: win.title,
      windowClass: win.wmClass,
      windowId: win.id,
      activated: needsFocus,
    );
  }

  @override
  Future<void> rememberTargetWindow() async {
    await control?.reset();
    try {
      await targets.remember();
    } catch (_) {
      // No xdotool / X: send_keys reports the problem when used.
    }
  }

  @override
  Future<Point<int>> mouseLocation() async {
    final out = await _run(['getmouselocation', '--shell']);
    final x = RegExp(r'X=(\d+)').firstMatch(out);
    final y = RegExp(r'Y=(\d+)').firstMatch(out);
    if (x == null || y == null) {
      throw CommandFailed('xdotool getmouselocation', 0, 'unparseable: $out');
    }
    return Point(int.parse(x[1]!), int.parse(y[1]!));
  }
}

/// Converts one friendly chord through the same parser as [InputControl.sendKeys].
String normalizeKeyCombo(String combo) {
  final chords = parseKeySequence(combo);
  if (chords.length != 1) throw const FormatException('give one key chord');
  return xdotoolChord(chords.single);
}
