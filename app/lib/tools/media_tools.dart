import '../core/voice/voice_backend.dart' show ToolSpec;
import 'tool_registry.dart';

/// What the camera and media tools act on (AppController in the app).
class MediaToolsHost {
  const MediaToolsHost({
    required this.setCamera,
    required this.cameraOn,
    required this.inspectMedia,
    this.cameraStatus,
    this.setCameraFacing,
    this.setScreenSharing,
    this.screenSharingStatus,
  });

  /// Turns the camera on/off; returns the tool result.
  final Future<Map<String, Object?>> Function(bool on) setCamera;
  final bool Function() cameraOn;
  final Future<Map<String, Object?>> Function()? cameraStatus;
  final Future<Map<String, Object?>> Function(String facing)? setCameraFacing;
  final Future<Map<String, Object?>> Function(bool on)? setScreenSharing;
  final Future<Map<String, Object?>> Function()? screenSharingStatus;

  /// Attaches the open viewer item's content to the conversation and returns
  /// the tool result (`ok: false` when nothing is open).
  final Future<Map<String, Object?>> Function(String? question) inspectMedia;
}

ToolSpec _spec(String name, String description, Map<String, Object?> props, [List<String> required = const []]) =>
    ToolSpec(
      name: name,
      description: description,
      parameters: {'type': 'object', 'properties': props, 'required': required, 'additionalProperties': false},
    );

/// `camera` (open/close/status) and `inspect_media` (look at / listen to what
/// is open in Woi's viewer).
List<ToolDefinition> mediaTools(MediaToolsHost host) => [
  ToolDefinition(
    spec: _spec(
      'camera',
      'Open, close, switch or check the camera; start it only when the user asks for that. Pending or starting is '
          'not active yet; status tells.',
      {
        'action': {
          'type': 'string',
          'enum': ['open', 'close', 'status', 'switch'],
        },
        'facing': {
          'type': 'string',
          'enum': ['front', 'back'],
          'description': 'Android only; needed for switch',
        },
      },
      ['action'],
    ),
    handler: (args, _) async {
      final action = args.str('action', 'status');
      final facing = args['facing'] as String?;
      if (facing != null && action != 'open' && action != 'switch') {
        throw ToolFailure('facing is only valid for open or switch.');
      }
      if (action == 'status') {
        return host.cameraStatus != null
            ? await host.cameraStatus!()
            : {'ok': true, 'on': host.cameraOn(), 'state': host.cameraOn() ? 'active' : 'inactive', 'pending': false};
      }
      if (action == 'switch' && facing == null) throw ToolFailure('switch requires facing: front or back.');
      if (facing != null) {
        if (host.setCameraFacing == null) throw ToolFailure('Camera facing selection is unavailable on this platform.');
        return host.setCameraFacing!(facing);
      }
      return host.setCamera(action == 'open');
    },
  ),
  ToolDefinition(
    spec: _spec(
      'screen_share',
      'Start, stop or check sharing this phone\'s screen with Woi; start it only when the user asks for that. '
          'Never accept Android\'s consent for the user. permission_pending or starting is not active yet; status '
          'tells.',
      {
        'action': {
          'type': 'string',
          'enum': ['start', 'stop', 'status'],
        },
      },
      ['action'],
    ),
    isEnabled: () => host.setScreenSharing != null && host.screenSharingStatus != null,
    handler: (args, _) async {
      if (args.str('action') == 'status') return host.screenSharingStatus!();
      return host.setScreenSharing!(args.str('action') == 'start');
    },
  ),
  ToolDefinition(
    spec: _spec(
      'inspect_media',
      'Look at or listen to what is open in Woi\'s media viewer: the image, the current video frame, an audio '
          'transcript or a text excerpt.',
      {
        'question': {'type': 'string'},
      },
    ),
    handler: (args, call) async {
      final q = args.str('question');
      return host.inspectMedia(q.isEmpty ? null : q);
    },
  ),
];
