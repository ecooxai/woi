import 'dart:io';

import '../key_chords.dart';
import 'x11_client.dart';

/// A top-level X11 client window.
class X11Window {
  const X11Window({
    required this.id,
    this.title = '',
    this.wmClass = '',
    this.pid,
    this.hidden = false,
    this.special = false,
  });

  /// X window id, in decimal.
  final String id;
  final String title;

  /// WM_CLASS instance and class, joined by a space ("xterm XTerm").
  final String wmClass;
  final int? pid;

  /// Minimized / not viewable.
  final bool hidden;

  /// Dock, desktop or similar (never a key target).
  final bool special;

  @override
  String toString() => '$id "$title" [$wmClass]';
}

/// The window queries `send_keys` needs (faked in tests).
abstract class X11Windows {
  Future<String?> activeId();

  /// Client windows, topmost first.
  Future<List<String>> stackingTopFirst();
  Future<X11Window?> info(String id);
}

/// Picks the window `send_keys` targets. Woi's own windows (this process,
/// or WM_CLASS woi) are never the default target.
class KeyTargetResolver {
  KeyTargetResolver(this.x, {int? selfPid}) : selfPid = selfPid ?? pid;

  final X11Windows x;
  final int selfPid;

  /// Focused non-Woi window at the start of the latest turn.
  String? remembered;

  bool isWoi(X11Window w) => w.pid == selfPid || RegExp(r'\bwoi\b', caseSensitive: false).hasMatch(w.wmClass);

  bool _usable(X11Window? w) => w != null && !w.special && !w.hidden && !isWoi(w);

  /// Remembers the active window if it is not Woi.
  Future<void> remember() async {
    final id = await x.activeId();
    if (id == null) return;
    final w = await x.info(id);
    if (_usable(w)) remembered = id;
  }

  /// The target window and the currently active one (to know whether the
  /// target must be focused first, and where focus goes back).
  Future<(X11Window target, X11Window? active)> resolve(KeyTarget t) async {
    final activeId = await x.activeId();
    final active = activeId == null ? null : await x.info(activeId);
    if (!t.isDefault) {
      final want = t.window!.trim().toLowerCase();
      bool matches(X11Window w) => w.title.toLowerCase().contains(want) || w.wmClass.toLowerCase().contains(want);
      if (active != null && _usable(active) && matches(active)) return (active, active);
      for (final id in await x.stackingTopFirst()) {
        final w = await x.info(id);
        if (w != null && !w.special && !isWoi(w) && matches(w)) return (w, active);
      }
      throw StateError('no window matching "${t.window}"');
    }
    if (_usable(active)) return (active!, active);
    final r = remembered;
    if (r != null) {
      final w = await x.info(r);
      if (_usable(w)) return (w!, active);
      remembered = null;
    }
    for (final id in await x.stackingTopFirst()) {
      final w = await x.info(id);
      if (_usable(w)) return (w!, active);
    }
    throw StateError('no window to send keys to (only Woi is open)');
  }
}

/// [X11Windows] read straight from the X server (EWMH properties).
class XcbWindows implements X11Windows {
  XcbWindows([XDisplay Function()? display]) : _display = display ?? XcbDisplay.shared;
  final XDisplay Function() _display;

  @override
  Future<String?> activeId() async {
    final id = activeX11Window(_display());
    return id == null ? null : '$id';
  }

  @override
  Future<List<String>> stackingTopFirst() async => [for (final id in x11StackingTopFirst(_display())) '$id'];

  @override
  Future<X11Window?> info(String id) async {
    final window = int.tryParse(id);
    if (window == null) return null;
    final x = _display();
    try {
      final types = x.property(window, '_NET_WM_WINDOW_TYPE')?.words ?? const <int>[];
      final states = x.property(window, '_NET_WM_STATE')?.words ?? const <int>[];
      final wmState = x.property(window, 'WM_STATE')?.words ?? const <int>[];
      final pid = x.property(window, '_NET_WM_PID')?.words ?? const <int>[];
      return describeWindow(
        id,
        wmClass: propertyText(x.property(window, 'WM_CLASS'), utf8: false),
        netWmName: propertyText(x.property(window, '_NET_WM_NAME')),
        wmName: propertyText(x.property(window, 'WM_NAME'), utf8: false),
        pid: pid.firstOrNull,
        types: {
          for (final t in _specialTypes)
            if (types.contains(x.atom(t))) t,
        },
        hidden: states.contains(x.atom('_NET_WM_STATE_HIDDEN')),
        wmState: wmState.firstOrNull,
      );
    } on XRequestFailed {
      return null; // gone meanwhile
    }
  }

