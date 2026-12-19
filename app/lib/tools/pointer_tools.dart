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
        'Use for every requested click or pointer movement when available. '
        'Send a clear description of ONE immediate action and its visible target; do not guess coordinates. '
        'A dedicated gpt-6-luna agent sees a fresh screenshot and performs only that pointer action. '
        'Use scroll_screen for page scrolling when available. Do not use shell commands or another agent to control the pointer. '
        'Wait for the result and never retry after user cancellation until a new user request.',
    parameters: {
      'type': 'object',
      'properties': {
        'action': {
          'type': 'string',
          'enum': ['click', 'move'],
        },
        'request': {
          'type': 'string',
          'description': 'Self-contained pointer action, target, location, and click type when needed.',
        },
      },
      'required': ['action', 'request'],
      'additionalProperties': false,
    },
  ),
  handler: (args, call) => control(args.str('action'), args.str('request'), call.callId),
);

/// Only a single explicit pointer action can bypass the general planner.
/// Mixed tasks keep the normal planner; their click/move tools still route
/// through Luna individually, with a new screenshot for each action.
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
  if (!const {'click_screen', 'move_pointer', 'drag_pointer', 'scroll_screen'}.contains(spec.name)) return spec;
  return ToolSpec(
    name: spec.name,
    description: spec.description,
    parameters: {
      ...spec.parameters,
      'properties': {
        ...?(spec.parameters['properties'] as Map?)?.cast<String, Object?>(),
        'image_width': {
          'type': 'integer',
          'description': 'Width in pixels of the image (screenshot or video frame) the point was read from',
        },
      },
      'required': [...?(spec.parameters['required'] as List?)?.cast<String>(), 'image_width'],
    },
  );
}

/// [args] with every coordinate in pixels of [shot]. They are in pixels of an
/// image of the same screen that is `image_width` wide ([withImageWidth]);
/// a width that cannot be meant so (0 as filler, a point outside) is ignored.
Map<String, Object?> pointsInShot(Map<String, Object?> args, Screenshot? shot) {
  final width = args['image_width'];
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

ToolDefinition dragPointerTool(DragInput input, {required Screenshot? Function() reference}) => ToolDefinition(
  spec: const ToolSpec(
    name: 'drag_pointer',
    description:
        'Press at the first point, move through every point in order while holding, and release at the last point. '
        'For dragging and dropping items, sliders, selecting text or an area, resizing, and drawing a line. '
        'points are in pixels of the latest screenshot: two for a straight drag, more for a path. '
        'Set hold to keep still for a long press first, which phones need to pick up an icon or list item; '
        'it is not needed with a mouse.',
    parameters: {
      'type': 'object',
      'properties': {
        'points': {
          'type': 'array',
          'minItems': 2,
          'maxItems': 100,
          'description': 'The path: start, any points between, end.',
          'items': {
            'type': 'object',
            'properties': {
              'x': {'type': 'integer', 'description': 'X in screenshot pixels'},
              'y': {'type': 'integer', 'description': 'Y in screenshot pixels'},
            },
            'required': ['x', 'y'],
            'additionalProperties': false,
          },
        },
        'button': {
          'type': 'string',
          'enum': ['left', 'middle', 'right'],
          'description': 'Default left.',
        },
        'hold': {'type': 'boolean', 'description': 'Long press before moving. Default false.'},
      },
      'required': ['points'],
      'additionalProperties': false,
    },
  ),
  handler: (args, call) async {
    final shot = reference();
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
ToolDefinition scrollScreenTool(ScreenScrollInput input, {required Screenshot? Function() reference}) => ToolDefinition(
  spec: const ToolSpec(
    name: 'scroll_screen',
    description:
        'Scroll the visible app or page up, down, left or right. '
        'Direction means where to read next: down reveals later content. '
        'How far: distance in pixels of the latest screenshot, or amount, 0.1 to 5 viewports, default 1. A mouse wheel '
        'only comes close to a pixel distance. Optionally give x AND y, the place to scroll at, '
        'in pixels of the latest screenshot. Omit coordinates to use the current main viewport. '
        'On Android auto uses supported accessibility actions and falls back to a bounded gesture when refused; '
        'gesture explicitly swipes the viewport. A dispatched result proves delivery, not that content moved '
        '(the page may be at an edge); inspect the screen if needed. Never retry after user takeover without a new request.',
    parameters: {
      'type': 'object',
      'properties': {
        'direction': {
          'type': 'string',
          'enum': ['up', 'down', 'left', 'right'],
        },
        'amount': {'type': 'number', 'minimum': 0.1, 'maximum': 5, 'description': 'Viewport amounts; default 1.'},
        'distance': {
          'type': 'integer',
          'description': 'Pixels of the latest screenshot to scroll, 1 to 10000; replaces amount.',
        },
        'x': {'type': 'integer', 'description': 'Optional pane anchor X in latest screenshot pixels; requires y.'},
        'y': {'type': 'integer', 'description': 'Optional pane anchor Y in latest screenshot pixels; requires x.'},
        'strategy': {
          'type': 'string',
          'enum': ['auto', 'gesture'],
        },
      },
      'required': ['direction'],
      'additionalProperties': false,
    },
  ),
  handler: (given, call) async {
    final shot = reference();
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
