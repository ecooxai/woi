/// Media transport for the gpt-live backend (research/REALTIME_API.md §3).
///
/// gpt-live only accepts microphone audio over RTP, so the backend needs a
/// real WebRTC peer connection. This interface keeps the backend testable
/// without the native plugin: unit tests use a fake, the app uses
/// `FlutterLiveRtcTransport` (live_rtc_flutter.dart), which lets libwebrtc
/// own the microphone and speaker (and so gives echo cancellation for free).
abstract class LiveRtcTransport {
  /// Creates the peer connection (iceServers=[]), the sendrecv mic track and
  /// the `oai-events` data channel; returns the offer SDP once ICE gathering
  /// is complete (host candidates only: ~20–50 ms).
  Future<String> createOffer();

  /// Applies the SDP answer returned by call creation.
  Future<void> setAnswer(String sdp);

  /// Mutes / unmutes the outgoing mic track (push-to-talk, mute). May be
  /// called before [createOffer]: the track is then created in that state.
  void setMicEnabled(bool enabled);

  /// Releases native microphone capture immediately for an exclusive held
  /// recording. Completes only after in-flight capture opens are stopped.
  /// May be set before [createOffer]; a suspended offer must not open a mic.
  /// Resuming restores capture only when the microphone is enabled.
  Future<void> setCaptureSuspended(bool suspended);

  /// Mutes / unmutes playback of the assistant's remote audio track
  /// (local barge-in flush and the stop button). May be called before
  /// [createOffer], like [setMicEnabled].
  void setSpeakerEnabled(bool enabled);

  /// Peer connection state names (`connected`, `failed`, `closed`, ...).
  Stream<String> get connectionStates;

  /// Short description for diagnostics (devices in use).
  String get description;

  Future<void> close();
}

/// Optional native control-event channel. A backend that uses this capability
/// owns non-audio events exclusively through [controlEvents] for that session;
/// merging its receipts with sideband copies can advance an uncorrelated queue
/// twice. The sideband remains the audio source and startup fallback.
abstract interface class LiveRtcEventSource {
  Stream<String> get controlEvents;

  /// Completes when the channel can receive control events, or fails if it
  /// closes. The owner supplies a bounded startup timeout and must await this
  /// before accepting input. Closing the transport releases a pending wait.
  Future<void> waitForControlReady();
}

/// Optional: the screen as live video. GPT-Live takes a video line only in the
/// first offer, so the line is always made there and the picture starts later.
abstract interface class LiveRtcScreenVideo {
  /// Whether the offer has a video line (false: the call is voice only).
  bool get offersScreenVideo;

  /// Starts or stops sending the screen; returns whether it is being sent.
  Future<bool> shareScreen(bool on);

  /// What is really sent (size, frames, bytes), for diagnostics.
  Future<Map<String, Object?>> screenVideoStats();

  /// Size in pixels of the frames the video line sends, when known.
  ({int width, int height})? get screenFrameSize;

  /// The screen is now [width] x [height]: frames are measured from it, and a
  /// running capture restarts at the new size.
  Future<void> screenResized(int width, int height);
}

/// Frame size for a screen of [width] x [height] streamed at [wantHeight]
/// ([screenVideoScale]); even, as encoders send them.
/// [scale] is the factor the video line already uses, when it was set.
({int width, int height})? screenFrameSizeFor(double width, double height, int wantHeight, {double? scale}) {
  if (width <= 0 || height <= 0) return null;
  final by = scale ?? screenVideoScale(height, wantHeight);
  int even(double v) => (v / by).round() ~/ 2 * 2;
  return (width: even(width), height: even(height));
}

/// How the screen is streamed: at [LiveRtcOptions.screenVideoHeight] lines at
/// most (by default its own size, so small text stays sharp), at most
/// [LiveRtcOptions.screenVideoFps] frames a second, using at most
/// [LiveRtcOptions.screenVideoKbps]. Saved screen clips use the same size and
/// frame rate, so the chat shows what the model got.

/// [AppSettings.screenVideoHeight] value for half the screen's size.
const kScreenVideoHalf = -2;

/// WebRTC's scaleResolutionDownBy for a screen [screenHeight] lines high sent
/// at [wantHeight] lines at most (0 = its own size, [kScreenVideoHalf] = half
/// of it). Never scales up.
double screenVideoScale(double screenHeight, int wantHeight) {
  if (wantHeight == kScreenVideoHalf) return screenHeight > 0 ? 2.0 : 1.0;
  return wantHeight > 0 && screenHeight > wantHeight ? screenHeight / wantHeight : 1.0;
}

