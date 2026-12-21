/// Pointer and keyboard work a voice model without tools writes into its reply,
/// one command per line, with positions from 0 to 1000 in both directions:
///
///     pointer click (512,300),(530,410)
///     pointer right click (200,100)
///     pointer drag (100,200),(400,200)
///     pointer scroll (500,500,300)
///     keyboard ctrl+s
///     keyboard (Hello world)
///     keyboard down shift
///
/// [SpokenActionParser] reads them while the reply streams in: the first point
/// of a click is clicked while the rest is still being written.
library;

import '../../platform/key_chords.dart';

/// Size of the picture such positions refer to, whatever the real screen is.
/// (GPT-Live picks another pixel scale in every session; this one it keeps.)
const kSpokenUnits = 1000;

/// Wait between the clicks of one command with several points.
const kSpokenClickGap = Duration(seconds: 1);

/// Wait between the points of a pointer move.
const kSpokenMoveStep = Duration(milliseconds: 100);

/// One action as a call of the app's `pointer` or `keyboard` tool.
class SpokenAction {
  const SpokenAction(this.tool, this.args, {this.gap = Duration.zero});
  final String tool;
  final Map<String, Object?> args;

  /// How long after the previous action of the same command this one starts.
  final Duration gap;

  @override
  String toString() => '$tool $args';
}

/// Finds the commands in a reply that arrives in pieces and turns each part of
/// them into an action as soon as it is certain: "105" may still become "1059".
class SpokenActionParser {
  final _done = <SpokenAction>[];
  String _rest = '';
  _Command? _cmd;
  bool _acted = false;

  /// Whether the text before [_rest] ended a word ("the pointer" is no command).
  bool _boundary = true;

  /// A command has begun, or may have: nothing of this is meant to be heard.
  bool get busy => _cmd != null;

  /// This reply contained a command.
  bool get acted => _acted;

  /// How long to wait for more before [settle]; null while the command cannot
  /// be complete yet. The model pauses in the middle of numbers, so what began
  /// with a bracket ends with one, however long that takes.
  Duration? get patience {
    final cmd = _cmd;
    if (cmd == null) return _keywordPrefix(_rest) ? const Duration(milliseconds: 900) : null;
    return cmd.complete(_rest) ? const Duration(milliseconds: 700) : null;
  }

  /// Adds a piece of the reply; returns its ordinary text.
  String add(String piece) {
    _rest += piece.replaceAll('\u2212', '-');
    return _read(ended: false);
  }

  /// Nothing more came for [patience]: what is open is complete.
  String settle() => patience == null ? '' : _read(ended: true);

  /// The reply is over: takes what is complete and forgets the rest.
  String finish() {
    final text = _read(ended: true);
    _rest = '';
    _cmd = null;
    _acted = false;
    _boundary = true;
    return text;
  }

  /// The actions found since the last call.
  List<SpokenAction> takeActions() {
    final found = [..._done];
    _done.clear();
    return found;
  }

  /// [text] ends inside a command that may go on.
  static bool isOpen(String text) {
    final p = SpokenActionParser()..add(text);
    final cmd = p._cmd;
    return cmd != null && !cmd.complete(p._rest);
  }

  static const _keywords = ['pointer', 'keyboard'];
  static final _word = RegExp(r'[A-Za-z0-9_]');

  static bool _keywordPrefix(String rest) {
    if (rest.isEmpty || rest.length > 9) return false;
    final r = rest.replaceFirst('`', '').toLowerCase();
    return r.isNotEmpty && _keywords.any((k) => k.startsWith(r));
  }

  String _read({required bool ended}) {
    final text = StringBuffer();
    void plain(String s) {
      if (s.isEmpty) return;
      text.write(s);
      _boundary = !_word.hasMatch(s[s.length - 1]);
    }

    while (_rest.isNotEmpty) {
      final cmd = _cmd;
      if (cmd != null) {
        final r = cmd.read(_rest, ended: ended);
        // Each part acts at once, while the rest of the command is written.
        _done.addAll(cmd.takeActions());
        if (cmd.started) _acted = true;
        if (r == null) return '$text';
        _cmd = null;
        if (!cmd.started) {
          // "the pointer is on it": words, not a command.
          plain(_rest.substring(0, r));
        }
        _rest = _rest.substring(r);
        // `pointer click (1,2)`: the closing backtick belongs to it.
        if (cmd.started && cmd.quoted && _rest.startsWith('`')) _rest = _rest.substring(1);
        _boundary = true;
        continue;
      }
      final at = _findKeyword(_rest, _boundary);
      final quoted = at != null && _rest[at.$1] == '`';
      if (at == null) {
        // The end may be the first letters of a command.
        final cut = ended ? _rest.length : _keptTail(_rest);
        plain(_rest.substring(0, cut));
        _rest = _rest.substring(cut);
        if (_rest.isNotEmpty) return '$text';
        continue;
      }
      plain(_rest.substring(0, at.$1));
      _rest = _rest.substring(at.$1);
      _cmd = (at.$2 == 'pointer' ? _PointerCommand(at.$3) : _KeyboardCommand(at.$3))..quoted = quoted;
    }
    return '$text';
  }

