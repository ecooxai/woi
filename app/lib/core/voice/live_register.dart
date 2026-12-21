import 'dart:io' show Platform;

import '../../platform/audio_io.dart';
import '../../platform/live_audio_replay.dart';
import '../auth/auth.dart';
import 'backend_factory.dart';
import 'live_rtc_flutter.dart';
import 'live_rtc_transport.dart';
import 'live_webrtc_backend.dart';

/// Registers the gpt-live (WebRTC) backend with the factory's [GptLiveHook].
/// Linux leases the platform system-wide AEC source before WebRTC opens
/// capture. Other platforms retain their native WebRTC processing.
void registerGptLive() {
  GptLiveHook.register((ctx) {
    final byKey = ctx.settings.liveUsesApiKey;
    return LiveWebRtcBackend(
      transportFactory: () => FlutterLiveRtcTransport(
        options: LiveRtcOptions(
          echoCancellation: ctx.settings.echoCancellation,
          androidAudioRoute: ctx.settings.androidAudioRoute.name,
          screenVideo: ctx.settings.liveSeesScreenVideo,
          screenVideoKbps: ctx.settings.screenVideoKbps,
          screenVideoHeight: ctx.settings.screenVideoHeight,
          screenVideoFps: ctx.settings.screenVideoFps,
          micKbps: ctx.settings.liveMicKbps,
        ),
        captureDeviceProvider: ctx.settings.echoCancellation && ctx.audio is ExternalEchoCapture
            ? (ctx.audio! as ExternalEchoCapture).acquireEchoCapture
            : null,
      ),
      audioReplay: NativeLiveAudioReplay.forPlatform(),
      credentialsProvider: ctx.credentials,
      sessionCredentials: byKey ? () => resolveCredentials(AuthMode.apiKey, ctx.settings.apiKey) : null,
      sessionVoice: ctx.settings.voice,
      sessionModel: ctx.settings.delegateModel,
      delegationFastModel: ctx.settings.delegateModel,
      textModel: ctx.settings.textModelEnabled,
      pointerControl: ctx.settings.livePointerControl,
      speechEagerness: ctx.settings.liveEagerness,
      delegationObserver: ctx.delegationObserver,
      delegationReasoningEffort: ctx.settings.textReasoningEffort,
      delegationReasoningEffortProvider: ctx.textReasoningEffort,
      recentConversation: ctx.recentConversation,
      // Linux cancels all speaker output from the mic (system-monitor AEC),
      // so a reply held while the user talks can play later on its own
      // player. Untested with the Android route: replies play at once there.
      speakAfterQuietMs: ctx.speakAfterQuietMs,
      quietReplyPlayer: Platform.isLinux ? ctx.audio?.openPlayer : null,
    );
  });
}
