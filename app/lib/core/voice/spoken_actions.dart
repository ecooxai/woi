/// Pointer and keyboard work a voice model without tools writes into its reply:
/// `<click>(512,300)`, with positions from 0 to 1000 in both directions.
library;

/// Size of the picture such positions refer to, whatever the real screen is.
/// (GPT-Live picks another pixel scale in every session; this one it keeps.)
const kSpokenUnits = 1000;

/// One action as a call of the app's tools.
class SpokenAction {
  const SpokenAction(this.tool, this.args);
  final String tool;
  final Map<String, Object?> args;

  @override
  String toString() => '$tool $args';
}

/// Finds the actions in a reply that arrives in pieces, each as soon as its
/// last number is certain: "105" may still become "1059".
class SpokenActionParser {
  final _done = <SpokenAction>[];
  String _rest = '';
  String? _tag;
  bool _acted = false;

  /// Just after an action: brackets and spaces still belong to it.
  bool _tail = false;

  /// A tag has begun, or may have: nothing of this is meant to be heard.
  bool get busy => _tag != null || _rest.startsWith('<');

  /// This reply contained an action tag.
  bool get acted => _acted;

  /// How long to wait for more before [settle]; null when nothing is open or
  /// it cannot be complete yet. The model pauses in the middle of numbers, so
  /// what began with a bracket ends with one, however long that takes.
  Duration? get patience {
    final tag = _tag;
    final body = _rest.trim();
    if (tag == null || body.isEmpty) return null;
    if (tag == 'type' || tag == 'keys') return body.startsWith('(') ? null : const Duration(milliseconds: 900);
    if (_unclosed(body) || !RegExp(r'[\d)]$').hasMatch(body)) return null;
    final count = RegExp(_n).allMatches(body).length;
    if (tag == 'drag' ? count < 4 || count.isOdd : count < 2) return null;
    return Duration(milliseconds: body.endsWith(')') ? 700 : 900);
  }

  static bool _unclosed(String body) => '('.allMatches(body).length > ')'.allMatches(body).length;

  /// Adds a piece of the reply; returns its ordinary text.
  String add(String piece) {
    _rest += piece;
    return _read(ended: false);
  }

  /// Nothing more came for [patience].
  void settle() {
    final tag = _tag;
    if (tag != null && patience != null) _take(tag, ended: true);
  }

  /// The reply is over: takes what is complete and forgets the rest.
  String finish() {
    final text = _read(ended: true);
    _rest = '';
    _tag = null;
    _acted = _tail = false;
    return text;
  }

  /// The actions found since the last call.
  List<SpokenAction> takeActions() {
    final found = [..._done];
    _done.clear();
    return found;
  }

  static const _names = {
    'click': 'click',
    'left-click': 'click',
    'double-click': 'double',
    'right-click': 'right',
    'middle-click': 'middle',
    'move': 'move',
    'scroll': 'scroll',
    'drag': 'drag',
    'type': 'type',
    'type-text': 'type',
    'type-keys': 'type',
    'key': 'keys',
    'keys': 'keys',
    'press': 'keys',
    'press-keys': 'keys',
  };

  static String _plain(String name) =>
      name.trim().toLowerCase().replaceAll(RegExp(r'[\s_-]+'), '-').replaceFirst(RegExp(r'^pointer-'), '');

  static final _whole = RegExp(r'^<\s*(/?)\s*([a-zA-Z][a-zA-Z _-]{0,24}?)\s*>');
  static final _begun = RegExp(r'^<\s*/?\s*([a-zA-Z][a-zA-Z _-]{0,24})?$');

  static bool _mayBecomeTag(String text) {
    final m = _begun.firstMatch(text);
    if (m == null) return false;
    final name = _plain(m[1] ?? '').replaceFirst(RegExp(r'-$'), '');
    return 'pointer'.startsWith(name) || _names.keys.any((n) => n.startsWith(name));
  }

  String _read({required bool ended}) {
    final text = StringBuffer();
    while (_rest.isNotEmpty) {
      final tag = _tag;
      if (tag != null) {
        if (!_take(tag, ended: ended)) return '$text';
        continue;
      }
      if (_tail) {
        _rest = _rest.replaceFirst(RegExp(r'^[\s)]+'), '');
        _tail = _rest.isEmpty;
        continue;
      }
      final at = _rest.indexOf('<');
      if (at != 0) {
        text.write(at < 0 ? _rest : _rest.substring(0, at));
        _rest = at < 0 ? '' : _rest.substring(at);
        continue;
      }
      final whole = _whole.firstMatch(_rest);
      final name = whole == null ? null : _names[_plain(whole[2]!)];
      if (name != null) {
        _rest = _rest.substring(whole!.end);
        if (whole[1]!.isEmpty) {
          _tag = name;
          _acted = true;
        }
      } else if (!ended && _mayBecomeTag(_rest)) {
        return '$text';
      } else {
        text.write('<');
        _rest = _rest.substring(1);
      }
    }
    return '$text';
  }

