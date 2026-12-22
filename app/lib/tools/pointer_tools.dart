import 'dart:math';

import '../core/voice/voice_backend.dart';
import '../platform/input_control.dart';
import '../platform/screen_capture.dart';
import 'tool_registry.dart';

ToolDefinition pointerControlTool({
  required bool Function() enabled,
  required Future<Map<String, Object?>> Function(String action, String request, String callId) control,
}) => ToolDefinition(
  isEnabled: enabled,
  spec: const ToolSpec(
    name: 'control_pointer',
    description:
        'Click or move the pointer. A text model that sees the screen better than you takes a fresh screenshot and '
        'does ONE action. Give the target in the user\'s own words, without coordinates.',
    parameters: {
      'type': 'object',
      'properties': {
        'action': {
          'type': 'string',
          'enum': ['click', 'move'],
        },
        'request': {'type': 'string', 'description': 'Target and its place in the user\'s own words, and the click type; add no label you only guess'},
      },
      'required': ['action', 'request'],
      'additionalProperties': false,
    },
  ),
  handler: (args, call) => control(args.str('action'), args.str('request'), call.callId),
);

/// Only a single explicit pointer action can bypass the general planner.
/// Mixed tasks keep the normal planner; their click/move tools still route
/// through the text model individually, with a new screenshot for each action.
String? pointerAction(String request) {
  var text = request.trim().toLowerCase();
  text = text.replaceFirst(RegExp(r'^(?:(?:ok(?:ay)?|hey|woi|please|now)[\s,]+)*'), '');
  text = text.replaceFirst(
    RegExp(r"^(?:(?:can|could|would|will)\s+you\s+(?:please\s+)?|i\s+(?:want|need)\s+you\s+to\s+|go\s+ahead\s+and\s+)"),
    '',
  );
  // Never discard a later action or condition to get the fast path.
  if (RegExp(r'\b(?:and\s+(?:then\s+)?|then\s+|after\s+|before\s+|if\s+|unless\s+)|;|\n').hasMatch(text)) return null;
  if (RegExp(r'^(?:(?:double|right|left|middle)[ -]?)?(?:click|tap)\b').hasMatch(text)) return 'click';
  if (RegExp(r'^(?:move|position|place|put)\s+(?:the\s+)?(?:mouse(?:\s+pointer)?|pointer|cursor)\b|^hover\b')
      .hasMatch(text)) {
    return 'move';
  }
  return null;
}

bool _usableShot(Screenshot? s) =>
    s != null && s.width > 0 && s.height > 0 && s.originalWidth > 0 && s.originalHeight > 0;

/// [spec] also asking for the width of the image a point was read from, for a
/// model that gets screenshots and, at another size, video of the same screen.
ToolSpec withImageWidth(ToolSpec spec) {
  if (!const {'click_screen', 'move_pointer', 'drag_pointer', 'scroll_screen', 'pointer'}.contains(spec.name)) return spec;
  return ToolSpec(
    name: spec.name,
    description: spec.description,
    parameters: {
      ...spec.parameters,
      'properties': {
        ...?(spec.parameters['properties'] as Map?)?.cast<String, Object?>(),
        'image_width': {'type': 'integer', 'description': 'Width in pixels of the image the point was read from'},
      },
      'required': [...?(spec.parameters['required'] as List?)?.cast<String>(), 'image_width'],
    },
  );
}

/// [spec] for a model that sees the screen only as video: its points are
/// pixels of a frame [width] x [height] ([inScreenUnits]), or of a
/// [kVideoGrid] grid over the frame when its size is not known.
ToolSpec withScreenUnits(ToolSpec spec, {int width = kVideoGrid, int height = kVideoGrid}) {
  if (!const {'click_screen', 'move_pointer', 'drag_pointer', 'scroll_screen', 'pointer'}.contains(spec.name)) return spec;
  Map<String, Object?> unit(int v) => {'type': 'integer', 'enum': [v], 'description': 'Always $v'};
  return ToolSpec(
    name: spec.name,
    description: spec.description,
    parameters: {
      ...spec.parameters,
      'properties': {
        ...?(spec.parameters['properties'] as Map?)?.cast<String, Object?>(),
        'image_width': unit(width),
        'image_height': unit(height),
      },
      'required': [...?(spec.parameters['required'] as List?)?.cast<String>(), 'image_width', 'image_height'],
    },
  );
}

