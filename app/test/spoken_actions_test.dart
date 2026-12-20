import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/voice/spoken_actions.dart';

const _units = {'image_width': kSpokenUnits, 'image_height': kSpokenUnits};

/// What [pieces] say and do, with the reply ended when [end].
(String, List<String>) _read(List<String> pieces, {bool end = true}) {
  final parser = SpokenActionParser();
  final text = StringBuffer();
  for (final p in pieces) {
    text.write(parser.add(p));
  }
  if (end) text.write(parser.finish());
  return ('$text', [for (final a in parser.takeActions()) '$a']);
}

String _call(String tool, Map<String, Object?> args) => '${SpokenAction(tool, {...args, ..._units})}';

void main() {
  test('a click is found as soon as its last number is certain', () {
    final p = SpokenActionParser();
    expect(p.add('<cl'), '');
    expect(p.busy, isTrue);
    p.add('ick>(594,');
    p.add('105');
    expect(p.takeActions(), isEmpty, reason: 'may become 1059');
    p.add('9)');
    expect(p.takeActions(), isEmpty, reason: 'off the screen');
    expect(p.busy, isFalse);

    p.add('<click>(594,28');
    expect(p.takeActions(), isEmpty);
    p.add(')');
    expect(p.takeActions().single.toString(), _call('click_screen', {'x': 594, 'y': 28}));
    expect(p.busy, isFalse);
    expect(p.acted, isTrue);
  });

  test('a pause or the end of the reply completes numbers without brackets', () {
    final p = SpokenActionParser()..add('<click> 5, 7');
    expect(p.patience, isNotNull);
    p.settle();
    expect(p.takeActions().single.toString(), _call('click_screen', {'x': 5, 'y': 7}));
    expect(p.patience, isNull);
    expect(_read(['<click>5,7']).$2, [
      _call('click_screen', {'x': 5, 'y': 7}),
    ]);
  });

  test('a pause inside an action is waited out', () {
    for (final (pieces, call) in [
      (['<double-click>', '(500', ',5', '00)'], _call('click_screen', {'x': 500, 'y': 500, 'double': true})),
      (['<click>(5,', '7)'], _call('click_screen', {'x': 5, 'y': 7})),
      (['<click> 5,', '7 <'], _call('click_screen', {'x': 5, 'y': 7})),
      (['<scroll>(5,7', ',30', '0)'], _call('scroll_screen', {'x': 5, 'y': 7, 'direction': 'down', 'distance': 300})),
      (
        ['<drag>(1,2)', ',(3', ',4)<'],
        _call('drag_pointer', {
          'points': [
            {'x': 1, 'y': 2},
            {'x': 3, 'y': 4},
          ],
        }),
      ),
    ]) {
      final p = SpokenActionParser();
      for (final piece in pieces) {
        expect(p.takeActions(), isEmpty, reason: '$pieces');
        p.add(piece);
        if (piece == pieces.last) break;
        expect(p.patience, isNull, reason: '$pieces, after $piece');
        p.settle();
        expect(p.busy, isTrue);
      }
      expect(p.takeActions().single.toString(), call);
    }
    final drag = SpokenActionParser()..add('<drag>(1,2),(3,4)');
    expect(drag.patience, isNotNull);
    drag.settle();
    expect(drag.takeActions(), hasLength(1));
  });

  test('a reply cut off inside a bracket does nothing: the number may go on', () {
    for (final s in ['<click>(500,50', '<click>(5,', '<scroll>(500,400', '<scroll>(5,4,30', '<drag>(1,2),(3,4']) {
      expect(_read([s]).$2, isEmpty, reason: s);
    }
  });

  test('spellings the model was seen to use', () {
    final click = [
      _call('click_screen', {'x': 12, 'y': 34}),
    ];
    for (final s in [
      '<click>(12,34)',
      '<click>(12, 34)</click>',
      '<pointer-click>(12,34)</pointer-click>',
      '<pointer-click >( 12 , 34 )</ pointer-click>',
      '< Click > 12,34',
      '<pointer_click>(12.6,34.2)',
      '<click>((12,34))',
    ]) {
      final (text, calls) = _read([s]);
      expect(calls, click, reason: s);
      expect(text.trim(), isEmpty, reason: s);
      final split = _read(s.split(''));
      expect(split.$2, click, reason: 'letter by letter: $s');
      expect(split.$1.trim(), isEmpty, reason: s);
    }
  });

  test('every kind of action', () {
    expect(_read(['<double-click>(1,2)<right-click>(3,4)<middle-click>(5,6)<move>(1000,0)']).$2, [
      _call('click_screen', {'x': 1, 'y': 2, 'double': true}),
      _call('click_screen', {'x': 3, 'y': 4, 'button': 'right'}),
      _call('click_screen', {'x': 5, 'y': 6, 'button': 'middle'}),
      _call('move_pointer', {'x': 999, 'y': 0}),
    ]);
    expect(_read(['<scroll>(500,400,300)<scroll>(500,400,\u2212200)<scroll>(500,400)']).$2, [
      _call('scroll_screen', {'x': 500, 'y': 400, 'direction': 'down', 'distance': 300}),
      _call('scroll_screen', {'x': 500, 'y': 400, 'direction': 'up', 'distance': 200}),
      _call('scroll_screen', {'x': 500, 'y': 400, 'direction': 'down'}),
    ]);
    const three = [
      {'x': 1, 'y': 2},
      {'x': 3, 'y': 4},
      {'x': 5, 'y': 6},
    ];
    expect(_read(['<drag>(1,2),(3,4)</drag><drag>(1,2) (3,4), (5,6)']).$2, [
      _call('drag_pointer', {'points': three.sublist(0, 2)}),
      _call('drag_pointer', {'points': three}),
    ]);
    expect(_read(['<keys>(ctrl+s)<press>enter']).$2, ['send_keys {keys: ctrl+s}', 'send_keys {keys: enter}']);
  });

  test('a scroll waits for its distance, a drag for more points', () {
    expect(_read(['<scroll>(500,400,'], end: false).$2, isEmpty);
    expect(_read(['<scroll>(500,400'], end: false).$2, isEmpty);
    expect(_read(['<drag>(1,2)'], end: false).$2, isEmpty);
    expect(_read(['<drag>(1,2),(3,4)'], end: false).$2, isEmpty);
    expect(_read(['<drag>(1,2),(3,4)<'], end: false).$2, hasLength(1));
    expect(_read(['<drag>(1,2)']).$2, isEmpty, reason: 'one point is no drag');
  });

  test('typed text keeps brackets, commas and "<"', () {
    for (final (said, typed) in [
      ('<type>(hello world)', 'hello world'),
      ('<type>hello world</type>', 'hello world'),
      ('<type-keys>(f(x) = 2, y)</type-keys>', 'f(x) = 2, y'),
      ('<type>(a < b)', 'a < b'),
      ('<type>(if a <b> c)', 'if a <b> c'),
      ('<type>hello', 'hello'),
      ('<type>(never closed', 'never closed'),
    ]) {
      expect(_read([said]).$2, ['type_text {text: $typed}'], reason: said);
      expect(_read(said.split('')).$2, ['type_text {text: $typed}'], reason: said);
    }
    final p = SpokenActionParser()..add('<type>(hello');
    expect(p.patience, isNull, reason: 'its bracket ends it');
    p.add(')');
    expect(p.takeActions(), hasLength(1));
  });

  test('several actions stay in order', () {
    expect(_read(['<click>(10,', '20)<type>(woi', ')', '<keys>(enter)']).$2, [
      _call('click_screen', {'x': 10, 'y': 20}),
      'type_text {text: woi}',
      'send_keys {keys: enter}',
    ]);
  });

  test('ordinary text passes unchanged', () {
    for (final s in [
      'Two is < three.',
      'It is <b>bold</b>.',
      'x<y',
      '<3',
      'a <clicker> b',
      'ends with <',
      'Click (5, 7) yourself.',
      '<closet>',
    ]) {
      for (final pieces in [
        [s],
        s.split(''),
      ]) {
        final (text, calls) = _read(pieces);
        expect(text, s);
        expect(calls, isEmpty, reason: s);
      }
    }
    final p = SpokenActionParser()..add('a <c');
    expect(p.busy, isTrue);
    expect(p.add('at'), '<cat');
    expect(p.busy, isFalse);
    expect(p.acted, isFalse);
  });

  test('words around an action are kept, the action is not', () {
    final (text, calls) = _read([' box .<click>(594,28) done']);
    expect(text, ' box .done');
    expect(calls, [
      _call('click_screen', {'x': 594, 'y': 28}),
    ]);
  });

  test('the next reply starts clean', () {
    final p = SpokenActionParser()..add('<click>(5');
    p.finish();
    expect(p.takeActions(), isEmpty);
    expect((p.busy, p.acted), (false, false));
    expect(p.add('12,34)'), '12,34)');
    expect(p.takeActions(), isEmpty);
  });
}