  static const _n = r'([+-]?\d+)(?:\.\d+)?';
  static final _point = RegExp('^[\\s(]*$_n\\s*,\\s*$_n');
  static final _scroll = RegExp('^[\\s(]*$_n\\s*,\\s*$_n(?:\\s*,\\s*$_n)?');

  /// What can still belong to the numbers of a tag.
  static final _numbers = RegExp(r'^[\s(),.\d+\-]*');

  /// Reads the open [tag]; false while more of it must come.
  bool _take(String tag, {required bool ended}) {
    _rest = _rest.replaceAll('\u2212', '-');
    if (tag == 'type' || tag == 'keys') return _takeText(tag, ended: ended);
    final body = _numbers.firstMatch(_rest)![0]!;
    final closed = ended || body.length < _rest.length;
    // Cut off inside a bracket: "(500,50" may have become 505.
    final cut = body.length == _rest.length && _unclosed(body);
    var used = body.length;
    Map<String, Object?>? args;
    if (tag == 'drag') {
      // Any number of points may follow, so it ends with what comes after it.
      if (!closed) return false;
      final all = [for (final m in RegExp(_n).allMatches(body)) int.parse(m[1]!)];
      if (!cut && all.length >= 4 && all.length.isEven) {
        final points = [for (var i = 0; i < all.length; i += 2) _at(all[i], all[i + 1])];
        if (!points.contains(null)) args = {'points': points};
      }
    } else {
      final m = (tag == 'scroll' ? _scroll : _point).firstMatch(body);
      // The number is complete once something else follows it. For a scroll
      // that must not be the comma before its distance.
      final certain =
          m != null &&
          m.end < body.length &&
          !RegExp(r'^\.\d*$').hasMatch(body.substring(m.end)) &&
          (tag != 'scroll' || m[3] != null || body.substring(m.end).trimLeft().startsWith(')'));
      if (!certain && !closed) return false;
      if (m != null && (certain || !cut)) {
        used = m.end;
        final at = _at(int.parse(m[1]!), int.parse(m[2]!));
        final distance = tag == 'scroll' && m[3] != null ? int.parse(m[3]!) : null;
        if (at != null && distance != 0) {
          args = {
            ...at,
            if (tag == 'double') 'double': true,
            if (tag == 'right' || tag == 'middle') 'button': tag,
            if (tag == 'scroll') 'direction': distance != null && distance < 0 ? 'up' : 'down',
            'distance': ?distance?.abs(),
          };
        }
      }
    }
    _rest = _rest.substring(used);
    _tag = null;
    _tail = true;
    if (args != null) {
      _done.add(
        SpokenAction(
          switch (tag) {
            'drag' => 'drag_pointer',
            'scroll' => 'scroll_screen',
            'move' => 'move_pointer',
            _ => 'click_screen',
          },
          {...args, 'image_width': kSpokenUnits, 'image_height': kSpokenUnits},
        ),
      );
    }
    return true;
  }

  /// Null for a point off the screen: that was no position from 0 to 1000.
  static Map<String, Object?>? _at(int x, int y) => x < 0 || y < 0 || x > kSpokenUnits || y > kSpokenUnits
      ? null
      : {'x': x.clamp(0, kSpokenUnits - 1), 'y': y.clamp(0, kSpokenUnits - 1)};

  bool _takeText(String tag, {required bool ended}) {
    final lead = _rest.length - _rest.trimLeft().length;
    final bracket = _rest.startsWith('(', lead);
    var end = -1, after = -1;
    if (bracket) {
      var depth = 0;
      for (var i = lead; i < _rest.length; i++) {
        if (_rest[i] == '(') depth++;
        if (_rest[i] == ')' && --depth == 0) {
          end = i;
          after = i + 1;
          break;
        }
      }
    }
    if (end < 0) {
      // Without its bracket the text ends at the next tag.
      for (var i = _rest.indexOf('<'); i >= 0; i = _rest.indexOf('<', i + 1)) {
        final whole = _whole.firstMatch(_rest.substring(i));
        if (whole == null || !_names.containsKey(_plain(whole[2]!))) continue;
        end = after = i;
        break;
      }
    }
    if (end < 0) {
      if (!ended) return false;
      end = after = _rest.length;
    }
    final text = _rest.substring(lead + (bracket ? 1 : 0), end < lead ? lead : end).trim();
    _rest = _rest.substring(after);
    _tag = null;
    if (text.isNotEmpty) {
      _done.add(tag == 'type' ? SpokenAction('type_text', {'text': text}) : SpokenAction('send_keys', {'keys': text}));
    }
    return true;
  }
}
