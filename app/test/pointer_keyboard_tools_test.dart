import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/voice/spoken_actions.dart';
import 'package:woi/platform/input_control.dart';
import 'package:woi/platform/screen_capture.dart';
import 'package:woi/tools/keyboard_tool.dart';
import 'package:woi/tools/pointer_tools.dart';
import 'package:woi/tools/tool_registry.dart';

import 'fakes/fakes.dart';

/// Half-size screenshot of a 2000x1000 screen: pixels count double.
final _shot = Screenshot(png: Uint8List(1), width: 1000, height: 500, originalWidth: 2000, originalHeight: 1000);

class _ScrollInput extends FakeInput implements ScreenScrollInput {
  @override
  Future<Map<String, Object?>> scroll({
    required ScrollDirection direction,
    double amount = 1,
    int? distance,
    Point<int>? at,
    String strategy = 'auto',
  }) async {
    this.log.add('scroll ${direction.name} $distance at ${at?.x} ${at?.y}');
    return {'scrolled': true};
  }
}

/// Input that cannot hold keys or drag.
class _PlainInput implements InputControl {
  final log = <String>[];
  @override
  Future<void> click(int x, int y, {MouseButton button = MouseButton.left}) async => log.add('click $x $y');
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<Map<String, Object?>> _run(ToolDefinition tool, Map<String, Object?> args) =>
    tool.handler(args, ToolInvocation(callId: 'c1', name: tool.spec.name));

Future<String> _fails(ToolDefinition tool, Map<String, Object?> args) async {
  try {
    await _run(tool, args);
  } on ToolFailure catch (e) {
    return e.message;
  }
  fail('expected a failure for $args');
}

void main() {
  group('pointer', () {
    late _ScrollInput input;
    late List<Duration> waits;
    late ToolDefinition tool;

    setUp(() {
      input = _ScrollInput();
      waits = [];
      tool = pointerTool(
        input,
        reference: () => _shot,
        wait: (d) async {
          waits.add(d);
          input.log.add('wait ${d.inMilliseconds}');
        },
      );
    });

    test('is not offered to models but can be dispatched', () {
      final registry = ToolRegistry()..register(tool);
      expect(registry.specs, isEmpty);
      expect(registry.has('pointer'), isTrue);
    });

    test('clicks each point in turn, a second apart, left by default', () async {
      final r = await _run(tool, {
        'points': [
          {'x': 10, 'y': 20},
          {'x': 100, 'y': 200},
          {'x': 999, 'y': 499},
        ],
      });
      expect(input.log, ['click 20 40 left', 'wait 1000', 'click 200 400 left', 'wait 1000', 'click 1998 998 left']);
      expect(r['screen_points'], [
        [20, 40],
        [200, 400],
        [1998, 998],
      ]);
      expect(r.containsKey('button'), isFalse);
    });

    test('right, middle and double clicks', () async {
      await _run(tool, {
        'button': 'right',
        'points': [
          {'x': 1, 'y': 1},
        ],
      });
      await _run(tool, {
        'button': 'middle',
        'points': [
          {'x': 2, 'y': 2},
        ],
      });
      final r = await _run(tool, {
        'action': 'double_click',
        'points': [
          {'x': 3, 'y': 3},
        ],
      });
      expect(input.log, ['click 2 2 right', 'click 4 4 middle', 'dblclick 6 6 left']);
      expect(r['action'], 'double_click');
    });

    test('moves step 100 ms apart', () async {
      await _run(tool, {
        'action': 'move',
        'points': [
          {'x': 1, 'y': 1},
          {'x': 2, 'y': 2},
        ],
      });
      expect(input.log, ['move 2 2', 'wait 100', 'move 4 4']);
    });

    test('drags through every point with the button held', () async {
      await _run(tool, {
        'action': 'drag',
        'button': 'right',
        'points': [
          {'x': 10, 'y': 10},
          {'x': 20, 'y': 10},
          {'x': 20, 'y': 30},
        ],
      });
      expect(input.log, ['drag 20 20 > 40 20 > 40 60 right']);
    });

    test('positions on the 0 to 1000 grid of the whole screen', () async {
      await _run(tool, {
        'points': [
          {'x': 500, 'y': 500},
        ],
        'image_width': 1000,
        'image_height': 1000,
      });
      expect(input.log, ['click 1000 500 left']);
    });

    test('scrolls down, or up for a negative distance', () async {
      await _run(tool, {
        'action': 'scroll',
        'distance': 150,
        'points': [
          {'x': 50, 'y': 50},
        ],
      });
      await _run(tool, {
        'action': 'scroll',
        'distance': -150,
        'points': [
          {'x': 50, 'y': 50},
        ],
      });
      expect(input.log, ['scroll down 300 at 100 100', 'scroll up 300 at 100 100']);
    });

    test('refuses what it cannot do', () async {
      final one = [
        {'x': 1, 'y': 1},
      ];
      expect(await _fails(tool, {'action': 'drag', 'points': one}), contains('two points'));
      expect(await _fails(tool, {'action': 'drag', 'points': one + one}), contains('all the same'));
      expect(await _fails(tool, {'action': 'jump', 'points': one}), contains('must be click'));
      expect(await _fails(tool, {'button': 'side', 'points': one}), contains('left, middle or right'));
      expect(await _fails(tool, {'points': []}), contains('1 to 100'));
      expect(
        await _fails(tool, {
          'points': [
            {'x': 1000, 'y': 1},
          ],
        }),
        contains('inside the 1000x500'),
      );
      final blind = pointerTool(input, reference: () => null);
      expect(await _fails(blind, {'points': one}), contains('screenshot'));
      final plain = pointerTool(_PlainInput(), reference: () => _shot);
      expect(
        await _fails(plain, {
          'action': 'drag',
          'points':
              one +
              [
                {'x': 5, 'y': 5},
              ],
        }),
        contains('not supported'),
      );
      expect(await _fails(plain, {'action': 'scroll', 'points': one}), contains('not supported'));
      expect(input.log, isEmpty);
    });
  });

  group('keyboard', () {
    late FakeInput input;

    setUp(() => input = FakeInput());

    test('is not offered to models but can be dispatched', () {
      final registry = ToolRegistry()..register(keyboardTool(input));
      expect(registry.specs, isEmpty);
      expect(registry.has('keyboard'), isTrue);
    });

    test('clicks keys and chords by default, with the modifiers on each', () async {
      final tool = keyboardTool(input);
      await _run(tool, {'keys': 'ctrl+s'});
      await _run(tool, {'keys': 'enter tab'});
      await _run(tool, {
        'keys': 'a c',
        'modifiers': ['ctrl'],
      });
      await _run(tool, {
        'modifiers': ['super'],
      });
      expect(input.log, ['keys ctrl+s', 'keys enter tab', 'keys ctrl+a ctrl+c', 'keys super']);
    });

    test('types text, and with modifiers presses each character with them', () async {
      final tool = keyboardTool(input);
      final r = await _run(tool, {'text': 'hello world'});
      expect(r['chars'], 11);
      await _run(tool, {
        'text': 't a',
        'modifiers': ['ctrl', 'shift'],
      });
      expect(input.log, ['type hello world', 'keys ctrl+shift+t ctrl+shift+space ctrl+shift+a']);
    });

    test('holds keys down until up, then lets go of all held keys', () async {
      final tool = keyboardTool(input);
      final r = await _run(tool, {'action': 'down', 'keys': 'shift'});
      expect(r['held'], ['shift']);
      await _run(tool, {'action': 'down', 'keys': 'a'});
      await _run(tool, {'action': 'up', 'keys': 'a'});
      await _run(tool, {'action': 'up'});
      expect(input.log, ['keydown shift', 'keydown a', 'keyup a', 'keyup shift']);
      // Nothing is held any more.
      final none = await _run(tool, {'action': 'up'});
      expect(none['released'], isEmpty);
    });

    test('a held key is let go by itself after the limit', () async {
      final tool = keyboardTool(input, holdLimit: const Duration(milliseconds: 30));
      await _run(tool, {
        'action': 'down',
        'modifiers': ['ctrl'],
      });
      expect(input.log, ['keydown ctrl']);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(input.log, ['keydown ctrl', 'keyup ctrl']);
      // Pressing again restarts the limit for that key only once.
      await _run(tool, {'action': 'down', 'keys': 'x'});
      await _run(tool, {'action': 'down', 'keys': 'x'});
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(input.log.where((l) => l == 'keyup x'), hasLength(1));
    });

    test('refuses what it cannot do', () async {
      final tool = keyboardTool(input);
      expect(await _fails(tool, {}), contains('keys or text'));
      expect(await _fails(tool, {'action': 'tap', 'keys': 'a'}), contains('click, down or up'));
      expect(
        await _fails(tool, {
          'keys': 'a',
          'modifiers': ['hyper'],
        }),
        contains('Modifiers'),
      );
      expect(await _fails(tool, {'action': 'down'}), contains('keys to hold'));
      final plain = keyboardTool(_PlainInput());
      expect(await _fails(plain, {'action': 'down', 'keys': 'a'}), contains('not supported'));
      expect(input.log, isEmpty);
    });
  });
  group('written commands run as expected', () {
    // Grid units: x counts double on the 2000x1000 screen, y once.
    final cases = <String, List<String>>{
      'pointer click (100,200)': ['click 200 200 left'],
      'pointer click (100,200),(300,400) (500,600)': [
        'click 200 200 left',
        'wait 1000',
        'click 600 400 left',
        'wait 1000',
        'click 1000 600 left',
      ],
      'pointer right click (10,20)': ['click 20 20 right'],
      'pointer middle click (10,20)': ['click 20 20 middle'],
      'pointer double click (10,20)': ['dblclick 20 20 left'],
      'pointer move (10,20) (30,40)': ['move 20 20', 'wait 100', 'move 60 40'],
      'pointer drag (10,20) to (30,40) to (50,60)': ['drag 20 20 > 60 40 > 100 60 left'],
      'pointer scroll (500,500,-100)': ['scroll up 100 at 1000 500'],
      'keyboard ctrl+s': ['keys ctrl+s'],
      'keyboard enter tab enter': ['keys enter', 'keys tab', 'keys enter'],
      'keyboard (hello world)': ['type hello world'],
      'keyboard ctrl shift (t)': ['keys ctrl+shift+t'],
      'keyboard down shift\nkeyboard up shift': ['keydown shift', 'keyup shift'],
      'keyboard down ctrl\nkeyboard up': ['keydown ctrl', 'keyup ctrl'],
      'keyboard down ctrl shift\nkeyboard up': ['keydown ctrl', 'keydown shift', 'keyup ctrl', 'keyup shift'],
      'keyboard hold ctrl+shift\nkeyboard release shift': ['keydown ctrl', 'keydown shift', 'keyup shift'],
      'keyboard ctrl+shift': ['keydown ctrl', 'keydown shift', 'keyup shift', 'keyup ctrl'],
      'keyboard super': ['keys super'],
    };
    for (final MapEntry(key: written, value: expected) in cases.entries) {
      test(written.replaceAll('\n', ' / '), () async {
        final input = _ScrollInput();
        Future<void> wait(Duration d) async => input.log.add('wait ${d.inMilliseconds}');
        final registry = ToolRegistry()
          ..register(pointerTool(input, reference: () => _shot, wait: wait))
          ..register(keyboardTool(input));
        final parser = SpokenActionParser();
        final actions = <SpokenAction>[];
        // As GPT-Live streams it: a few characters at a time.
        for (var i = 0; i < written.length; i += 3) {
          parser.add(written.substring(i, min(i + 3, written.length)));
          actions.addAll(parser.takeActions());
        }
        parser.finish();
        actions.addAll(parser.takeActions());
        for (final a in actions) {
          // The backend keeps the gaps between actions of one command.
          if (a.gap > Duration.zero && a.tool == 'pointer') await wait(a.gap);
          final r = await registry.dispatch(a.tool, jsonEncode(a.args));
          expect(r.ok, isTrue, reason: '${a.tool} ${a.args}: ${r.json}');
        }
        expect(input.log, expected);
      });
    }
  });
}