/// Grid of [withScreenUnits] when the frame size is not known.
const kVideoGrid = 1000;

/// [args] with every coordinate in pixels of [shot]. They are in pixels of an
/// image of the same screen that is `image_width` wide ([withImageWidth]);
/// a width that cannot be meant so (0 as filler, a point outside) is ignored.
/// With `image_height` as well ([inScreenUnits]) both axes count in their own
/// unit, whatever the shape of the screen.
Map<String, Object?> pointsInShot(Map<String, Object?> args, Screenshot? shot) {
  final width = args['image_width'];
  if (inScreenUnits(args) && shot != null && _usableShot(shot)) return _unitsInShot(args, shot);
  if (width is! num || shot == null || !_usableShot(shot) || width < 160 || width == shot.width) return args;
  final scale = shot.width / width;
  if (args['x'] case final num x when x >= width) return args;
  // "The centre of the screen" in screenshot pixels, named with the width of
  // the video frame next to it: seen live, and the position settles it.
  if (args['position'] == 'center' && _nearCentre(args['x'], shot.width) && _nearCentre(args['y'], shot.height)) {
    return args;
  }
  Object? fit(Object? v, int size) => v is num && v.isFinite ? (v * scale).round().clamp(0, size - 1) : v;
  Map<String, Object?> point(Map<String, Object?> p) => {
    ...p,
    if (p.containsKey('x')) 'x': fit(p['x'], shot.width),
    if (p.containsKey('y')) 'y': fit(p['y'], shot.height),
  };
  final points = args['points'], distance = args['distance'];
  if (points is List && points.any((p) => p is Map && p['x'] is num && (p['x'] as num) >= width)) return args;
  return {
    ...point(args),
    if (points is List) 'points': [for (final p in points) p is Map ? point(p.cast<String, Object?>()) : p],
    if (distance is num && distance > 0) 'distance': (distance * scale).round(),
  };
}

/// [args] name points in a grid laid over the whole screen, as GPT-Live writes
/// them from its live video, and not in pixels of a screenshot.
bool inScreenUnits(Map<String, Object?> args) =>
    args['image_width'] is num &&
    args['image_height'] is num &&
    (args['image_width'] as num) > 0 &&
    (args['image_height'] as num) > 0;

Map<String, Object?> _unitsInShot(Map<String, Object?> args, Screenshot shot) {
  final sx = shot.width / (args['image_width'] as num), sy = shot.height / (args['image_height'] as num);
  Object? fit(Object? v, double scale, int size) =>
      v is num && v.isFinite ? (v * scale).round().clamp(0, size - 1) : v;
  Map<String, Object?> point(Map<String, Object?> p) => {
    ...p,
    if (p.containsKey('x')) 'x': fit(p['x'], sx, shot.width),
    if (p.containsKey('y')) 'y': fit(p['y'], sy, shot.height),
  };
  final points = args['points'], distance = args['distance'];
  final sideways = args['direction'] == 'left' || args['direction'] == 'right';
  return {
    ...point(args),
    if (points is List) 'points': [for (final p in points) p is Map ? point(p.cast<String, Object?>()) : p],
    if (distance is num && distance > 0) 'distance': max(1, (distance * (sideways ? sx : sy)).round()),
  };
}

bool _nearCentre(Object? v, int size) => v is num && (v - size / 2).abs() <= size * .01;

/// A point of the latest screenshot as a screen point, or null when [x] and
/// [y] are not whole pixels inside it.
Point<int>? _screenPoint(Screenshot shot, Object? x, Object? y) {
  if (x is! num || y is! num || !x.isFinite || !y.isFinite || x != x.roundToDouble() || y != y.roundToDouble()) {
    return null;
  }
  if (x < 0 || x >= shot.width || y < 0 || y >= shot.height) return null;
  return shot.toScreen(x, y);
}

