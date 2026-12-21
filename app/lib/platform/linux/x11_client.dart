import 'dart:convert';
import 'dart:ffi';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'exec_util.dart';

/// A request the X server refused (BadWindow, BadValue, ...).
class XRequestFailed implements Exception {
  const XRequestFailed(this.request, this.errorCode);
  final String request;
  final int errorCode;

  static const _names = {
    2: 'BadValue',
    3: 'BadWindow',
    5: 'BadAtom',
    8: 'BadMatch',
    9: 'BadDrawable',
    10: 'BadAccess',
    11: 'BadAlloc',
  };

  @override
  String toString() => 'X server refused $request (${_names[errorCode] ?? 'error $errorCode'})';
}

/// One window property as the server stores it.
class XProperty {
  const XProperty(this.format, this.bytes);

  /// 8, 16 or 32 bits per item.
  final int format;
  final Uint8List bytes;

  /// 32-bit items (windows, atoms, cardinals) in host order.
  List<int> get words => format == 32 ? bytes.buffer.asUint32List(bytes.offsetInBytes, bytes.length ~/ 4) : const [];
}

/// The core keyboard mapping: [perKeycode] keysyms for each keycode from
/// [minKeycode] on.
class XKeyMap {
  XKeyMap(this.minKeycode, this.perKeycode, this.syms);
  final int minKeycode;
  final int perKeycode;
  final List<int> syms;

  int get maxKeycode => minKeycode + syms.length ~/ perKeycode - 1;

  int sym(int keycode, int level) => level < perKeycode && keycode >= minKeycode && keycode <= maxKeycode
      ? syms[(keycode - minKeycode) * perKeycode + level]
      : 0;

  void set(int keycode, List<int> keysyms) {
    for (var level = 0; level < perKeycode; level++) {
      syms[(keycode - minKeycode) * perKeycode + level] = level < keysyms.length ? keysyms[level] : 0;
    }
  }
}

/// What input control needs from an X server (faked in tests). Every call is
/// a round trip: when it returns, the server has done it.
abstract class XDisplay {
  int get root;

  /// Synthetic (XTEST) key, button and pointer events.
  void key(int keycode, bool down);
  void button(int button, bool down);
  void motion(int x, int y);

  XKeyMap keyMap();
  void setKeysyms(int keycode, List<int> keysyms);

  Point<int> pointer();

  /// [window]'s area in root coordinates; the root window gives the screen.
  Rectangle<int> geometry(int window);

  int atom(String name);

  /// Null when [window] does not have the property.
  XProperty? property(int window, String name, {int maxWords = 2048});

  /// An EWMH client message about [window], sent to the root window.
  void clientMessage(int window, String type, List<int> data);

  void focus(int window);
}

const _noSymbol = 0;

/// Keysyms by the names [KeyChord] uses (see `keysymChord`).
const kKeysyms = {
  'Return': 0xff0d,
  'Escape': 0xff1b,
  'Tab': 0xff09,
  'space': 0x20,
  'BackSpace': 0xff08,
  'Delete': 0xffff,
  'Insert': 0xff63,
  'Home': 0xff50,
  'End': 0xff57,
  'Prior': 0xff55,
  'Next': 0xff56,
  'Left': 0xff51,
  'Up': 0xff52,
  'Right': 0xff53,
  'Down': 0xff54,
  'plus': 0x2b,
  'minus': 0x2d,
  'period': 0x2e,
  'comma': 0x2c,
  'slash': 0x2f,
  'backslash': 0x5c,
  'semicolon': 0x3b,
  'equal': 0x3d,
  'Print': 0xff61,
  'Menu': 0xff67,
  'Caps_Lock': 0xffe5,
  'Shift_L': 0xffe1,
  'Shift_R': 0xffe2,
  'Control_L': 0xffe3,
  'Control_R': 0xffe4,
  'Alt_L': 0xffe9,
  'Alt_R': 0xffea,
  'Super_L': 0xffeb,
  'Super_R': 0xffec,
  'ISO_Level3_Shift': 0xfe03,
};

/// Keysym for a key name: the names above, F1 to F35, or one character.
int? keysymNamed(String name) {
  final known = kKeysyms[name];
  if (known != null) return known;
  final f = RegExp(r'^F([1-9]|[1-2][0-9]|3[0-5])$').firstMatch(name);
  if (f != null) return 0xffbe + int.parse(f[1]!) - 1;
  final runes = name.runes.toList();
  return runes.length == 1 ? charKeysym(runes.single) : null;
}

