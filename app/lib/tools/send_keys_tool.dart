import '../core/voice/voice_backend.dart';
import '../platform/input_control.dart';
import 'tool_registry.dart';

/// `send_keys`: key presses into another app's window (replaces key_combo).
/// [phone]: Android, where `keys` also takes the system keys (home screen,
/// recents, notifications).
ToolDefinition sendKeysTool(InputControl input, {bool phone = false}) => ToolDefinition(
  spec: ToolSpec(
    name: 'send_keys',
    description: phone
        ? 'Press keys in the app the user was using. action for copy, paste and the like; keys for "home", '
              '"back", "recents", "notifications", "quick_settings", arrows and pageup/pagedown (they scroll when '
              'no editor is active), or exact chords such as "ctrl+c", which need Android 13+ and an active '
              'editor. "dispatched" means sent, not that the app reacted.'
        : 'Press keys in the app the user was using, or in window. action for copy, paste and the like, '
              'mapped per app; keys for exact chords: "ctrl+c", "ctrl+alt+shift+a", "esc", "alt+tab", or several '
              'in order: "ctrl+a ctrl+c". Meta is Super.',
    parameters: {
      'type': 'object',
      'properties': {
        'action': {
          'type': 'string',
          'enum': ['copy', 'paste', 'cut', 'select_all', 'undo', 'redo', 'escape', 'enter', 'back'],
        },
        'keys': {'type': 'string', 'description': 'Instead of action'},
        'window': {'type': 'string', 'description': 'Title or class, e.g. "firefox"'},
      },
    },
  ),
  handler: (args, call) async {
    final keys = args.strOrNull('keys');
    final actionName = args.strOrNull('action');
    final action = KeyAction.parse(actionName);
    final hasKeys = keys != null && keys.trim().isNotEmpty;
    if (hasKeys && actionName != null) throw ToolFailure('give keys or action, not both');
    if (actionName != null && action == null) throw ToolFailure('unknown action "$actionName"');
    if (!hasKeys && action == null) throw ToolFailure('give keys or action');
    try {
      final r = await input.sendKeys(
        keys: (keys == null || keys.trim().isEmpty) ? null : keys,
        action: (keys == null || keys.trim().isEmpty) ? action : null,
        target: KeyTarget(window: args.strOrNull('window')),
      );
      return {'ok': true, ...r.toJson()};
    } on FormatException catch (e) {
      throw ToolFailure('bad keys: ${e.message}');
    } on StateError catch (e) {
      throw ToolFailure(e.message);
    }
  },
);