  /// Where [rest] may begin a command that is not yet whole: its last word.
  int _keptTail(String rest) {
    final m = RegExp(r'`?[A-Za-z]{1,8}$').firstMatch(rest);
    if (m == null) return rest.length;
    final before = m.start == 0 ? _boundary : !_word.hasMatch(rest[m.start - 1]);
    return before && _keywordPrefix(m[0]!) ? m.start : rest.length;
  }

  /// The first command word in [rest]: its start, which one, and the length
  /// of the word (with a backtick before it).
  static (int, String, int)? _findKeyword(String rest, bool boundary) {
    final m = RegExp(r'`?\b(pointer|keyboard)\b', caseSensitive: false).allMatches(rest);
    for (final k in m) {
      final before = k.start == 0 ? boundary : !_word.hasMatch(rest[k.start - 1]);
      // The last word may go on: "keyboards" is none.
      if (!before || k.end == rest.length) continue;
      return (k.start, k[1]!.toLowerCase(), k.end - k.start);
    }
    return null;
  }
}

/// A command being read. [read] returns how much of the text belongs to it
/// once it is over, or null while more of it may come.
abstract class _Command {
  _Command(this.head);

  /// Length of the command word.
  final int head;

  /// It has done or will do something: the text is a command, not words.
  bool started = false;

  /// It began with a backtick.
  bool quoted = false;

  final _actions = <SpokenAction>[];

  List<SpokenAction> takeActions() {
    final a = [..._actions];
    _actions.clear();
    return a;
  }

  int? read(String text, {required bool ended});

  /// What is there could be the whole command.
  bool complete(String text);
}

const _pointerWords = {
  'click': 'click',
  'tap': 'click',
  'press': 'click',
  'double': 'double_click',
  'double-click': 'double_click',
  'doubleclick': 'double_click',
  'move': 'move',
  'hover': 'move',
  'drag': 'drag',
  'scroll': 'scroll',
};
const _buttons = {'left', 'right', 'middle'};

class _PointerCommand extends _Command {
  _PointerCommand(super.head);

  String? action;
  String? button;
  int _pos = 0;
  bool _inPoints = false;
  final _points = <Map<String, Object?>>[];
  int _sent = 0;

  static final _n = RegExp(r'^\s*([+-]?\d+)(?:\.\d+)?');

  @override
  bool complete(String text) {
    if (!_inPoints) return false;
    final rest = text.substring(_pos);
    if (rest.contains('(')) return false;
    return RegExp(r'^[\s,;`>\-]*(?:to)?[\s,;`>\-]*$').hasMatch(rest) && _points.isNotEmpty;
  }

