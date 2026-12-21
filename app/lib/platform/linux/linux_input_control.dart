import 'dart:async';
import 'dart:math';

import '../control_feedback.dart';

import '../input_control.dart';
import 'x11_client.dart';
import 'x11_key_target.dart';

/// X11 input injection straight to the X server (XTEST over libxcb).
class LinuxInputControl implements InputControl, DragInput, ScreenScrollInput, PasteKeysInput, KeyHoldInput {
  LinuxInputControl({X11Windows? windows, this.control, XDisplay Function()? display})
    : _display = display ?? XcbDisplay.shared,
      targets = KeyTargetResolver(windows ?? XcbWindows(display ?? XcbDisplay.shared));

  final ControlGuard? control;
  final XDisplay Function() _display;
  ControlLease? _lease;

  /// Default `send_keys` target selection (active / remembered non-Woi window).
  final KeyTargetResolver targets;

  @override
  PasteKeys pasteKeys = PasteKeys.ctrlShiftV;

  XKeyboard? _keyboard;

  XDisplay get _x => _display();

  /// The keyboard of the current connection, layout read again.
  XKeyboard _keys() {
    final x = _x;
    final k = _keyboard;
    final keyboard = k != null && identical(k.x, x) ? k : _keyboard = XKeyboard(x);
    return keyboard..refresh();
  }

  /// Keys and buttons the running action holds down; let go when it ends,
  /// also when it fails or the user takes over.
  final _downKeys = <int>{};
  final _downButtons = <int>{};

  void _key(int keycode, bool down) {
    _x.key(keycode, down);
    down ? _downKeys.add(keycode) : _downKeys.remove(keycode);
  }

  void _button(int button, bool down) {
    _x.button(button, down);
    down ? _downButtons.add(button) : _downButtons.remove(button);
  }

  /// Throws when the user took over.
  void _live() {
    if (_lease?.cancelled ?? false) throw const ControlInterrupted();
  }

  Future<void> _pause(int milliseconds) async {
    final wait = Future<void>.delayed(Duration(milliseconds: milliseconds));
    final lease = _lease;
    await (lease == null ? wait : Future.any<void>([wait, lease.whenCancelled]));
    _live();
  }

  Future<void> _finish() async {
    try {
      for (final b in _downButtons.toList()) {
        _button(b, false);
      }
      for (final k in _downKeys.toList()) {
        _key(k, false);
      }
      final keyboard = _keyboard;
      if (keyboard != null && keyboard.hasBorrowed) {
        // Let applications read the keys before the keycodes change back.
        await Future<void>.delayed(const Duration(milliseconds: 100));
        keyboard.giveBack();
      }
    } catch (_) {
      // The display went away; the first error says more.
    } finally {
      _downButtons.clear();
      _downKeys.clear();
    }
  }

  Future<T> _visible<T>(String kind, Future<T> Function() action, {String keys = '', int? x, int? y}) async {
    Future<T> run() async {
      try {
        _live();
        return await action();
      } finally {
        await _finish();
      }
    }

    if (control == null) return run();
    return control!.run(
      kind,
      (lease) async {
        _lease = lease;
        try {
          await lease.check();
          final result = await run();
          await lease.check();
          return result;
        } finally {
          _lease = null;
        }
      },
      keys: keys,
      x: x,
      y: y,
    );
  }

  static int _buttonNumber(MouseButton b) => switch (b) {
    MouseButton.left => 1,
    MouseButton.middle => 2,
    MouseButton.right => 3,
  };

  @override
  Future<void> moveMouse(int x, int y) => _visible('pointer', () async => _x.motion(x, y), x: x, y: y);

  Future<void> _clickAt(int x, int y, MouseButton button, int count) async {
    _x.motion(x, y);
    await _lease?.update(button: button.name);
    final b = _buttonNumber(button);
    for (var i = 0; i < count; i++) {
      if (i > 0) await _pause(80);
      _button(b, true);
      _button(b, false);
    }
  }

  @override
  Future<void> click(int x, int y, {MouseButton button = MouseButton.left}) =>
      _visible('pointer', () => _clickAt(x, y, button, 1), x: x, y: y);

  @override
  Future<void> doubleClick(int x, int y, {MouseButton button = MouseButton.left}) =>
      _visible('pointer', () => _clickAt(x, y, button, 2), x: x, y: y);

  @override
  Future<void> drag(List<Point<int>> points, {MouseButton button = MouseButton.left, bool hold = false}) async {
    final path = dragPath(points);
    final b = _buttonNumber(button);
    await _visible(
      'pointer',
      () async {
        await _lease?.update(button: button.name);
        _x.motion(points.first.x, points.first.y);
        await _pause(50);
        _button(b, true);
        await _pause(hold ? 600 : 50);
        for (final (p, pause) in path) {
          _x.motion(p.x, p.y);
          await _pause(pause);
        }
        await _pause(80);
        _button(b, false);
      },
      x: points.first.x,
      y: points.first.y,
    );
  }

