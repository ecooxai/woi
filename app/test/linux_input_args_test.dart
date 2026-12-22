import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:woi/platform/input_control.dart';
import 'package:woi/platform/linux/linux_input_control.dart';
import 'package:woi/platform/linux/x11_client.dart';
import 'package:woi/platform/linux/x11_key_target.dart';

/// An X server that records the input it is sent. Keymap like Xvfb's: two
/// keysyms per keycode, codes 8..255, the rest empty.
class FakeX implements XDisplay {
  FakeX() {
    void put(int kc, int a, [int b = 0]) => _syms.set(kc, [a, b]);
    put(37, 0xffe3); // Control_L
    put(50, 0xffe1); // Shift_L
    put(64, 0xffe9); // Alt_L
    put(133, 0xffeb); // Super_L
    put(36, 0xff0d); // Return
    put(9, 0xff1b); // Escape
    put(65, 0x20); // space
    put(59, 0x2c, 0x3c); // comma <
    put(10, 0x31, 0x21); // 1 !
    const letters = 'qwertyuiop';
    for (var i = 0; i < letters.length; i++) {
      put(24 + i, letters.codeUnitAt(i)); // no shifted keysym: uppercase is implicit
    }
    put(38, 0x61); // a
  }

  final _syms = XKeyMap(8, 2, List.filled(248 * 2, 0));
  final events = <String>[];
  final changed = <int, List<int>>{};
  final down = <int>{};

  @override
  int get root => 1;

  String _name(int kc) {
    final s = _syms.sym(kc, 0);
    return switch (s) {
      0xffe3 => 'Control_L',
      0xffe1 => 'Shift_L',
      0xffe9 => 'Alt_L',
      0xffeb => 'Super_L',
      0xff0d => 'Return',
      0xff1b => 'Escape',
      0 => 'kc$kc',
      _ when s < 0x100 => String.fromCharCode(s),
      _ => 'U+${(s & 0xffffff).toRadixString(16)}',
    };
  }

  @override
  void key(int keycode, bool d) {
    // The server ignores a release of a key that is not down.
    if (!d && !down.contains(keycode)) return;
    d ? down.add(keycode) : down.remove(keycode);
    events.add('${d ? '+' : '-'}${_name(keycode)}');
  }

  @override
  void button(int b, bool d) => events.add('${d ? '+' : '-'}b$b');

  @override
  void motion(int x, int y) => events.add('@$x,$y');

  @override
  XKeyMap keyMap() => XKeyMap(_syms.minKeycode, _syms.perKeycode, List.of(_syms.syms));

  @override
  void setKeysyms(int keycode, List<int> keysyms) {
    changed[keycode] = keysyms;
    _syms.set(keycode, keysyms);
  }

  @override
  Point<int> pointer() => const Point(5, 6);

  @override
  Rectangle<int> geometry(int window) => const Rectangle(0, 0, 800, 600);

  @override
  int atom(String name) => name.hashCode & 0xffff;

  @override
  XProperty? property(int window, String name, {int maxWords = 2048}) => null;

  @override
  void clientMessage(int window, String type, List<int> data) => events.add('msg $type $window');

  @override
  void focus(int window) => events.add('focus $window');
}