  @override
  int? read(String text, {required bool ended}) {
    if (_pos == 0) _pos = head;
    while (!_inPoints) {
      final m = RegExp(r'^[\s:`]*').firstMatch(text.substring(_pos))!;
      final at = _pos + m.end;
      if (at >= text.length) return ended ? _end(text, at) : null;
      if (text[at] == '(') {
        // No action word: a click. Only after a space ("pointer(1,2)" too).
        action ??= 'click';
        _pos = at;
        _inPoints = true;
        break;
      }
      final w = RegExp(r'^[A-Za-z_-]+').firstMatch(text.substring(at));
      if (w == null) return _end(text, at);
      if (at + w.end >= text.length && !ended) return null;
      final word = w[0]!.toLowerCase().replaceAll('_', '-');
      if (_buttons.contains(word)) {
        button = word;
      } else if (_pointerWords[word] case final a?) {
        // "double click": the click does not undo the double.
        if (!(action == 'double_click' && a == 'click')) action = a;
      } else if (word == 'button' && button != null) {
        // "right button click"
      } else {
        return _end(text, at);
      }
      _pos = at + w.end;
    }
    // The points: (x,y) or, for a scroll, (x,y,distance).
    while (true) {
      final sep = RegExp(r'^(?:[\s,;`]|->|→|\bto\b)*').firstMatch(text.substring(_pos))!;
      final at = _pos + sep.end;
      if (at >= text.length) {
        if (!ended) return null;
        return _end(text, at);
      }
      if (!ended && _points.isNotEmpty && ['to', '->'].any((w) => w.startsWith(text.substring(at)))) {
        return null; // "(1,2) t" may go on as "to (3,4)"
      }
      if (text[at] != '(') return _end(text, _points.isEmpty ? at : _pos);
      final close = text.indexOf(')', at);
      final body = close < 0 ? text.substring(at + 1) : text.substring(at + 1, close);
      final numbers = <int>[];
      var i = 0;
      while (true) {
        final m = _n.firstMatch(body.substring(i));
        if (m == null) break;
        numbers.add(int.parse(m[1]!));
        i += m.end;
        final comma = RegExp(r'^\s*,').firstMatch(body.substring(i));
        if (comma == null) break;
        i += comma.end;
      }
      if (close < 0) {
        // The bracket is open: the numbers are certain once a third (scroll:
        // fourth) thing begins, else at the bracket.
        if (!ended) return null;
      } else if (!RegExp(r'^\s*$').hasMatch(body.substring(i))) {
        return _end(text, at); // "(see above)": not a position
      }
      _pos = close < 0 ? text.length : close + 1;
      _point(numbers);
    }
  }

  void _point(List<int> n) {
    final scroll = action == 'scroll';
    if (n.length < 2 || n.length > (scroll ? 3 : 2)) return;
    // Numbers in brackets: a command, even when the point is off the screen.
    started = true;
    final x = n[0], y = n[1];
    if (x < 0 || y < 0 || x > kSpokenUnits || y > kSpokenUnits) return;
    final p = {'x': x.clamp(0, kSpokenUnits - 1), 'y': y.clamp(0, kSpokenUnits - 1)};
    _points.add(p);
    if (action == 'drag') return; // all points at once, at the end
    final distance = scroll ? (n.length > 2 ? n[2] : 300) : null;
    if (distance == 0) return;
    _actions.add(
      SpokenAction(
        'pointer',
        {
          'action': action,
          'points': [p],
          if (button != null && button != 'left') 'button': button,
          'distance': ?distance,
          'image_width': kSpokenUnits,
          'image_height': kSpokenUnits,
        },
        gap: _sent++ == 0
            ? Duration.zero
            : action == 'move'
            ? kSpokenMoveStep
            : kSpokenClickGap,
      ),
    );
  }

  int _end(String text, int at) {
    if (action == 'drag' && _points.length >= 2) {
      _actions.add(
        SpokenAction('pointer', {
          'action': 'drag',
          'points': _points,
          if (button != null && button != 'left') 'button': button,
          'image_width': kSpokenUnits,
          'image_height': kSpokenUnits,
        }),
      );
    }
    return started ? at : head;
  }
}

const _keyActions = {
  'click': 'click',
  'press': 'click',
  'tap': 'click',
  'type': 'click',
  'down': 'down',
  'hold': 'down',
  'up': 'up',
  'release': 'up',
};
const _modifiers = {
  'ctrl': 'ctrl',
  'control': 'ctrl',
  'shift': 'shift',
  'alt': 'alt',
  'super': 'super',
  'win': 'super',
  'meta': 'super',
  'cmd': 'super',
};

class _KeyboardCommand extends _Command {
  _KeyboardCommand(super.head);

  String action = 'click';
  final _mods = <String>[];
  int _pos = 0;
  int _items = 0;
  bool _actionSet = false;

  /// "up" first is the release, later the arrow key.
  bool get _canAct => !_actionSet && _items == 0 && _mods.isEmpty;

  /// Text of an open bracket already typed.
  int _typed = 0;

  @override
  bool complete(String text) {
    final rest = text.substring(_pos).trimLeft();
    if (rest.startsWith('(') || RegExp(r'\+$').hasMatch(rest)) return false;
    if (!RegExp(r'^[^\s]*$').hasMatch(rest.trimRight())) return false;
    final token = rest.trim();
    return token.isEmpty ? _items > 0 || _mods.isNotEmpty || _actionSet : _token(token, action: _canAct) != null;
  }