  /// The pointer's way after the button goes down: small steps, because apps
  /// only start a drag (and drop targets only react) when they see the
  /// pointer travel. Each requested point is reached about 0.1 s after the
  /// one before. Pauses in milliseconds.
  static List<(Point<int>, int)> dragPath(List<Point<int>> points) {
    if (points.length < 2) throw ArgumentError('A drag needs at least two points');
    var length = 0.0;
    for (var i = 1; i < points.length; i++) {
      length += points[i].distanceTo(points[i - 1]);
    }
    if (length == 0) throw ArgumentError('The drag points are all the same');
    final stride = max(15.0, length / 200);
    return [
      for (var i = 1; i < points.length; i++)
        for (var n = max(1, (points[i].distanceTo(points[i - 1]) / stride).ceil()), k = 1; k <= n; k++)
          (
            Point(
              (points[i - 1].x + (points[i].x - points[i - 1].x) * k / n).round(),
              (points[i - 1].y + (points[i].y - points[i - 1].y) * k / n).round(),
            ),
            100 * k ~/ n - 100 * (k - 1) ~/ n,
          ),
    ];
  }

  /// What one wheel notch scrolls in common apps (browsers: 53 px). X11 has no
  /// pixel scrolling for injected input, so a distance is only approximate.
  static const wheelNotch = 53;

