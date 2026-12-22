import 'dart:async';

import '../core/voice/voice_backend.dart';
import '../platform/input_control.dart';
import 'long_text_paste.dart';
import 'tool_registry.dart';

/// Keys held down with `keyboard` action down are let go after this long.
const kKeyHoldLimit = Duration(seconds: 10);

/// One tool for the whole keyboard: click (press and release) keys like
/// "ctrl+s", or type text, with modifiers held for it; down holds keys (let go
/// by up, or after [holdLimit]); up without keys lets go of all held keys.
ToolDefinition keyboardTool(InputControl input, {LongTextPaste? longText, Duration holdLimit = kKeyHoldLimit}) {
  final held = <String, (KeyChord, Timer)>{};

  KeyHoldInput holding() =>
      input is KeyHoldInput ? input as KeyHoldInput : throw ToolFailure('Holding keys down is not supported here.');

  Future<void> release(String name) async {
    final h = held.remove(name);
    if (h == null) return;
    h.$2.cancel();
    await holding().keyUp(h.$1);
  }

  return ToolDefinition(
    offered: false,
    spec: const ToolSpec(
      name: 'keyboard',
      description:
          'Press keys ("ctrl+s", "enter", "ctrl+a ctrl+c") or type text, optionally with modifiers held. '
          'down holds keys (released by up, or after 10 s); up without keys releases every held key.',
      parameters: {
        'type': 'object',
        'properties': {
          'action': {
            'type': 'string',
            'enum': ['click', 'down', 'up'],
          },
          'keys': {'type': 'string'},
          'modifiers': {
            'type': 'array',
            'items': {
              'type': 'string',
              'enum': ['ctrl', 'shift', 'alt', 'super'],
            },
          },
          'text': {'type': 'string'},
        },
        'additionalProperties': false,
      },
    ),
    handler: (args, call) async {
      final action = args.str('action', 'click');
      final keys = args.str('keys').trim();
      final text = args.str('text');
      final rawMods = args['modifiers'];
      final mods = <String>[
        if (rawMods is List)
          for (final m in rawMods) '$m'.trim().toLowerCase(),
      ];
      for (final m in mods) {
        if (!const {'ctrl', 'shift', 'alt', 'super'}.contains(m)) {
          throw ToolFailure('Modifiers are ctrl, shift, alt and super.');
        }
      }
      List<KeyChord> chords(String spec) {
        try {
          return parseKeySequence(spec);
        } on FormatException catch (e) {
          throw ToolFailure(e.message);
        } on ArgumentError catch (e) {
          throw ToolFailure('${e.message}');
        }
      }

      // Held keys one by one: "ctrl shift" and "ctrl+shift" hold both
      // (as one sequence they would wait for a final key).
      List<KeyChord> heldChords(String spec) => [
        for (final token in spec.split(RegExp(r'\s+')))
          if (token.isNotEmpty)
            ...(_modifiersOnly(token) ? [for (final part in token.split('+')) ...chords(part)] : chords(token)),
      ];

      // The modifiers go with every chord: "ctrl" and "a c" are ctrl+a ctrl+c.
      String withMods(String spec) => [
        for (final k in spec.split(RegExp(r'\s+')))
          if (k.isNotEmpty) [...mods, k].join('+'),
      ].join(' ');

      switch (action) {
        case 'down':
          final spec = keys.isEmpty ? mods.join('+') : withMods(keys);
          if (spec.isEmpty) throw ToolFailure('Give the keys to hold down.');
          final pressed = <String>[];
          for (final chord in heldChords(spec)) {
            final name = '$chord';
            held.remove(name)?.$2.cancel();
            await holding().keyDown(chord);
            held[name] = (chord, Timer(holdLimit, () => unawaited(release(name).catchError((Object _) {}))));
            pressed.add(name);
          }
          return {'ok': true, 'action': 'down', 'held': pressed, 'released_after_s': holdLimit.inSeconds};
        case 'up':
          final spec = keys.isEmpty ? mods.join('+') : withMods(keys);
          final names = <String>[];
          if (spec.isEmpty) {
            names.addAll(held.keys);
            for (final name in [...held.keys]) {
              await release(name);
            }
          } else {
            for (final chord in heldChords(spec)) {
              final name = '$chord';
              if (held.containsKey(name)) {
                await release(name);
              } else {
                await holding().keyUp(chord);
              }
              names.add(name);
            }
          }
          return {'ok': true, 'action': 'up', 'released': names};
        case 'click':
          if (keys.isEmpty && text.isEmpty) {
            if (mods.isEmpty) throw ToolFailure('Give keys or text.');
            if (mods.length == 1) {
              final r = await input.sendKeys(keys: mods.single);
              return {'ok': true, ...r.toJson()};
            }
          }
          // Only modifiers, like ctrl+shift: pressed together, then let go.
          final only = keys.isEmpty && text.isEmpty ? mods.join('+') : (mods.isEmpty ? keys : '');
          if (only.contains('+') && !only.contains(RegExp(r'\s')) && _modifiersOnly(only)) {
            final together = heldChords(only);
            for (final c in together) {
              await holding().keyDown(c);
            }
            for (final c in together.reversed) {
              await holding().keyUp(c);
            }
            return {'ok': true, 'keys': only};
          }
          final result = <String, Object?>{'ok': true};
          if (keys.isNotEmpty) {
            final r = await input.sendKeys(keys: withMods(keys));
            result.addAll(r.toJson());
          }
          if (text.isNotEmpty) {
            if (mods.isNotEmpty) {
              // Each character as a chord with the modifiers: ctrl+shift (t).
              final spec = [
                for (final c in text.split(''))
                  [
                    ...mods,
                    switch (c) {
                      ' ' => 'space',
                      '+' => 'plus',
                      '\n' => 'enter',
                      '\t' => 'tab',
                      _ => c,
                    },
                  ].join('+'),
              ].join(' ');
              final r = await input.sendKeys(keys: spec);
              result.addAll(r.toJson());
            } else {
              final TextInputReceipt receipt;
              if (input case final AcknowledgedTextInput acknowledged) {
                receipt = await acknowledged.typeTextWithReceipt(text);
              } else if (longText != null && text.length > LongTextPaste.threshold) {
                receipt = await longText.paste(text);
              } else {
                await input.typeText(text);
                receipt = const TextInputReceipt(delivery: 'dispatched', backend: 'platform_input');
              }
              result.addAll({'chars': text.length, ...receipt.toJson()});
            }
          }
          return result;
        default:
          throw ToolFailure('The action must be click, down or up.');
      }
    },
  );
}

const _modifierNames = {'ctrl', 'control', 'shift', 'alt', 'super', 'meta', 'win', 'windows', 'cmd', 'command'};

/// "ctrl+shift": a chord of modifiers only, with no key to end it.
bool _modifiersOnly(String token) {
  final parts = token.toLowerCase().split('+');
  return parts.length > 1 && parts.every(_modifierNames.contains);
}
