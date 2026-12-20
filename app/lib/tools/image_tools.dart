import '../core/voice/voice_backend.dart' show ToolSpec;
import 'tool_registry.dart';

ToolDefinition imageGenerationTool({
  required Future<Map<String, Object?>> Function(
    String prompt,
    String? size,
    String action,
    String? sourceMessageId,
  )
  generate,
}) => ToolDefinition(
  spec: const ToolSpec(
    name: 'generate_image',
    description:
        'Make a picture, or change one of this chat with action edit. Runs in the background: "queued" is not '
        'finished, and the picture appears in the chat by itself. Call it once per request.',
    parameters: {
      'type': 'object',
      'properties': {
        'prompt': {
          'type': 'string',
          'description': 'Complete visual description, or what to change',
        },
        'action': {
          'type': 'string',
          'enum': ['generate', 'edit'],
        },
        'source_message_id': {
          'type': 'string',
          'description': 'For edit; omit for the latest picture',
        },
        'size': {
          'type': 'string',
          'enum': ['auto', '1024x1024', '1536x1024', '1024x1536'],
          'description': 'Omit to use Settings',
        },
      },
      'required': ['prompt'],
      'additionalProperties': false,
    },
  ),
  handler: (args, call) => generate(
    args.str('prompt'),
    args.containsKey('size') ? args.str('size') : null,
    args.str('action', 'generate'),
    args.containsKey('source_message_id')
        ? args.str('source_message_id')
        : null,
  ),
);