void main() {
  test('legacy Linux shortcuts use complete common chords', () {
    expect(normalizeKeyCombo('Ctrl+Alt+Shift+A'), 'ctrl+shift+alt+a');
    expect(normalizeKeyCombo('Meta+Control+Shift+V'), 'ctrl+shift+super+v');
    expect(normalizeKeyCombo('ctrl++'), 'ctrl+plus');
    expect(normalizeKeyCombo('shift'), 'Shift_L');
    expect(() => normalizeKeyCombo('ctrl+alt+shift'), throwsFormatException);
    expect(() => normalizeKeyCombo('ctrl+c ctrl+v'), throwsFormatException);
  });

  test('typed text: modifiers let go first, Shift where the layout needs it, no stray keys', () async {
    final x = FakeX();
    final c = LinuxInputControl(display: () => x);
    x.down.add(37); // the user still holds Control
    await c.typeText('Hi, q!\r\n');
    expect(x.events.first, '-Control_L');
    final typed = x.events.skip(1).join(' ');
    expect(typed, contains('+, -,'));
    expect(typed, contains('+Shift_L +1 -1 -Shift_L'), reason: '! is the shifted 1');
    expect(typed, contains('+q -q'));
    expect(RegExp(r'\+Return').allMatches(typed), hasLength(1), reason: r'\r\n is one Return');
    expect(x.down, isEmpty, reason: 'nothing stays down');
  });

  test('a character the layout lacks borrows a spare keycode and gives it back', () async {
    final x = FakeX();
    final c = LinuxInputControl(display: () => x);
    await c.typeText('é€');
    final borrowed = x.changed.keys.toSet();
    expect(borrowed, hasLength(2));
    expect(borrowed.every((kc) => kc > 200), isTrue, reason: 'taken from the empty top of the map');
    expect(x.events, contains('+U+20ac'));
    expect(x.events, contains('+é'));
    for (final kc in borrowed) {
      expect(x.changed[kc], isEmpty, reason: 'given back afterwards');
    }
  });

  test('uppercase without a shifted keysym uses Shift and the letter key', () async {
    final x = FakeX();
    await LinuxInputControl(display: () => x).typeText('Q');
    expect(x.events, ['+Shift_L', '+q', '-q', '-Shift_L']);
    expect(x.changed, isEmpty);
  });

  test('a chord presses modifiers first and lets go in reverse', () async {
    final x = FakeX();
    await LinuxInputControl(display: () => x).keyCombo('ctrl+shift+a');
    expect(x.events, ['+Control_L', '+Shift_L', '+a', '-a', '-Shift_L', '-Control_L']);
  });

  test('key down holds until key up, also when pressed twice', () async {
    final x = FakeX();
    final c = LinuxInputControl(display: () => x);
    KeyChord k(String spec) => parseKeySequence(spec).single;
    await c.keyDown(k('ctrl'));
    await c.keyDown(k('shift'));
    expect(x.down, {37, 50});
    await c.keyDown(k('ctrl'));
    expect(x.down, {37, 50}, reason: 'pressed again: still one hold');
    await c.keyUp(k('ctrl'));
    expect(x.down, {50});
    await c.keyUp(k('shift'));
    expect(x.down, isEmpty);
  });

  test('a click moves, presses and lets go; a double click does it twice', () async {
    final x = FakeX();
    final c = LinuxInputControl(display: () => x);
    await c.click(10, 20, button: MouseButton.right);
    expect(x.events, ['@10,20', '+b3', '-b3']);
    x.events.clear();
    await c.doubleClick(1, 2);
    expect(x.events, ['@1,2', '+b1', '-b1', '+b1', '-b1']);
    expect(await c.mouseLocation(), const Point(5, 6));
  });

  test('a drag presses once, passes every point in small steps and releases once', () async {
    final x = FakeX();
    final watch = Stopwatch()..start();
    await LinuxInputControl(display: () => x).drag(const [Point(10, 10), Point(10, 110), Point(210, 110)]);
    expect(x.events.first, '@10,10');
    expect(x.events[1], '+b1');
    expect(x.events.last, '-b1');
    expect(x.events.where((e) => e.startsWith('+b') || e.startsWith('-b')), hasLength(2));
    final moves = [
      for (final e in x.events)
        if (e.startsWith('@')) Point(int.parse(e.substring(1).split(',')[0]), int.parse(e.split(',')[1])),
    ];
    expect(moves, containsAllInOrder(const [Point(10, 10), Point(10, 110), Point(210, 110)]));
    for (var i = 1; i < moves.length; i++) {
      expect(moves[i].distanceTo(moves[i - 1]), lessThanOrEqualTo(16));
    }
    expect(watch.elapsedMilliseconds, greaterThan(250), reason: 'about 0.1 s per segment');

    final path = LinuxInputControl.dragPath(const [Point(0, 0), Point(9000, 0)]);
    expect(path.length, lessThan(250));
    expect(path.fold<int>(0, (t, s) => t + s.$2), 100);
    expect(() => LinuxInputControl.dragPath(const [Point(1, 1)]), throwsArgumentError);
    expect(() => LinuxInputControl.dragPath(const [Point(1, 1), Point(1, 1)]), throwsArgumentError);
  });

  test('a scroll distance becomes the nearest number of wheel notches', () {
    expect(LinuxInputControl.wheelSteps(ScrollDirection.down, 50), (5, 1));
    expect(LinuxInputControl.wheelSteps(ScrollDirection.up, 530), (4, 10));
    expect(LinuxInputControl.wheelSteps(ScrollDirection.up, 1), (4, 1));
    expect(LinuxInputControl.wheelSteps(ScrollDirection.left, 1).$1, 6);
    expect(LinuxInputControl.wheelSteps(ScrollDirection.right, 1).$1, 7);
  });

  test('keysyms for chords and characters', () {
    expect(chordKeysyms(parseKeySequence('ctrl+shift+c').single), [0xffe3, 0xffe1, 0x63]);
    expect(chordKeysyms(parseKeySequence('alt+f4').single), [0xffe9, 0xffc1]);
    expect(keysymNamed('F35'), 0xffbe + 34);
    expect(charKeysym(0x0a), 0xff0d);
    expect(charKeysym(0xe9), 0xe9);
    expect(charKeysym(0x20ac), 0x010020ac);
    expect(XProperty(32, Uint8List.fromList([1, 0, 0, 0, 2, 0, 0, 0])).words, [1, 2]);
  });
}