/// [capture] takes a screenshot to measure [inScreenUnits] points by while
/// there is no [reference] yet.
ToolDefinition dragPointerTool(
  DragInput input, {
  required Screenshot? Function() reference,
  Future<Screenshot?> Function()? capture,
}) => ToolDefinition(
  spec: const ToolSpec(
    name: 'drag_pointer',
    description:
        'Hold the button from the first point through every point to the last: drag items, move sliders, select, '
        'resize, draw. Points are pixels of the latest screenshot.',
    parameters: {
      'type': 'object',
      'properties': {
        'points': {
          'type': 'array',
          'minItems': 2,
          'maxItems': 100,
          'items': {
            'type': 'object',
            'properties': {
              'x': {'type': 'integer'},
              'y': {'type': 'integer'},
            },
            'required': ['x', 'y'],
            'additionalProperties': false,
          },
        },
        'button': {
          'type': 'string',
          'enum': ['left', 'middle', 'right'],
        },
        'hold': {'type': 'boolean', 'description': 'Long press first, to pick up an item on a phone'},
      },
      'required': ['points'],
      'additionalProperties': false,
    },
  ),
  handler: (args, call) async {
    final shot = reference() ?? (inScreenUnits(args) ? await capture?.call() : null);
    final raw = pointsInShot(args, shot)['points'];
    if (raw is! List || raw.length < 2 || raw.length > 100) throw ToolFailure('Give 2 to 100 points.');
    final button = MouseButton.values.asNameMap()[args.str('button', 'left')];
    if (button == null) throw ToolFailure('The button must be left, middle or right.');
    if (shot == null || !_usableShot(shot)) throw ToolFailure('Take a screenshot before dragging.');
    final points = <Point<int>>[];
    for (final (i, p) in raw.indexed) {
      final point = p is Map ? _screenPoint(shot, p['x'], p['y']) : null;
      if (point == null) {
        throw ToolFailure('Point ${i + 1} is not a whole pixel inside the ${shot.width}x${shot.height} screenshot.');
      }
      points.add(point);
    }
    if (points.every((p) => p == points.first)) throw ToolFailure('The points are all the same; a drag must move.');
    await input.drag(points, button: button, hold: args.boolean('hold'));
    return {
      'ok': true,
      'screen_points': [
        for (final p in points) [p.x, p.y],
      ],
    };
  },
);

/// Scrolling has a deterministic viewport default, so it does not need a
/// guessed click target or an image-model round trip. Optional pane anchors
/// still use the exact screenshot coordinate transform used by clicks.
ToolDefinition scrollScreenTool(
  ScreenScrollInput input, {
  required Screenshot? Function() reference,
  Future<Screenshot?> Function()? capture,
}) => ToolDefinition(
  spec: const ToolSpec(
    name: 'scroll_screen',
    description:
        'Scroll the page; down shows later content. How far: distance in pixels of the latest screenshot, or '
        'amount in viewports (default 1). x and y: the place to scroll at, in pixels of the latest screenshot; '
        'else the main view. The result proves delivery, not that the page moved.',
    parameters: {
      'type': 'object',
      'properties': {
        'direction': {
          'type': 'string',
          'enum': ['up', 'down', 'left', 'right'],
        },
        'amount': {'type': 'number', 'minimum': 0.1, 'maximum': 5},
        'distance': {'type': 'integer', 'description': '1 to 10000, instead of amount'},
        'x': {'type': 'integer'},
        'y': {'type': 'integer'},
        'strategy': {
          'type': 'string',
          'enum': ['auto', 'gesture'],
          'description': 'Android: gesture swipes',
        },
      },
      'required': ['direction'],
      'additionalProperties': false,
    },
  ),
  handler: (given, call) async {
    final shot = reference() ?? (inScreenUnits(given) ? await capture?.call() : null);
    final args = pointsInShot(given, shot);
    final direction = ScrollDirection.values.asNameMap()[args.str('direction')];
    if (direction == null) throw ToolFailure('Scroll direction must be up, down, left or right.');
    // A live model fills in every parameter: 0 means it gave no distance.
    final wanted = args['distance'] == 0 ? null : args['distance'];
    int? distance;
    if (wanted != null) {
      if (wanted is! num || !(wanted >= 1 && wanted <= 10000)) {
        throw ToolFailure('Scroll distance must be 1 to 10000 pixels.');
      }
      final vertical = direction == ScrollDirection.up || direction == ScrollDirection.down;
      final scale = shot != null && _usableShot(shot) ? (vertical ? shot.scaleY : shot.scaleX) : 1.0;
      distance = (wanted * scale).round().clamp(1, 10000);
    }
    final amount = distance == null ? args['amount'] ?? 1 : 1;
    if (amount is! num || !amount.isFinite || amount < 0.1 || amount > 5) {
      throw ToolFailure('Scroll amount must be between 0.1 and 5 viewports.');
    }
    final strategy = args.str('strategy', 'auto');
    if (!const {'auto', 'gesture'}.contains(strategy)) throw ToolFailure('Scroll strategy must be auto or gesture.');
    final x = args['x'], y = args['y'];
    Point<int>? point;
    // Likewise 0, 0: no pane is anchored at the corner of the screen.
    if ((x != null || y != null) && !(x == 0 && y == 0)) {
      if (x is! num || y is! num || !x.isFinite || !y.isFinite || x != x.roundToDouble() || y != y.roundToDouble()) {
        throw ToolFailure('Give both integer x and y screenshot coordinates, or omit both.');
      }
      if (shot == null || !_usableShot(shot)) {
        throw ToolFailure(
          'Take a screenshot before selecting a scroll pane, or omit coordinates for the current viewport.',
        );
      }
      point = _screenPoint(shot, x, y);
      if (point == null) throw ToolFailure('The scroll anchor is outside the latest screenshot.');
    }
    final result = await input.scroll(
      direction: direction,
      amount: amount.toDouble(),
      distance: distance,
      at: point,
      strategy: strategy,
    );
    return {
      'ok': true,
      ...result,
      if (point != null) 'screen_xy': [point.x, point.y],
    };
  },
);

