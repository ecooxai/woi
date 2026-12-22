import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/voice/spoken_actions.dart';

const _units = {'image_width': kSpokenUnits, 'image_height': kSpokenUnits};

/// What [pieces] say and do, with the reply ended when [end].
(String, List<SpokenAction>) _read(List<String> pieces, {bool end = true}) {
  final parser = SpokenActionParser();
  final text = StringBuffer();
  for (final p in pieces) {
    text.write(parser.add(p));
  }
  if (end) text.write(parser.finish());
  return ('$text', parser.takeActions());
}

Map<String, Object?> _pointer(String action, List<List<int>> points, [Map<String, Object?> more = const {}]) => {
  'action': action,
  'points': [
    for (final p in points) {'x': p[0], 'y': p[1]},
  ],
  ...more,
  ..._units,
};

/// Each character on its own: the slowest the reply can arrive.
List<String> _chars(String s) => [for (final c in s.split('')) c];

void main() {
  test('the first point of a click acts while the next is still written', () {
    final p = SpokenActionParser();
    expect(p.add('pointer cl'), '');
    expect(p.busy, isTrue);
    p.add('ick (594,');
    p.add('105');
    expect(p.takeActions(), isEmpty, reason: '105 may become 1059');
    p.add(')');
    final first = p.takeActions().single;
    expect(first.tool, 'pointer');
    expect(
      first.args,
      _pointer('click', [
        [594, 105],
      ]),
    );
    expect(first.gap, Duration.zero);
    expect(p.acted, isTrue);
    p.add(',(20');
    expect(p.takeActions(), isEmpty);
    p.add(',30)');
    final second = p.takeActions().single;
    expect(
      second.args,
      _pointer('click', [
        [20, 30],
      ]),
    );
    expect(second.gap, kSpokenClickGap, reason: 'clicks of one command are a second apart');
    expect(p.busy, isTrue, reason: 'more points may follow');
    expect(p.patience, isNotNull);
    p.settle();
    expect(p.busy, isFalse);
  });

  test('every action, button and key form is read', () {
    final cases = <String, List<(String, Map<String, Object?>)>>{
      'pointer click (250,667)': [
        (
          'pointer',
          _pointer('click', [
            [250, 667],
          ]),
        ),
      ],
      'pointer (5,7)': [
        (
          'pointer',
          _pointer('click', [
            [5, 7],
          ]),
        ),
      ],
      'pointer right click (1,2)': [
        (
          'pointer',
          _pointer(
            'click',
            [
              [1, 2],
            ],
            {'button': 'right'},
          ),
        ),
      ],
      'pointer click middle (1,2)': [
        (
          'pointer',
          _pointer(
            'click',
            [
              [1, 2],
            ],
            {'button': 'middle'},
          ),
        ),
      ],
      'pointer left click (1,2)': [
        (
          'pointer',
          _pointer('click', [
            [1, 2],
          ]),
        ),
      ],
      'pointer double click (3,4)': [
        (
          'pointer',
          _pointer('double_click', [
            [3, 4],
          ]),
        ),
      ],
      'pointer double-click (3,4)': [
        (
          'pointer',
          _pointer('double_click', [
            [3, 4],
          ]),
        ),
      ],
      'pointer move (9,8)': [
        (
          'pointer',
          _pointer('move', [
            [9, 8],
          ]),
        ),
      ],
      'pointer scroll (500,500,-300)': [
        (
          'pointer',
          _pointer(
            'scroll',
            [
              [500, 500],
            ],
            {'distance': -300},
          ),
        ),
      ],
      'pointer drag (1,2),(3,4) (5,6)': [
        (
          'pointer',
          _pointer('drag', [
            [1, 2],
            [3, 4],
            [5, 6],
          ]),
        ),
      ],
      'pointer drag (1,2) to (3,4)': [
        (
          'pointer',
          _pointer('drag', [
            [1, 2],
            [3, 4],
          ]),
        ),
      ],
      'pointer right drag (1,2),(3,4)': [
        (
          'pointer',
          _pointer(
            'drag',
            [
              [1, 2],
              [3, 4],
            ],
            {'button': 'right'},
          ),
        ),
      ],
      'keyboard ctrl+s': [
        ('keyboard', {'keys': 'ctrl+s'}),
      ],
      'keyboard click enter': [
        ('keyboard', {'keys': 'enter'}),
      ],
      'keyboard ctrl+a ctrl+c': [
        ('keyboard', {'keys': 'ctrl+a'}),
        ('keyboard', {'keys': 'ctrl+c'}),
      ],
      'keyboard (Hello, world (again))': [
        ('keyboard', {'text': 'Hello, world (again)'}),
      ],
      'keyboard ctrl+shift (t)': [
        (
          'keyboard',
          {
            'modifiers': ['ctrl', 'shift'],
            'text': 't',
          },
        ),
      ],
      'keyboard ctrl shift (t)': [
        (
          'keyboard',
          {
            'modifiers': ['ctrl', 'shift'],
            'text': 't',
          },
        ),
      ],
      'keyboard down shift': [
        ('keyboard', {'action': 'down', 'keys': 'shift'}),
      ],
      'keyboard down ctrl+shift': [
        ('keyboard', {'action': 'down', 'keys': 'ctrl+shift'}),
      ],
      'keyboard up shift': [
        ('keyboard', {'action': 'up', 'keys': 'shift'}),
      ],
      'keyboard up': [
        ('keyboard', {'action': 'up'}),
      ],
      'keyboard super': [
        ('keyboard', {'keys': 'super'}),
      ],
      'keyboard up arrowup shift+tab': [
        ('keyboard', {'action': 'up', 'keys': 'arrowup'}),
        ('keyboard', {'action': 'up', 'keys': 'shift+tab'}),
      ],
      'keyboard arrowup up': [
        ('keyboard', {'keys': 'arrowup'}),
        ('keyboard', {'keys': 'up'}),
      ],
      'keyboard alt+f4.': [
        ('keyboard', {'keys': 'alt+f4'}),
      ],
    };
    for (final MapEntry(key: line, value: want) in cases.entries) {
      for (final pieces in [
        [line],
        _chars(line),
      ]) {
        final (text, actions) = _read(pieces);
        expect(text, '', reason: line);
        expect(
          [
            for (final a in actions) [a.tool, a.args],
          ],
          [
            for (final w in want) [w.$1, w.$2],
          ],
          reason: '$line in ${pieces.length} pieces',
        );
      }
    }
  });

  test('"keyboard up" alone releases every held key', () {
    final p = SpokenActionParser()..add('keyboard up\n');
    expect(p.acted, isTrue);
    expect(p.takeActions().single.args, {'action': 'up'});
  });

  test('a command between words leaves the words', () {
    final (text, actions) = _read([
      'On it.\npointer click (1,',
      '2)\nkeyboard (hi)\nDone, the pointer is on it and the keyboard shortcut works.',
    ]);
    expect(text, 'On it.\n\n\nDone, the pointer is on it and the keyboard shortcut works.');
    expect([for (final a in actions) a.tool], ['pointer', 'keyboard']);
  });

  test('words that only begin like a command are kept whole', () {
    for (final line in ['Keep pointing at the key.', 'The pointers are fine', 'keyboards', 'pointer.']) {
      for (final pieces in [
        [line],
        _chars(line),
      ]) {
        final (text, actions) = _read(pieces);
        expect(text, line);
        expect(actions, isEmpty, reason: line);
      }
    }
  });

  test('backticks around a command are allowed', () {
    final (text, actions) = _read(['`pointer click (10,20)` `keyboard enter`']);
    expect(text.trim(), '');
    expect([for (final a in actions) a.tool], ['pointer', 'keyboard']);
  });

  test('a point off the screen acts on nothing but counts as a command', () {
    final p = SpokenActionParser()..add('pointer click (1200,50)\n');
    expect(p.acted, isTrue);
    expect(p.takeActions(), isEmpty);
  });

  test('a drag waits for its last point; a move steps 0.1 s', () {
    final p = SpokenActionParser()..add('pointer drag (1,2),(3,4)');
    expect(p.takeActions(), isEmpty);
    p.add(',(5,6)');
    expect(p.takeActions(), isEmpty);
    expect(p.patience, isNotNull);
    p.settle();
    expect(p.takeActions().single.args['points'], hasLength(3));

    final (_, moves) = _read(['pointer move (1,2),(3,4)']);
    expect([for (final m in moves) m.gap], [Duration.zero, kSpokenMoveStep]);
  });

  test('chords act one by one as each is certain', () {
    final p = SpokenActionParser()..add('keyboard ctrl+a');
    expect(p.takeActions(), isEmpty, reason: 'ctrl+a may become ctrl+alt…');
    expect(p.patience, isNotNull);
    p.add(' ctrl+');
    expect(p.takeActions().single.args, {'keys': 'ctrl+a'});
    expect(p.patience, isNull, reason: 'a chord without its key');
    p.add('c\n');
    expect(p.takeActions().single.args, {'keys': 'ctrl+c'});
  });

  test('long text is typed in parts while it is written', () {
    final p = SpokenActionParser()..add('keyboard (The quick brown fox jumps ');
    final first = p.takeActions().single;
    expect(first.args, {'text': 'The quick brown fox jumps '});
    p.add('over the lazy dog)');
    expect(p.takeActions().single.args, {'text': 'over the lazy dog'});
    expect(p.busy, isTrue);
  });

  test('isOpen tells an unfinished command', () {
    expect(SpokenActionParser.isOpen('ok pointer click (5'), isTrue);
    expect(SpokenActionParser.isOpen('keyboard (abc'), isTrue);
    expect(SpokenActionParser.isOpen('keyboard ctrl+'), isTrue);
    expect(SpokenActionParser.isOpen('pointer click (5,5)'), isFalse);
    expect(SpokenActionParser.isOpen('keyboard enter'), isFalse);
    expect(SpokenActionParser.isOpen('All done.'), isFalse);
  });

  test('finish forgets an open command', () {
    final p = SpokenActionParser()..add('pointer click (5');
    p.finish();
    expect(p.busy, isFalse);
    expect(p.acted, isFalse);
    expect(p.takeActions(), isEmpty);
  });
}