/// Keysym that types the character [codePoint].
int charKeysym(int codePoint) {
  if (codePoint == 0x0a || codePoint == 0x0d) return 0xff0d;
  if (codePoint == 0x09) return 0xff09;
  if (codePoint == 0x08) return 0xff08;
  if ((codePoint >= 0x20 && codePoint <= 0x7e) || (codePoint >= 0xa0 && codePoint <= 0xff)) return codePoint;
  return 0x01000000 | codePoint;
}

/// Lowercase Latin-1 letters whose uppercase X derives when a keycode lists
/// only the lowercase keysym.
int? _upper(int keysym) =>
    (keysym >= 0x61 && keysym <= 0x7a) || (keysym >= 0xe0 && keysym <= 0xfe && keysym != 0xf7) ? keysym - 0x20 : null;

/// Finds keycodes for keysyms, borrowing unused keycodes for characters the
/// layout does not have (as xdotool does) and giving them back afterwards.
class XKeyboard {
  XKeyboard(this.x);
  final XDisplay x;
  XKeyMap? _map;

  /// Borrowed keycode -> keysym it types now, oldest first.
  final _borrowed = <int, int>{};
  static const _maxBorrowed = 10;

  bool get hasBorrowed => _borrowed.isNotEmpty;

  /// Reads the layout again (the user may have switched it).
  void refresh() => _map = x.keyMap();

  XKeyMap get map => _map ??= x.keyMap();

  /// Keycode and whether it needs Shift, from the layout only.
  (int, bool)? find(int keysym) {
    final m = map;
    for (var kc = m.minKeycode; kc <= m.maxKeycode; kc++) {
      if (m.sym(kc, 0) == keysym) return (kc, false);
    }
    for (var kc = m.minKeycode; kc <= m.maxKeycode; kc++) {
      final shifted = m.sym(kc, 1);
      if (shifted == keysym || (shifted == _noSymbol && _upper(m.sym(kc, 0)) == keysym)) return (kc, true);
    }
    return null;
  }

  int? keycodeOf(int keysym) => find(keysym)?.$1;

  /// Keycode for [keysym], whether it needs Shift, and whether a keycode was
  /// just borrowed for it (applications need a moment to see the change).
  (int, bool, bool) resolve(int keysym) {
    final found = find(keysym);
    if (found != null) return (found.$1, found.$2, false);
    final m = map;
    int? spare;
    for (var kc = m.maxKeycode; kc >= m.minKeycode && spare == null; kc--) {
      if (_borrowed.containsKey(kc)) continue;
      var empty = true;
      for (var level = 0; level < m.perKeycode && empty; level++) {
        empty = m.sym(kc, level) == _noSymbol;
      }
      if (empty && _borrowed.length < _maxBorrowed) spare = kc;
    }
    if (spare == null && _borrowed.isNotEmpty) {
      spare = _borrowed.keys.first;
      _borrowed.remove(spare);
    }
    if (spare == null) throw StateError('no free keycode to type U+${(keysym & 0xffffff).toRadixString(16)}');
    final syms = [keysym, keysym];
    x.setKeysyms(spare, syms);
    m.set(spare, syms);
    _borrowed[spare] = keysym;
    return (spare, false, true);
  }

  /// Gives borrowed keycodes back.
  void giveBack() {
    final codes = _borrowed.keys.toList();
    _borrowed.clear();
    for (final kc in codes) {
      _map?.set(kc, const []);
      x.setKeysyms(kc, const []);
    }
  }
}

/// `_NET_ACTIVE_WINDOW`, or null.
int? activeX11Window(XDisplay x) {
  final words = x.property(x.root, '_NET_ACTIVE_WINDOW')?.words ?? const [];
  return words.isEmpty || words.first == 0 ? null : words.first;
}

/// Client windows, topmost first.
List<int> x11StackingTopFirst(XDisplay x) =>
    (x.property(x.root, '_NET_CLIENT_LIST_STACKING')?.words ?? const <int>[]).reversed.toList();