/// Only a complete, unambiguous viewport request bypasses the planner. Pane
/// targets, conditions and mixed tasks retain the full model/tool path.
Map<String, Object?>? scrollAction(String request) {
  var text = request.trim().toLowerCase().replaceAll(RegExp(r'[.!?]+$'), '').trim();
  text = text.replaceFirst(RegExp(r'^(?:(?:ok(?:ay)?|hey|woi|please|now)[\s,]+)*'), '');
  text = text.replaceFirst(RegExp(r'^(?:(?:can|could|would|will)\s+you\s+(?:please\s+)?|go\s+ahead\s+and\s+)'), '');
  text = text.replaceFirst(RegExp(r'\s+please$'), '').trim();
  final pixels = RegExp(
    r'^scroll(?:\s+(?:the\s+)?(?:page|screen))?\s+(up|down|left|right)\s+(?:by\s+)?([0-9]{1,5})\s*(?:px|pixels?)$',
  ).firstMatch(text);
  if (pixels != null) {
    final distance = int.parse(pixels.group(2)!);
    return distance < 1 || distance > 10000 ? null : {'direction': pixels.group(1), 'distance': distance};
  }
  final match = RegExp(
    r'^scroll(?:\s+(?:the\s+)?(?:page|screen))?\s+(up|down|left|right)'
    r'(?:\s+(?:by\s+)?(?:(a|one|two|three|four|five|half|[0-9]+(?:\.[0-9]+)?)\s+(?:a\s+)?(?:page|screen|viewport)s?|(a little|a bit)))?$',
  ).firstMatch(text);
  if (match == null) return null;
  final word = match.group(2);
  final amount = word == null
      ? (match.group(3) == null ? 1.0 : 0.25)
      : const {'a': 1.0, 'one': 1.0, 'two': 2.0, 'three': 3.0, 'four': 4.0, 'five': 5.0, 'half': 0.5}[word] ??
            double.tryParse(word);
  if (amount == null || amount < 0.1 || amount > 5) return null;
  return {'direction': match.group(1), 'amount': amount};
}

/// Wait between the clicks of one `pointer` call with several points.
const kPointerClickGap = Duration(seconds: 1);

/// Wait between the points of one `pointer` move.
const kPointerMoveStep = Duration(milliseconds: 100);