  static const _specialTypes = [
    '_NET_WM_WINDOW_TYPE_DOCK',
    '_NET_WM_WINDOW_TYPE_DESKTOP',
    '_NET_WM_WINDOW_TYPE_SPLASH',
    '_NET_WM_WINDOW_TYPE_NOTIFICATION',
    '_NET_WM_WINDOW_TYPE_TOOLTIP',
  ];

  /// [wmClass] is the raw WM_CLASS ("xterm\0XTerm\0"); [types] the special
  /// window types it has; [wmState] WM_STATE's state (0 withdrawn, 3 iconic).
  static X11Window describeWindow(
    String id, {
    String wmClass = '',
    String netWmName = '',
    String wmName = '',
    int? pid,
    Set<String> types = const {},
    bool hidden = false,
    int? wmState,
  }) => X11Window(
    id: id,
    title: netWmName.isNotEmpty ? netWmName : wmName,
    wmClass: wmClass.split('\x00').where((s) => s.isNotEmpty).join(' '),
    pid: pid,
    hidden: hidden || wmState == 0 || wmState == 3,
    special: types.isNotEmpty,
  );
}

const _keysyms = {
  'enter': 'Return',
  'escape': 'Escape',
  'tab': 'Tab',
  'space': 'space',
  'backspace': 'BackSpace',
  'delete': 'Delete',
  'insert': 'Insert',
  'home': 'Home',
  'end': 'End',
  'pageup': 'Prior',
  'pagedown': 'Next',
  'up': 'Up',
  'down': 'Down',
  'left': 'Left',
  'right': 'Right',
  'plus': 'plus',
  'minus': 'minus',
  'period': 'period',
  'comma': 'comma',
  'slash': 'slash',
  'backslash': 'backslash',
  'semicolon': 'semicolon',
  'equal': 'equal',
  'print': 'Print',
  'menu': 'Menu',
  'capslock': 'Caps_Lock',
  'ctrl': 'Control_L',
  'shift': 'Shift_L',
  'alt': 'Alt_L',
  'super': 'Super_L',
};

/// Keysym names of [c] joined by "+" ("ctrl+shift+t", "Return").
String keysymChord(KeyChord c) => [
  if (c.modifiers.contains(KeyModifier.ctrl)) 'ctrl',
  if (c.modifiers.contains(KeyModifier.shift)) 'shift',
  if (c.modifiers.contains(KeyModifier.alt)) 'alt',
  if (c.modifiers.contains(KeyModifier.superKey)) 'super',
  keysymName(c.key),
].join('+');

/// X keysym name for a canonical [KeyChord.key].
String keysymName(String key) => _keysyms[key] ?? (RegExp(r'^f\d+$').hasMatch(key) ? key.toUpperCase() : key);

/// Keysyms [c] presses, modifiers first.
List<int> chordKeysyms(KeyChord c) {
  int sym(String name) => keysymNamed(name) ?? (throw FormatException('no X keysym for "$name"'));
  return [
    if (c.modifiers.contains(KeyModifier.ctrl)) sym('Control_L'),
    if (c.modifiers.contains(KeyModifier.shift)) sym('Shift_L'),
    if (c.modifiers.contains(KeyModifier.alt)) sym('Alt_L'),
    if (c.modifiers.contains(KeyModifier.superKey)) sym('Super_L'),
    sym(keysymName(c.key)),
  ];
}

/// Modifier keys released before and after keys and text, so that a
/// modifier still down does not change them. Plain key-ups: re-pressing the
/// held ones afterwards (as `xdotool --clearmodifiers` did) left keys stuck.
const kModifierReleases = [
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

/// Whether focus should go back to Woi after the keys: not when the keys
/// themselves switch windows (alt+tab, super).
bool shouldRestoreFocus(List<KeyChord> chords) => !chords.any(
  (c) =>
      (c.modifiers.contains(KeyModifier.alt) && c.key == 'tab') ||
      c.modifiers.contains(KeyModifier.superKey) ||
      c.key == 'super',
);