/// Asks the window manager to focus [window] (like a pager or taskbar does)
/// and, with [wait], waits until it has. Without a window manager the input
/// focus is set directly.
Future<void> activateX11Window(
  XDisplay x,
  int window, {
  bool wait = true,
  Duration timeout = const Duration(milliseconds: 1500),
}) async {
  if (x.property(x.root, '_NET_SUPPORTING_WM_CHECK') == null) {
    x.focus(window);
    return;
  }
  // Source 2: a pager/taskbar request, which window managers honour.
  x.clientMessage(window, '_NET_ACTIVE_WINDOW', const [2, 0, 0]);
  if (!wait) return;
  final end = DateTime.now().add(timeout);
  while (activeX11Window(x) != window) {
    if (DateTime.now().isAfter(end)) throw StateError('window $window did not take the focus');
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
}

// --- libxcb ---------------------------------------------------------------

final class _Cookie extends Struct {
  @Uint32()
  external int sequence;
}

final class _ScreenIter extends Struct {
  external Pointer<Uint8> data;
  @Int32()
  external int rem;
  @Int32()
  external int index;
}

typedef _Conn = Pointer<Void>;
typedef _Reply = Pointer<Uint8> Function(_Conn, _Cookie, Pointer<Pointer<Uint8>>);

class _Xcb {
  _Xcb() : xcb = DynamicLibrary.open('libxcb.so.1'), xtest = DynamicLibrary.open('libxcb-xtest.so.0') {
    final p = DynamicLibrary.process();
    free = p.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('free');
  }

  final DynamicLibrary xcb;
  final DynamicLibrary xtest;
  late final void Function(Pointer<Void>) free;

  late final connect = xcb
      .lookupFunction<_Conn Function(Pointer<Utf8>, Pointer<Int32>), _Conn Function(Pointer<Utf8>, Pointer<Int32>)>(
        'xcb_connect',
      );
  late final hasError = xcb.lookupFunction<Int32 Function(_Conn), int Function(_Conn)>('xcb_connection_has_error');
  late final disconnect = xcb.lookupFunction<Void Function(_Conn), void Function(_Conn)>('xcb_disconnect');
  late final getSetup = xcb.lookupFunction<Pointer<Uint8> Function(_Conn), Pointer<Uint8> Function(_Conn)>(
    'xcb_get_setup',
  );
  late final rootsIterator = xcb
      .lookupFunction<_ScreenIter Function(Pointer<Uint8>), _ScreenIter Function(Pointer<Uint8>)>(
        'xcb_setup_roots_iterator',
      );
  late final screenNext = xcb.lookupFunction<Void Function(Pointer<_ScreenIter>), void Function(Pointer<_ScreenIter>)>(
    'xcb_screen_next',
  );
  late final requestCheck = xcb
      .lookupFunction<Pointer<Uint8> Function(_Conn, _Cookie), Pointer<Uint8> Function(_Conn, _Cookie)>(
        'xcb_request_check',
      );
  late final fakeInput = xtest
      .lookupFunction<
        _Cookie Function(_Conn, Uint8, Uint8, Uint32, Uint32, Int16, Int16, Uint8),
        _Cookie Function(_Conn, int, int, int, int, int, int, int)
      >('xcb_test_fake_input_checked');
  late final getKeyboardMapping = xcb
      .lookupFunction<_Cookie Function(_Conn, Uint8, Uint8), _Cookie Function(_Conn, int, int)>(
        'xcb_get_keyboard_mapping',
      );
  late final getKeyboardMappingReply = xcb.lookupFunction<_ReplyNative, _Reply>('xcb_get_keyboard_mapping_reply');
  late final changeKeyboardMapping = xcb
      .lookupFunction<
        _Cookie Function(_Conn, Uint8, Uint8, Uint8, Pointer<Uint32>),
        _Cookie Function(_Conn, int, int, int, Pointer<Uint32>)
      >('xcb_change_keyboard_mapping_checked');
  late final queryPointer = xcb.lookupFunction<_Cookie Function(_Conn, Uint32), _Cookie Function(_Conn, int)>(
    'xcb_query_pointer',
  );
  late final queryPointerReply = xcb.lookupFunction<_ReplyNative, _Reply>('xcb_query_pointer_reply');
  late final internAtom = xcb
      .lookupFunction<
        _Cookie Function(_Conn, Uint8, Uint16, Pointer<Utf8>),
        _Cookie Function(_Conn, int, int, Pointer<Utf8>)
      >('xcb_intern_atom');
  late final internAtomReply = xcb.lookupFunction<_ReplyNative, _Reply>('xcb_intern_atom_reply');
  late final getProperty = xcb
      .lookupFunction<
        _Cookie Function(_Conn, Uint8, Uint32, Uint32, Uint32, Uint32, Uint32),
        _Cookie Function(_Conn, int, int, int, int, int, int)
      >('xcb_get_property');
  late final getPropertyReply = xcb.lookupFunction<_ReplyNative, _Reply>('xcb_get_property_reply');
  late final sendEvent = xcb
      .lookupFunction<
        _Cookie Function(_Conn, Uint8, Uint32, Uint32, Pointer<Uint8>),
        _Cookie Function(_Conn, int, int, int, Pointer<Uint8>)
      >('xcb_send_event_checked');
  late final setInputFocus = xcb
      .lookupFunction<_Cookie Function(_Conn, Uint8, Uint32, Uint32), _Cookie Function(_Conn, int, int, int)>(
        'xcb_set_input_focus_checked',
      );
  late final getGeometry = xcb.lookupFunction<_Cookie Function(_Conn, Uint32), _Cookie Function(_Conn, int)>(
    'xcb_get_geometry',
  );
  late final getGeometryReply = xcb.lookupFunction<_ReplyNative, _Reply>('xcb_get_geometry_reply');
  late final translateCoordinates = xcb
      .lookupFunction<
        _Cookie Function(_Conn, Uint32, Uint32, Int16, Int16),
        _Cookie Function(_Conn, int, int, int, int)
      >('xcb_translate_coordinates');
  late final translateCoordinatesReply = xcb.lookupFunction<_ReplyNative, _Reply>('xcb_translate_coordinates_reply');
}

typedef _ReplyNative = Pointer<Uint8> Function(_Conn, _Cookie, Pointer<Pointer<Uint8>>);

/// [XDisplay] over libxcb and the XTEST extension: one connection for the
/// whole app, used from the main isolate. Unlike Xlib, XCB reports errors
/// per request instead of through a process-wide handler that GTK owns.
class XcbDisplay implements XDisplay {
  XcbDisplay._(this._x, this._c, this.root, this._minKeycode, this._maxKeycode);

  static _Xcb? _lib;
  static XcbDisplay? _shared;

  /// The app's connection to the display in DISPLAY (reconnects after an
  /// error closed it).
  static XcbDisplay shared() {
    final s = _shared;
    if (s != null && !s.broken) return s;
    s?.close();
    return _shared = XcbDisplay.open(x11Display());
  }

  factory XcbDisplay.open(String display) {
    final x = _lib ??= _Xcb();
    final name = display.toNativeUtf8();
    final screen = calloc<Int32>();
    try {
      final c = x.connect(name, screen);
      if (x.hasError(c) != 0) {
        x.disconnect(c);
        throw StateError('cannot connect to the X display $display');
      }
      final setup = x.getSetup(c);
      final it = calloc<_ScreenIter>();
      try {
        it.ref = x.rootsIterator(setup);
        for (var i = 0; i < screen.value && it.ref.rem > 1; i++) {
          x.screenNext(it);
        }
        final root = it.ref.data.cast<Uint32>().value;
        return XcbDisplay._(x, c, root, setup[34], setup[35]);
      } finally {
        calloc.free(it);
      }
    } finally {
      malloc.free(name);
      calloc.free(screen);
    }
  }

  final _Xcb _x;
  final _Conn _c;
  @override
  final int root;
  final int _minKeycode;
  final int _maxKeycode;
  final _atoms = <String, int>{};
  bool _closed = false;

  bool get broken => _closed || _x.hasError(_c) != 0;

  void close() {
    if (_closed) return;
    _closed = true;
    _x.disconnect(_c);
  }

  void _live() {
    if (broken) throw StateError('the X display connection is closed');
  }

  void _check(_Cookie cookie, String what) {
    final error = _x.requestCheck(_c, cookie);
    if (error != nullptr) {
      final code = error[1];
      _x.free(error.cast());
      throw XRequestFailed(what, code);
    }
    _live();
  }

  /// Waits for a reply; the caller frees it.
  Pointer<Uint8> _reply(_Reply fn, _Cookie cookie, String what) {
    final error = calloc<Pointer<Uint8>>();
    try {
      final reply = fn(_c, cookie, error);
      if (reply != nullptr) return reply;
      if (error.value != nullptr) {
        final code = error.value[1];
        _x.free(error.value.cast());
        throw XRequestFailed(what, code);
      }
      _live();
      throw StateError('no reply to $what');
    } finally {
      calloc.free(error);
    }
  }

  T _withReply<T>(_Reply fn, _Cookie cookie, String what, T Function(Pointer<Uint8> r) read) {
    _live();
    final r = _reply(fn, cookie, what);
    try {
      return read(r);
    } finally {
      _x.free(r.cast());
    }
  }

  static int _i16(Pointer<Uint8> p, int offset) => (p + offset).cast<Int16>().value;
  static int _u16(Pointer<Uint8> p, int offset) => (p + offset).cast<Uint16>().value;
  static int _u32(Pointer<Uint8> p, int offset) => (p + offset).cast<Uint32>().value;

  void _fake(int type, int detail, {int window = 0, int x = 0, int y = 0}) {
    _live();
    _check(_x.fakeInput(_c, type, detail, 0, window, x, y, 0), 'XTEST input');
  }

  @override
  void key(int keycode, bool down) => _fake(down ? 2 : 3, keycode);

  @override
  void button(int button, bool down) => _fake(down ? 4 : 5, button);

  @override
  void motion(int x, int y) => _fake(6, 0, window: root, x: x, y: y);

  @override
  XKeyMap keyMap() {
    final count = _maxKeycode - _minKeycode + 1;
    return _withReply(_x.getKeyboardMappingReply, _x.getKeyboardMapping(_c, _minKeycode, count), 'GetKeyboardMapping', (
      r,
    ) {
      final per = r[1];
      final n = _u32(r, 4);
      return XKeyMap(_minKeycode, per, List<int>.of((r + 32).cast<Uint32>().asTypedList(n)));
    });
  }

  @override
  void setKeysyms(int keycode, List<int> keysyms) {
    _live();
    final per = keyMap().perKeycode;
    final syms = calloc<Uint32>(per);
    try {
      for (var i = 0; i < per; i++) {
        syms[i] = i < keysyms.length ? keysyms[i] : _noSymbol;
      }
      _check(_x.changeKeyboardMapping(_c, 1, keycode, per, syms), 'ChangeKeyboardMapping');
    } finally {
      calloc.free(syms);
    }
  }

  @override
  Point<int> pointer() => _withReply(
    _x.queryPointerReply,
    _x.queryPointer(_c, root),
    'QueryPointer',
    (r) => Point(_i16(r, 16), _i16(r, 18)),
  );

  @override
  Rectangle<int> geometry(int window) {
    final (w, h) = _withReply(
      _x.getGeometryReply,
      _x.getGeometry(_c, window),
      'GetGeometry',
      (r) => (_u16(r, 16), _u16(r, 18)),
    );
    if (window == root) return Rectangle(0, 0, w, h);
    final (x, y) = _withReply(
      _x.translateCoordinatesReply,
      _x.translateCoordinates(_c, window, root, 0, 0),
      'TranslateCoordinates',
      (r) => (_i16(r, 12), _i16(r, 14)),
    );
    return Rectangle(x, y, w, h);
  }

  @override
  int atom(String name) {
    final known = _atoms[name];
    if (known != null) return known;
    final s = name.toNativeUtf8();
    try {
      return _atoms[name] = _withReply(
        _x.internAtomReply,
        _x.internAtom(_c, 0, s.length, s),
        'InternAtom',
        (r) => _u32(r, 8),
      );
    } finally {
      malloc.free(s);
    }
  }

  @override
  XProperty? property(int window, String name, {int maxWords = 2048}) {
    final a = atom(name);
    return _withReply(_x.getPropertyReply, _x.getProperty(_c, 0, window, a, 0, 0, maxWords), 'GetProperty $name', (r) {
      if (_u32(r, 8) == 0) return null; // not set
      final format = r[1];
      final length = _u32(r, 16) * format ~/ 8;
      return XProperty(format, Uint8List.fromList((r + 32).asTypedList(length)));
    });
  }

  @override
  void clientMessage(int window, String type, List<int> data) {
    final t = atom(type);
    final event = calloc<Uint8>(32);
    try {
      event[0] = 33; // ClientMessage
      event[1] = 32;
      (event + 4).cast<Uint32>().value = window;
      (event + 8).cast<Uint32>().value = t;
      for (var i = 0; i < min(5, data.length); i++) {
        (event + 12 + 4 * i).cast<Uint32>().value = data[i];
      }
      // SubstructureNotify | SubstructureRedirect: the window manager gets it.
      _check(_x.sendEvent(_c, 0, root, (1 << 19) | (1 << 20), event), 'SendEvent $type');
    } finally {
      calloc.free(event);
    }
  }

  @override
  void focus(int window) {
    _live();
    // RevertToPointerRoot, CurrentTime.
    _check(_x.setInputFocus(_c, 1, window, 0), 'SetInputFocus');
  }
}

/// Text of an 8-bit property (UTF8_STRING, or Latin-1 for STRING).
String propertyText(XProperty? p, {bool utf8 = true}) {
  if (p == null || p.format != 8) return '';
  return utf8 ? const Utf8Decoder(allowMalformed: true).convert(p.bytes) : latin1.decode(p.bytes);
}