/// One tool for the whole pointer: click (each point in turn, a second apart),
/// double_click, move, drag (through every point, about 0.1 s per point) and
/// scroll (at the first point; a negative distance scrolls up).
/// [capture] takes a screenshot to measure [inScreenUnits] points by while
/// there is no [reference] yet; [wait] is the pause between points.
ToolDefinition pointerTool(
  InputControl input, {
  required Screenshot? Function() reference,
  Future<Screenshot?> Function()? capture,
  Future<void> Function(Duration) wait = Future.delayed,
}) => ToolDefinition(
  offered: false,
  spec: const ToolSpec(
    name: 'pointer',
    description:
        'Click, double-click, move, drag or scroll the pointer at points in pixels of the latest screenshot. '
        'Several click points are clicked one by one, a second apart; a drag goes through every point.',
    parameters: {
      'type': 'object',
      'properties': {
        'action': {
          'type': 'string',
          'enum': ['click', 'double_click', 'move', 'drag', 'scroll'],
        },
        'points': {
          'type': 'array',
          'minItems': 1,
          'maxItems': 100,
          'items': {
            'type': 'object',
            'properties': {
              'x': {'type': 'integer'},
              'y': {'type': 'integer'},
            },
            'required': ['x', 'y'],
            'additionalProperties': false,
          },
        },
        'button': {
          'type': 'string',
          'enum': ['left', 'middle', 'right'],
        },
        'distance': {'type': 'integer', 'description': 'Scroll: pixels, negative scrolls up'},
      },
      'required': ['points'],
      'additionalProperties': false,
    },
  ),
  handler: (given, call) async {
    final action = given.str('action', 'click');
    if (!const {'click', 'double_click', 'move', 'drag', 'scroll'}.contains(action)) {
      throw ToolFailure('The action must be click, double_click, move, drag or scroll.');
    }
    final button = MouseButton.values.asNameMap()[given.str('button', 'left')];
    if (button == null) throw ToolFailure('The button must be left, middle or right.');
    final wanted = given['distance'];
    if (wanted != null && (wanted is! num || !wanted.isFinite)) throw ToolFailure('The distance must be a number.');
    // Scaled like a point; the sign says which way.
    final shot = reference() ?? await capture?.call();
    final args = pointsInShot({...given, 'distance': ?(wanted as num?)?.abs()}, shot);
    final raw = args['points'];
    if (raw is! List || raw.isEmpty || raw.length > 100) throw ToolFailure('Give 1 to 100 points.');
    if (shot == null || !_usableShot(shot)) throw ToolFailure('Take a screenshot before using the pointer.');
    final points = <Point<int>>[];
    for (final (i, p) in raw.indexed) {
      final point = p is Map ? _screenPoint(shot, p['x'], p['y']) : null;
      if (point == null) {
        throw ToolFailure('Point ${i + 1} is not a whole pixel inside the ${shot.width}x${shot.height} screenshot.');
      }
      points.add(point);
    }
    final done = <Point<int>>[];
    switch (action) {
      case 'drag':
        if (points.length < 2) throw ToolFailure('A drag needs at least two points.');
        if (points.every((p) => p == points.first)) throw ToolFailure('The points are all the same; a drag must move.');
        if (input is! DragInput) throw ToolFailure('Dragging is not supported here.');
        await (input as DragInput).drag(points, button: button);
        done.addAll(points);
      case 'scroll':
        if (input is! ScreenScrollInput) throw ToolFailure('Scrolling is not supported here.');
        final d = args['distance'];
        final pixels = d is num && d > 0 ? (d * shot.scaleY).round().clamp(1, 10000) : null;
        final result = await (input as ScreenScrollInput).scroll(
          direction: wanted is num && wanted < 0 ? ScrollDirection.up : ScrollDirection.down,
          distance: pixels,
          at: points.first,
        );
        return {
          'ok': true,
          'action': action,
          ...result,
          'screen_points': [
            [points.first.x, points.first.y],
          ],
        };
      default:
        for (final (i, p) in points.indexed) {
          if (i > 0) await wait(action == 'move' ? kPointerMoveStep : kPointerClickGap);
          switch (action) {
            case 'move':
              await input.moveMouse(p.x, p.y);
            case 'double_click':
              await input.doubleClick(p.x, p.y, button: button);
            default:
              await input.click(p.x, p.y, button: button);
          }
          done.add(p);
        }
    }
    return {
      'ok': true,
      'action': action,
      if (button != MouseButton.left) 'button': button.name,
      'screen_points': [
        for (final p in done) [p.x, p.y],
      ],
    };
  },
);