/// Device and processing options for a WebRTC transport.
class LiveRtcOptions {
  const LiveRtcOptions({
    this.inputDeviceMatch,
    this.outputDeviceMatch,
    this.echoCancellation = true,
    this.androidAudioRoute = 'phone',
    this.noiseSuppression = true,
    this.autoGainControl = true,
    this.screenVideo = false,
    this.screenVideoKbps = 1000,
    this.screenVideoHeight = 0,
    this.screenVideoFps = 10,
    this.micKbps,
  });

  /// Case-insensitive substring of the input device label (null = default).
  final String? inputDeviceMatch;

  /// Case-insensitive substring of the output device label (null = default).
  final String? outputDeviceMatch;
  final bool echoCancellation;

  /// Android's saved output route. Media keeps MODE_NORMAL and media volume;
  /// phone uses MODE_IN_COMMUNICATION and voice-call volume.
  final String androidAudioRoute;
  final bool noiseSuppression;
  final bool autoGainControl;

  /// Offer a video line for [LiveRtcScreenVideo].
  final bool screenVideo;

  /// The most that video may use (kbit/s); a still screen needs far less.
  final int screenVideoKbps;

  /// The most lines that video may have; 0 sends the screen at its own size.
  final int screenVideoHeight;

  /// The most frames a second that video may have.
  final int screenVideoFps;

  /// The most the microphone's Opus audio may use (kbit/s); null leaves it to
  /// WebRTC (about 32 for speech).
  final int? micKbps;
}

/// [sdp] (the other side's answer) asking for Opus audio of up to [kbps].
String withOpusBitrate(String sdp, int kbps) {
  final pt = RegExp(r'^a=rtpmap:(\d+) opus/48000', multiLine: true, caseSensitive: false).firstMatch(sdp)?[1];
  return pt == null ? sdp : _withFormat(sdp, pt, 'maxaveragebitrate', kbps * 1000);
}

/// [sdp] (the other side's answer) starting the video at [kbps]. WebRTC would
/// begin low and send a small, blurred screen for the first 10 to 40 seconds.
String withVideoStartBitrate(String sdp, int kbps) {
  final codecs = RegExp(r'^a=rtpmap:(\d+) (?:H264|H265|VP8|VP9|AV1)/90000', multiLine: true, caseSensitive: false);
  for (final pt in [for (final m in codecs.allMatches(sdp)) m[1]!]) {
    sdp = _withFormat(sdp, pt, 'x-google-start-bitrate', kbps);
  }
  return sdp;
}

String _withFormat(String sdp, String pt, String name, int value) {
  final fmtp = RegExp('^a=fmtp:$pt ([^\r\n]*)', multiLine: true);
  if (fmtp.hasMatch(sdp)) {
    return sdp.replaceFirstMapped(fmtp, (m) {
      final kept = m[1]!.split(';').where((p) => p.trim().isNotEmpty && !p.trim().startsWith('$name='));
      return 'a=fmtp:$pt ${[...kept, '$name=$value'].join(';')}';
    });
  }
  return sdp.replaceFirstMapped(
    RegExp('^a=rtpmap:$pt [^\r\n]*(\r?\n)', multiLine: true),
    (m) => '${m[0]}a=fmtp:$pt $name=$value${m[1]}',
  );
}

typedef LiveRtcTransportFactory = LiveRtcTransport Function();

/// Native Android's parser only reads mandatory/optional key-value lists.
/// Keep browser-style properties too for other native/browser implementations.
Map<String, Object> liveAudioConstraints(
  LiveRtcOptions options, {
  required bool android,
  required bool externalEchoCapture,
  String? deviceId,
}) {
  final aec = !externalEchoCapture && options.echoCancellation;
  return {
    'echoCancellation': aec,
    'noiseSuppression': options.noiseSuppression,
    'autoGainControl': options.autoGainControl,
    if (deviceId != null || android)
      'optional': [
        if (deviceId != null) {'sourceId': deviceId},
        if (android) ...[
          {'googEchoCancellation': aec},
          {'echoCancellation': aec},
          {'googNoiseSuppression': options.noiseSuppression},
          {'googAutoGainControl': options.autoGainControl},
        ],
      ],
  };
}