  /// Wheel button and number of notches for [distance] pixels.
  static (int, int) wheelSteps(ScrollDirection direction, int distance) => (
    switch (direction) {
      ScrollDirection.up => 4,
      ScrollDirection.down => 5,
      ScrollDirection.left => 6,
      ScrollDirection.right => 7,
    },
    max(1, (distance / wheelNotch).round()),
  );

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
      final id = int.parse(win.id);
      if (point == null && active?.id != win.id) await activateX11Window(_x, id);
      final g = _x.geometry(id);
      point ??= Point(max(0, g.left + g.width ~/ 2), max(0, g.top + g.height ~/ 2));
      final vertical = direction == ScrollDirection.up || direction == ScrollDirection.down;
      // A little less than the window, so a line or two stays in view.
      pixels ??= ((vertical ? g.height : g.width) * amount * 0.9).round();
    }
    final (button, steps) = wheelSteps(direction, pixels);
    final target = point;
    await _visible(
      'pointer',
      () async {
        _x.motion(target.x, target.y);
        for (var i = 0; i < steps; i++) {
          if (i > 0) await _pause(8);
          _button(button, true);
          _button(button, false);
        }
      },
      x: target.x,
      y: target.y,
    );
    return {
      'direction': direction.name,
      if (distance == null) 'amount': amount else 'requested_distance': distance,
      'wheel_steps': steps,
      'approximate_distance': steps * wheelNotch,
      'delivery': 'dispatched',
      'backend': 'mouse_wheel',
    };
  }

  /// Keycodes of the modifiers to let go of before keys and text.
  List<int> _modifierCodes(XKeyboard keyboard) => [
    for (final name in kModifierReleases) ?keyboard.keycodeOf(kKeysyms[name]!),
  ];

  /// Lets go of the modifiers, so that a key still down does not change the
  /// keys and text. Not restored afterwards except for the keys [keyDown]
  /// holds on purpose: re-pressing whatever was down before (xdotool's
  /// `--clearmodifiers`) left keys stuck and injected stray keys.
  void _releaseModifiers(XKeyboard keyboard) {
    for (final kc in _modifierCodes(keyboard)) {
      _x.key(kc, false);
    }
  }

  void _pressHeldAgain(XKeyboard keyboard) {
    final modifiers = _modifierCodes(keyboard).toSet();
    for (final kc in _holdCount.keys) {
      if (modifiers.contains(kc)) _x.key(kc, true);
    }
  }

  /// Presses and lets go of [keysym] (with Shift when the layout needs it).
  Future<void> _tap(XKeyboard keyboard, int keysym, int delay) async {
    final (kc, shift, borrowed) = keyboard.resolve(keysym);
    if (borrowed) await _pause(10);
    final shiftKey = shift ? keyboard.keycodeOf(kKeysyms['Shift_L']!) : null;
    if (shift && shiftKey == null) throw StateError('the keyboard layout has no Shift key');
    if (shiftKey != null) _key(shiftKey, true);
    _key(kc, true);
    await _pause(delay ~/ 2);
    _key(kc, false);
    if (shiftKey != null) _key(shiftKey, false);
    await _pause(delay - delay ~/ 2);
  }

  @override
  Future<void> typeText(String text) async {
    if (text.isEmpty) return;
    await _visible('keyboard', () async {
      final keyboard = _keys();
      _releaseModifiers(keyboard);
      final chars = text.runes.toList();
      for (var i = 0; i < chars.length; i++) {
        // A Windows line end is one Return.
        if (chars[i] == 0x0d && i + 1 < chars.length && chars[i + 1] == 0x0a) continue;
        _live();
        await _tap(keyboard, charKeysym(chars[i]), typeDelayMs);
      }
      _pressHeldAgain(keyboard);
    }, keys: text);
  }

  /// Time per typed character (a fast typist).
  static const typeDelayMs = 12;

  /// Time per chord.
  static const chordDelayMs = 40;

  /// Keycodes for [chord], modifiers first; Shift added when the key is on
  /// the shifted level. [borrow] lets a character the layout lacks use a
  /// spare keycode for a moment.
  List<int> _chordCodes(XKeyboard keyboard, KeyChord chord, {required bool borrow}) {
    final syms = chordKeysyms(chord);
    final codes = <int>[];
    for (final sym in syms.take(syms.length - 1)) {
      codes.add(keyboard.keycodeOf(sym) ?? (throw StateError('the keyboard layout has no ${keysymChord(chord)}')));
    }
    final found = keyboard.find(syms.last);
    final int key;
    if (found != null) {
      key = found.$1;
      final shift = keyboard.keycodeOf(kKeysyms['Shift_L']!);
      if (found.$2 && shift != null && !codes.contains(shift)) codes.add(shift);
    } else if (borrow) {
      key = keyboard.resolve(syms.last).$1;
    } else {
      throw StateError('the keyboard layout has no key for ${keysymChord(chord)}');
    }
    return [...codes, key];
  }

  Future<void> _pressChords(List<KeyChord> chords) async {
    final keyboard = _keys();
    _releaseModifiers(keyboard);
    for (final chord in chords) {
      _live();
      final codes = _chordCodes(keyboard, chord, borrow: true);
      for (final kc in codes) {
        _key(kc, true);
      }
      await _pause(chordDelayMs ~/ 2);
      for (final kc in codes.reversed) {
        _key(kc, false);
      }
      await _pause(chordDelayMs ~/ 2);
    }
    _releaseModifiers(keyboard);
    _pressHeldAgain(keyboard);
  }

  /// Chords [keyDown] holds, and how many holds press each keycode.
  final _holds = <String, (List<int>, Timer)>{};
  final _holdCount = <int, int>{};

  /// A held chord lets go by itself after this, in case nothing else does.
  static const keyHoldBackstop = Duration(seconds: 11);

  void _letGo(String name) {
    final hold = _holds.remove(name);
    if (hold == null) return;
    hold.$2.cancel();
    for (final kc in hold.$1.reversed) {
      final left = (_holdCount[kc] ?? 1) - 1;
      if (left > 0) {
        _holdCount[kc] = left;
        continue;
      }
      _holdCount.remove(kc);
      try {
        _x.key(kc, false);
      } catch (_) {
        // The display went away and with it the key.
      }
    }
  }

  @override
  Future<void> keyDown(KeyChord chord) => _visible('keyboard', () async {
    final name = keysymChord(chord);
    final codes = _chordCodes(_keys(), chord, borrow: false);
    // Pressed again: one hold, a new backstop.
    final old = _holds.remove(name);
    old?.$2.cancel();
    for (final kc in old?.$1 ?? const <int>[]) {
      _holdCount[kc] = (_holdCount[kc] ?? 1) - 1;
    }
    for (final kc in codes) {
      _x.key(kc, true);
      _holdCount[kc] = (_holdCount[kc] ?? 0) + 1;
    }
    _holdCount.removeWhere((_, n) => n <= 0);
    _holds[name] = (codes, Timer(keyHoldBackstop, () => _letGo(name)));
  }, keys: '$chord down');

  @override
  Future<void> keyUp(KeyChord chord) => _visible('keyboard', () async {
    final name = keysymChord(chord);
    if (_holds.containsKey(name)) return _letGo(name);
    // Not held by us: let go of its keys unless another hold presses them.
    for (final kc in _chordCodes(_keys(), chord, borrow: false).reversed) {
      if (!_holdCount.containsKey(kc)) _x.key(kc, false);
    }
  }, keys: '$chord up');

  @override
  Future<void> keyCombo(String combo) async {
    if (combo.trim().isEmpty) return;
    final chords = parseKeySequence(combo);
    await _visible('keyboard', () => _pressChords(chords), keys: chords.join(' '));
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
      if (needsFocus) {
        await activateX11Window(_x, int.parse(win.id));
        await _pause(80);
      }
      await _pressChords(chords);
      if (restore) {
        await _pause(50);
        await activateX11Window(_x, int.parse(active.id), wait: false);
      }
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
      // No X display: send_keys reports the problem when used.
    }
  }

  @override
  Future<Point<int>> mouseLocation() async => _x.pointer();
}

/// Converts one friendly chord through the same parser as [InputControl.sendKeys].
String normalizeKeyCombo(String combo) {
  final chords = parseKeySequence(combo);
  if (chords.length != 1) throw const FormatException('give one key chord');
  return keysymChord(chords.single);
}