  /// Keys of one word: "ctrl+s", "enter", "f5", a modifier, an action.
  static ({List<String> mods, String? key, String? action})? _token(String raw, {bool action = false}) {
    var t = raw.toLowerCase();
    if (t.length > 1) t = t.replaceFirst(RegExp(r'[.:!]$'), '');
    if (action) {
      if (_keyActions[t] case final a?) return (mods: const [], key: null, action: a);
    }
    final parts = t == '+' ? ['+'] : t.split('+');
    if (parts.length > 2 && parts.last.isEmpty && parts[parts.length - 2].isEmpty) {
      parts
        ..removeLast()
        ..last = '+';
    }
    // Only modifiers, "ctrl+shift": they wait for a key or "(text)".
    if (parts.every(_modifiers.containsKey)) {
      return (mods: [for (final p in parts) _modifiers[p]!], key: null, action: null);
    }
    final mods = <String>[];
    String? key;
    for (final (i, p) in parts.indexed) {
      final m = _modifiers[p];
      if (m != null && (i < parts.length - 1)) {
        mods.add(m);
      } else if (m != null && parts.length == 1) {
        return (mods: [m], key: null, action: null);
      } else if (i == parts.length - 1 && _isKey(p)) {
        key = m ?? p;
      } else {
        return null;
      }
    }
    return (mods: mods, key: key, action: null);
  }

  static bool _isKey(String k) =>
      k.length == 1 ||
      kNamedKeys.containsKey(k) ||
      _modifiers.containsKey(k) ||
      RegExp(r'^f([1-9]|1[0-9]|2[0-4])$').hasMatch(k);

  @override
  int? read(String text, {required bool ended}) {
    if (_pos == 0) _pos = head;
    while (true) {
      final sep = RegExp(r'^[ \t,;`:]*').firstMatch(text.substring(_pos))!;
      final at = _pos + sep.end;
      if (at >= text.length) {
        if (!ended) return null;
        return _end(at);
      }
      if (text[at] == '\n' || text[at] == '\r') return _end(at);
      if (text[at] == '(') {
        final r = _text(text, at, ended: ended);
        if (r == null) return null;
        _pos = r;
        continue;
      }
      final w = RegExp(r'^[^\s,;`(]+').firstMatch(text.substring(at))!;
      if (at + w.end >= text.length && !ended) return null;
      final token = _token(w[0]!, action: _canAct);
      if (token == null) return _end(at);
      _pos = at + w.end;
      if (token.action != null) {
        action = token.action!;
        _actionSet = true;
        started = true;
      } else if (token.key == null) {
        _mods.addAll(token.mods.where((m) => !_mods.contains(m)));
        started = true;
      } else {
        _press([..._mods, ...token.mods], keys: token.key!);
        _mods.clear();
      }
    }
  }

  /// A bracket of literal text at [at]; returns where it ends, or null while
  /// it is open. Long text is typed in parts while it is written.
  int? _text(String text, int at, {required bool ended}) {
    var depth = 0, end = -1;
    for (var i = at; i < text.length; i++) {
      if (text[i] == '(') depth++;
      if (text[i] == ')' && --depth == 0) {
        end = i;
        break;
      }
    }
    final from = at + 1 + _typed;
    if (end < 0 && !ended) {
      // Type what is written so far, up to its last space, in parts of a few words.
      final open = text.substring(from);
      final space = open.lastIndexOf(' ');
      if (_mods.isEmpty && action == 'click' && space >= 24) {
        _press(const [], text: open.substring(0, space + 1));
        _typed += space + 1;
      }
      return null;
    }
    final body = text.substring(from, end < 0 ? text.length : end);
    _typed = 0;
    if (body.isNotEmpty || _mods.isNotEmpty) _press([..._mods], text: body);
    _mods.clear();
    return end < 0 ? text.length : end + 1;
  }

  void _flushMods() {
    if (_mods.isEmpty) return;
    _press(const [], keys: _mods.join('+'));
    _mods.clear();
  }

  void _press(List<String> mods, {String? keys, String? text}) {
    started = true;
    _items++;
    final hasText = text != null && text.isNotEmpty;
    // Keys as one chord, "ctrl+shift+t"; modifiers apart only for text.
    final chord = keys == null
        ? null
        : [
            for (final m in mods)
              if (!keys.split('+').contains(m)) m,
            keys,
          ].join('+');
    _actions.add(
      SpokenAction('keyboard', {
        if (action != 'click') 'action': action,
        if (chord == null && mods.isNotEmpty) 'modifiers': mods,
        'keys': ?chord,
        if (hasText) 'text': text,
      }),
    );
  }

  int _end(int at) {
    _flushMods();
    // "keyboard up" alone: let go of every held key.
    if (action == 'up' && _items == 0) _press(const []);
    return started ? at : head;
  }
}
