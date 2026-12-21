import 'dart:convert';
import 'dart:io';

import '../../platform/key_chords.dart' show PasteKeys;
import '../../platform/screen_capture.dart' show kDefaultScreenshotJpegQuality, kMinScreenshotJpegQuality;
import '../auth/auth.dart';
import '../responses/reasoning.dart';
import '../voice/live_rtc_transport.dart' show kScreenVideoHalf;

export '../voice/live_rtc_transport.dart' show kScreenVideoHalf;

enum MicMode {
  handsFree('Hands-free'),
  pushToTalk('Push-to-talk'),
  muted('Muted');

  const MicMode(this.label);
  final String label;
}

/// Who does pointer and keyboard work in a GPT-Live session with live screen
/// video. GPT-Live has no tools there; it writes the action with its position
/// and the app carries it out.
enum LivePointerControl {
  textModel('Text model'),

  /// GPT-Live does what it sees at once; the text model does longer tasks.
  both('GPT-Live first'),

  /// The text model gets no pointer and keyboard tools.
  liveOnly('GPT-Live only');

  const LivePointerControl(this.label);
  final String label;
}

/// Colour theme of the UI.
enum AppTheme {
  light('Light'),
  dark('Dark'),
  system('System');

  const AppTheme(this.label);
  final String label;
}

/// How Woi's own audio goes through Android's audio system.
enum AndroidAudioRoute {
  /// The call path: hardware/platform call echo cancellation, call volume,
  /// headset or loudspeaker.
  phone('Phone (echo cancellation)'),

  /// Media volume, speech-recognition capture, and playback-reference software AEC.
  media('Media');

  const AndroidAudioRoute(this.label);
  final String label;
}

/// Which voice backend the app talks to.
enum BackendMode {
  gptLive('gpt-live (WebRTC)'),
  direct('Direct realtime (gpt-realtime-2.1)'),
  apiKey('OpenAI API key'),
  apiKeyLive('gpt-live (OpenAI API key)');

  const BackendMode(this.label);
  final String label;

  /// Credentials this mode authenticates with.
  AuthMode get authMode => this == apiKey || this == apiKeyLive ? AuthMode.apiKey : AuthMode.codex;

  /// GPT-Live over WebRTC, with either login.
  bool get isLive => this == gptLive || this == apiKeyLive;

  static BackendMode of(AuthMode auth, AudioModelFamily family) => switch ((auth, family)) {
    (AuthMode.codex, AudioModelFamily.live) => gptLive,
    (AuthMode.codex, AudioModelFamily.realtime) => direct,
    (AuthMode.apiKey, AudioModelFamily.live) => apiKeyLive,
    (AuthMode.apiKey, AudioModelFamily.realtime) => apiKey,
  };
}

/// Audio model family, separate from which credentials authenticate it.
/// It is derived from [BackendMode]; no additional persisted setting is needed.
enum AudioModelFamily { realtime, live }

/// gpt-live models (WebRTC path, research/REALTIME_API.md §3).
const kVoiceModels = ['gpt-live-1.2', 'gpt-live-1.1', 'gpt-live-1', 'gpt-live-1-codex'];

final _numberedLive = RegExp(r'^gpt-live-(\d+)\.(\d+)$');

/// gpt-live sees the screen from 1.2 on: pictures go to the selected text
/// model inside its session, live video to gpt-live itself (API key only).
bool liveModelSeesVideo(String model) {
  final v = _numberedLive.firstMatch(model.trim());
  if (v == null) return false;
  final major = int.parse(v[1]!), minor = int.parse(v[2]!);
  return major > 1 || major == 1 && minor >= 2;
}

/// Models that work on wss://api.openai.com/v1/realtime (§2.1).
const kRealtimeModels = [
  'gpt-realtime-2.1',
  'gpt-realtime-2.1-mini',
  'gpt-realtime-2',
  'gpt-realtime-1.5',
  'gpt-realtime',
  'gpt-realtime-mini',
];

/// Voices of the realtime WebSocket models (direct and API-key modes).
/// Whether this desktop can be streamed without asking: X11 gives the screen
/// directly, Wayland shows a picker for every session. Tests set it.
bool screenVideoSupported =
    Platform.isLinux &&
    (Platform.environment['WAYLAND_DISPLAY'] ?? '').isEmpty &&
    (Platform.environment['DISPLAY'] ?? '').isNotEmpty;

/// Voices of the realtime models, and of GPT-Live sessions opened with an API
/// key (which may not use [kLiveVoices]: "Session access denied").
const kVoices = ['marin', 'cedar', 'alloy', 'ash', 'ballad', 'coral', 'echo', 'sage', 'shimmer', 'verse'];

/// v3 voices accepted by gpt-live (§3.1). Realtime voices (marin, alloy...)
/// are incompatible and rejected before opening its transport.
const kLiveVoices = [
  'cove',
  'juniper',
  'maple',
  'spruce',
  'ember',
  'vale',
  'breeze',
  'arbor',
  'sol',
  'aube',
  'bubbie',
  'haetsal', //
  'hanul',
  'himari',
  'leher',
  'miko',
  'neer',
  'porto',
  'rindo',
  'rio',
  'rivage',
  'selva',
  'sonna',
  'tinta',
  'viola',
];
const kLiveDefaultVoice = 'cove';

/// [AppSettings.editApplyDelay] value: edits wait for an explicit Apply.
const kRequireApproval = -1;

/// Default share of the window width taken by the chat pane (wide layout).
const kDefaultChatPaneFraction = 0.42;

/// Bounds of [AppSettings.chatPaneFraction].
const kChatPaneMinFraction = 0.25;
const kChatPaneMaxFraction = 0.6;

/// Choices for [AppSettings.editApplyDelay] (seconds).
const kEditApplyDelays = [0, 3, 5, 10, kRequireApproval];

/// Choices for [AppSettings.recordingRate] (Hz), best first.
const kRecordingRates = [48000, 24000, 16000];

/// "High (48 kHz)"
String recordingRateLabel(int rate) => switch (rate) {
  48000 => 'High (48 kHz)',
  24000 => 'Standard (24 kHz)',
  _ => 'Small files (${rate ~/ 1000} kHz)',
};

/// [AppSettings.screenVideoKbps] default, range and step.
const kDefaultScreenVideoKbps = 1000;
const kMinScreenVideoKbps = 250;
const kMaxScreenVideoKbps = 4000;
const kScreenVideoKbpsStep = 250;

/// [AppSettings.screenVideoFps] default and range.
const kDefaultScreenVideoFps = 10;
const kMinScreenVideoFps = 1;
const kMaxScreenVideoFps = 30;

/// [AppSettings.speakAfterQuietMs] default and range.
const kDefaultSpeakAfterQuietMs = 2000;
const kMaxSpeakAfterQuietMs = 5000;

/// "500 kbit/s", "1 Mbit/s", "1.25 Mbit/s".
String bitrateLabel(int kbps) =>
    kbps < 1000 ? '$kbps kbit/s' : '${(kbps / 1000).toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '')} Mbit/s';

/// [AppSettings.screenVideoHeight] choices in lines; 0 = the screen's own size,
/// [kScreenVideoHalf] = half of it (540 lines on a 1080-line screen).
const kScreenVideoHeights = [0, kScreenVideoHalf, 1440, 1080, 720, 540];
const kDefaultScreenVideoHeight = 0;

/// "Native (screen size)", "Half (half the screen size)", "1080p".
String screenVideoHeightLabel(int lines) => switch (lines) {
  kScreenVideoHalf => 'Half (half the screen size)',
  <= 0 => 'Native (screen size)',
  _ => '${lines}p',
};

/// [AppSettings.replyDelayMs] default and range.
const kDefaultReplyDelayMs = 0;
const kMinReplyDelayMs = 0;
const kMaxReplyDelayMs = 5000;

/// The default until settings carried 'replyDelayDefault'. Saved files hold
/// it whether or not it was chosen, so it moves to the new default once.
const _oldReplyDelayMs = 2000;

/// [AppSettings.idleStandbySeconds] default and upper bound (0 = off).
const kDefaultIdleStandbySeconds = 60;
const kMaxIdleStandbySeconds = 600;

class AppSettings {
  const AppSettings({
    this.backendMode = BackendMode.gptLive,
    this.apiKey = '',
    this.voiceModel = 'gpt-live-1.1',
    this.realtimeModel = 'gpt-realtime-2.1',
    this.voice = 'marin',
    this.compressionThreshold = 10000,
    this.compressionModel = 'gpt-6-luna',
    this.delegateModel = 'gpt-6-luna',
    this.textModelEnabled = true,
    this.textReasoningEffort = 'medium',
    this.imageModel = 'gpt-image-2.6-flare',
    this.imageQuality = 'low',
    this.imageSize = '1024x1024',
    this.imageFormat = 'jpeg',
    this.webSearchEnabled = true,
    this.useLunaPointer = true,
    this.livePointerAgent = false,
    this.screenshotDelayMs = 1200,
    this.autoScreenshot = true,
    this.liveScreenVideo = true,
    this.livePointerControl = LivePointerControl.both,
    this.pasteKeys = PasteKeys.ctrlShiftV,
    this.screenVideoKbps = kDefaultScreenVideoKbps,
    this.screenVideoHeight = kDefaultScreenVideoHeight,
    this.screenVideoFps = kDefaultScreenVideoFps,
    this.speakAfterQuietMs = kDefaultSpeakAfterQuietMs,
    this.screenshotScale = 0.0,
    this.screenshotJpegQuality = kDefaultScreenshotJpegQuality,
    this.assistantKeepAliveSeconds = 120,
    this.confirmBeforeBash = true,
    this.runBashInTerminal = false,
    this.micMode = MicMode.handsFree,
    this.imageTokenCost = 765,
    this.thinkingEarcon = false,
    this.liveVoice = 'cove',
    this.workspaceDir = '',
    this.imageFullCount = 3,
    this.imageScaledCount = 5,
    this.imageScaleDivisor = 5,
    this.theme = AppTheme.light,
    this.editApplyDelay = 5,
    this.cameraReplacesScreenshot = false,
    this.fallbackToDirectOnLimit = false,
    this.echoCancellation = true,
    this.recordingRate = 48000,
    this.androidAudioRoute = AndroidAudioRoute.phone,
    this.stopWordDetection = true,
    this.stopWords = const ['stop'],
    this.usageGuardPercent = 20,
    this.chatPaneFraction = kDefaultChatPaneFraction,
    this.replyDelayMs = kDefaultReplyDelayMs,
    this.idleStandbySeconds = kDefaultIdleStandbySeconds,
    this.useLatestModels = true,
    this.knownModels = const [],
    this.screenSize = '',
    this.extraInstructions = '',
  });

  final BackendMode backendMode;
  final String apiKey;

  /// gpt-live model (gpt-live mode).
  final String voiceModel;

  /// Realtime WebSocket model (direct and API-key modes, and the gpt-live fallback).
  final String realtimeModel;
  final String voice;
  final int compressionThreshold;
  final String compressionModel;
  final String delegateModel;

  /// Off: the audio model never hands work to a text model. [delegateModel]
  /// stays remembered.
  final bool textModelEnabled;

  /// Thinking level of [delegateModel], for everything it does.
  final String textReasoningEffort;
  static const textReasoningEffortChoices = kTextReasoningEffortChoices;
  static List<String> textReasoningEffortChoicesFor(String model) => reasoningEffortChoices(model);

  /// The image model ID is sent unchanged to the selected provider.
  final String imageModel;

  /// Rendering quality for generated images.
  final String imageQuality;

  /// Generated image dimensions, or auto for the provider's choice.
  final String imageSize;
  static const imageSizeChoices = ['1024x1024', '1024x1536', '1536x1024', 'auto'];

  /// Encoded output format; JPEG is shown as JPG in the settings UI.
  final String imageFormat;
  static const imageFormatChoices = ['jpeg', 'png', 'webp'];

  /// Make current web information available to the assistant.
  final bool webSearchEnabled;

  /// Realtime: [delegateModel] finds the target of a click or move on a fresh
  /// screenshot, instead of the audio model giving coordinates.
  final bool useLunaPointer;

  /// The same for GPT-Live. Off by default: its tools are already used by
  /// [delegateModel], which clicks directly and faster.
  final bool livePointerAgent;

  /// The pointer switch that belongs to the current backend.
  bool get pointerAgentOn => backendMode.isLive ? livePointerAgent : useLunaPointer;
  AppSettings withPointerAgent(bool on) =>
      backendMode.isLive ? copyWith(livePointerAgent: on) : copyWith(useLunaPointer: on);

  /// The selected voice model is a GPT-Live that sees the screen.
  bool get liveVideoModel => backendMode.isLive && liveModelSeesVideo(voiceModel);

  /// That session clicks with coordinates, without a separate pointer request.
  bool get liveModelClicks => liveVideoModel && !lunaPointerActive;

  /// [pointerAgentOn] as it applies now.
  bool get lunaPointerActive => pointerAgentOn && textModelEnabled;

  /// Searching the web is done by a text model.
  bool get webSearchActive => webSearchEnabled && textModelEnabled;
  final int screenshotDelayMs;
  final bool autoScreenshot;

  /// Desktop: GPT-Live 1.2 watches the screen as live video. The ChatGPT login
  /// does not pass video on, so this opens the session with the saved API key.
  final bool liveScreenVideo;

  /// Who clicks and types while GPT-Live sees the screen as video. See
  /// [livePointerActive]. In live tests at 1000 kbit/s GPT-Live hit the target as
  /// surely as the text model, in half the time.
  final LivePointerControl livePointerControl;

  /// Keys Woi presses to paste text it enters (long text, paste actions).
  final PasteKeys pasteKeys;

  /// The most the live screen video may use, in kbit/s.
  final int screenVideoKbps;

  /// The most lines the live screen video may have; 0 sends the screen at its
  /// own size, [kScreenVideoHalf] at half of it. One of [kScreenVideoHeights].
  final int screenVideoHeight;

  /// The most frames a second the live screen video may have.
  final int screenVideoFps;

  /// GPT-Live may answer while the user still talks: its text shows at once,
  /// its voice waits until the user has been quiet this long (ms). 0: speak
  /// at once. Linux only; elsewhere replies are heard at once.
  final int speakAfterQuietMs;

  /// An API key is there for live sessions: chosen as the login (the saved one
  /// or OPENAI_API_KEY), or saved next to the ChatGPT login.
  bool get hasLiveKey => authMode == AuthMode.apiKey || apiKey.trim().isNotEmpty;

  /// GPT-Live gets the screen as video.
  bool get liveSeesScreenVideo =>
      screenVideoSupported && liveVideoModel && liveScreenVideo && autoScreenshot && hasLiveKey;

  /// GPT-Live itself clicks and types, as far as [livePointerControl] says.
  bool get livePointerActive => liveSeesScreenVideo && livePointerControl != LivePointerControl.textModel;

  /// GPT-Live sessions are opened with, and billed to, the API key.
  bool get liveUsesApiKey => backendMode == BackendMode.apiKeyLive || liveSeesScreenVideo;

  bool get _usesLiveVoice => backendMode.isLive && !liveUsesApiKey;

  /// Screenshots sent to the model: fraction of the screen's physical
  /// pixels (0.25-1, never upscaled) and JPEG quality in percent
  /// ([kMinScreenshotJpegQuality]-100; lower means smaller and faster to send).
  final double screenshotScale;
  final int screenshotJpegQuality;

  /// Android assistant panel: how long the voice session stays connected
  /// after the panel closes (the mic closes at once), so the next activation
  /// skips the 2-7 s handshake. 0: suspend shortly after closing.
  final int assistantKeepAliveSeconds;
  static const List<int> assistantKeepAliveChoices = [0, 30, 120, 300];
  final bool confirmBeforeBash;

  /// run_bash runs visibly in the terminal's AI tab (output still returned).
  final bool runBashInTerminal;
  final MicMode micMode;

  /// Heuristic context cost of one screenshot, in tokens.
  final int imageTokenCost;

  /// Soft chime at the end of the user's speech while the reply is coming.
  final bool thinkingEarcon;

  /// gpt-live voice (its own voice set, see [kLiveVoices]).
  final String liveVoice;

  /// Directory relative paths resolve against; empty = launch directory
  /// (or \$HOME when launched from \$HOME or /).
  final String workspaceDir;

  /// Image compaction tiers: the newest [imageFullCount] screenshots stay at
  /// full resolution, the next [imageScaledCount] are sent at
  /// 1/[imageScaleDivisor] width and height, older ones become text.
  final int imageFullCount;
  final int imageScaledCount;
  final int imageScaleDivisor;

  /// UI colour theme (light by default).
  final AppTheme theme;

  /// Seconds an AI note/file edit preview counts down before it applies
  /// itself (one of [kEditApplyDelays]); [kRequireApproval] = wait for an
  /// explicit Apply.
  final int editApplyDelay;

  /// While the camera is on its frame replaces the turn's screenshot
  /// (default: both are attached).
  final bool cameraReplacesScreenshot;

  /// When gpt-live answers with the ChatGPT usage limit (HTTP 429), connect
  /// with Direct realtime instead until the limit resets.
  final bool fallbackToDirectOnLimit;

  /// Remove what the speakers play (Woi's voice, music, videos) from the
  /// microphone: PipeWire WebRTC echo canceller on Linux, the platform
  /// AEC/NS/AGC for Android Phone, software AEC for Android Media, and libwebrtc for gpt-live.
  final bool echoCancellation;

  /// Sample rate (Hz) of the recordings saved in the chat, one of
  /// [kRecordingRates]. The voice models take 24 kHz whatever this is; at 48
  /// GPT-Live also gets its microphone audio less compressed.
  final int recordingRate;

  /// Android only: [AndroidAudioRoute.phone] (default) or media.
  final AndroidAudioRoute androidAudioRoute;

  /// Offline stop-word spotting (sherpa-onnx, on device) while Woi speaks:
  /// saying a stop word cuts Woi right away, without waiting for the server.
  final bool stopWordDetection;

  /// The words [stopWordDetection] listens for (English, default "stop").
  final List<String> stopWords;

  /// When either Codex usage window (5 h, week) has less than this many
  /// percent remaining, delegation and compaction use gpt-6-luna even if a
  /// more expensive model is selected. 0 = off.
  final int usageGuardPercent;

  /// Wide two-pane layout: share of the width taken by the chat pane.
  final double chatPaneFraction;

  /// Direct realtime: extra silence (ms) that ends the user's spoken turn.
  /// Shorter pauses stay in the same message; 0 answers as soon as the server
  /// hears the speech end. GPT-Live takes it as [liveEagerness].
  final int replyDelayMs;

  /// GPT-Live 1.2 has no silence time, only three levels of how readily it
  /// replies in a pause ('medium' is the server's own default).
  String get liveEagerness => switch (replyDelayMs) {
    0 => 'high',
    <= 1500 => 'medium',
    _ => 'low',
  };

  /// After this many idle seconds, hands-free and gpt-live push-to-talk close
  /// the session. Hands-free wakes on speech; push-to-talk waits for a press.
  /// Typed text wakes either mode. 0: stay connected.
  final int idleStandbySeconds;

  /// Move selected models to newer versions of the same family when found.
  final bool useLatestModels;

  /// Models seen by the last check, to tell a new release from an older
  /// version the user chose on purpose.
  final List<String> knownModels;

  /// The screen size Woi last saw, as "1920x1080" ('' = not seen yet): a
  /// different size at start or later is told to the model.
  final String screenSize;

  /// The user's own text, added to the end of the voice model's system
  /// prompt ('' = none). A change reconnects the session.
  final String extraInstructions;

  /// The voice used by the current backend mode.
  String get activeVoice => _usesLiveVoice ? liveVoice : voice;

  /// Voices the current backend mode accepts.
  List<String> get voiceChoices => _usesLiveVoice ? kLiveVoices : kVoices;

  AuthMode get authMode => backendMode.authMode;

  /// The selected audio model, retaining each family's saved choice.
  String get audioModel => audioModelFamily == AudioModelFamily.live ? voiceModel : realtimeModel;

  AudioModelFamily get audioModelFamily => backendMode.isLive ? AudioModelFamily.live : AudioModelFamily.realtime;

  /// Changing login never overwrites saved models or voices, and keeps the
  /// active family. Only a live model that a key cannot open gives way to
  /// realtime.
  AppSettings withAuthMode(AuthMode mode) {
    if (mode == authMode) return this;
    final keep = mode == AuthMode.codex || liveModelSeesVideo(voiceModel);
    return copyWith(backendMode: BackendMode.of(mode, keep ? audioModelFamily : AudioModelFamily.realtime));
  }

  /// A reason to disable [model] of [family] in the UI, or null if selectable.
  /// Build availability is supplied by the caller instead of depending on a
  /// registered transport from this settings/persistence layer.
  String? audioModelUnavailableReason(AudioModelFamily family, String model, {bool liveAvailable = true}) {
    if (family != AudioModelFamily.live) return null;
    if (!liveAvailable) return 'gpt-live is not available in this build.';
    if (authMode == AuthMode.apiKey && !liveModelSeesVideo(model)) {
      return 'Needs the Codex login. With an API key, use gpt-live-1.2 or newer.';
    }
    return null;
  }

  /// Select a model by its explicit family. Custom IDs retain the family of
  /// their saved field; never infer it from a name prefix or replace a model.
  AppSettings withAudioModel(String model, {required AudioModelFamily family, bool liveAvailable = true}) {
    final selected = model.trim();
    if (selected.isEmpty) throw ArgumentError.value(model, 'model', 'Choose a nonempty audio model.');
    final unavailable = audioModelUnavailableReason(family, selected, liveAvailable: liveAvailable);
    if (unavailable != null) throw ArgumentError.value(model, 'model', unavailable);
    if (family == AudioModelFamily.live && kRealtimeModels.contains(selected)) {
      throw ArgumentError.value(model, 'model', 'This model belongs to the realtime audio family.');
    }
    if (family == AudioModelFamily.realtime && kVoiceModels.contains(selected)) {
      throw ArgumentError.value(model, 'model', 'This model belongs to the gpt-live audio family.');
    }
    final mode = BackendMode.of(authMode, family);
    return family == AudioModelFamily.live
        ? copyWith(backendMode: mode, voiceModel: selected)
        : copyWith(backendMode: mode, realtimeModel: selected);
  }

  /// A voice choice changes only the current family's voice. It cannot switch
  /// login or model to make an incompatible voice appear to work.
  AppSettings withActiveVoice(String selected) {
    final value = selected.trim();
    if (!voiceChoices.contains(value)) {
      final family = audioModelFamily == AudioModelFamily.live ? 'gpt-live' : 'realtime';
      throw ArgumentError.value(selected, 'voice', 'This voice is not supported by $family audio models.');
    }
    return _usesLiveVoice ? copyWith(liveVoice: value) : copyWith(voice: value);
  }

  AppSettings copyWith({
    BackendMode? backendMode,
    String? apiKey,
    String? voiceModel,
    String? realtimeModel,
    String? voice,
    int? compressionThreshold,
    String? compressionModel,
    String? delegateModel,
    bool? textModelEnabled,
    String? textReasoningEffort,
    String? imageModel,
    String? imageQuality,
    String? imageSize,
    String? imageFormat,
    bool? webSearchEnabled,
    bool? useLunaPointer,
    bool? livePointerAgent,
    int? screenshotDelayMs,
    bool? autoScreenshot,
    bool? liveScreenVideo,
    LivePointerControl? livePointerControl,
    PasteKeys? pasteKeys,
    int? screenVideoKbps,
    int? screenVideoHeight,
    int? screenVideoFps,
    int? speakAfterQuietMs,
    double? screenshotScale,
    int? screenshotJpegQuality,
    int? assistantKeepAliveSeconds,
    bool? confirmBeforeBash,
    bool? runBashInTerminal,
    MicMode? micMode,
    int? imageTokenCost,
    bool? thinkingEarcon,
    String? liveVoice,
    String? workspaceDir,
    int? imageFullCount,
    int? imageScaledCount,
    int? imageScaleDivisor,
    AppTheme? theme,
    int? editApplyDelay,
    bool? cameraReplacesScreenshot,
    bool? echoCancellation,
    int? recordingRate,
    AndroidAudioRoute? androidAudioRoute,
    bool? stopWordDetection,
    List<String>? stopWords,
    bool? fallbackToDirectOnLimit,
    int? usageGuardPercent,
    double? chatPaneFraction,
    int? replyDelayMs,
    int? idleStandbySeconds,
    bool? useLatestModels,
    List<String>? knownModels,
    String? screenSize,
    String? extraInstructions,
  }) => AppSettings(
    backendMode: backendMode ?? this.backendMode,
    apiKey: apiKey ?? this.apiKey,
    voiceModel: voiceModel ?? this.voiceModel,
    realtimeModel: realtimeModel ?? this.realtimeModel,
    voice: voice ?? this.voice,
    compressionThreshold: compressionThreshold ?? this.compressionThreshold,
    compressionModel: compressionModel ?? this.compressionModel,
    delegateModel: delegateModel ?? this.delegateModel,
    textModelEnabled: textModelEnabled ?? this.textModelEnabled,
    textReasoningEffort: textReasoningEffortChoices.contains(textReasoningEffort)
        ? textReasoningEffort!
        : this.textReasoningEffort,
    imageModel: imageModel ?? this.imageModel,
    imageQuality: imageQuality ?? this.imageQuality,
    imageSize: imageSize ?? this.imageSize,
    imageFormat: imageFormat ?? this.imageFormat,
    webSearchEnabled: webSearchEnabled ?? this.webSearchEnabled,
    useLunaPointer: useLunaPointer ?? this.useLunaPointer,
    livePointerAgent: livePointerAgent ?? this.livePointerAgent,
    screenshotDelayMs: screenshotDelayMs ?? this.screenshotDelayMs,
    autoScreenshot: autoScreenshot ?? this.autoScreenshot,
    liveScreenVideo: liveScreenVideo ?? this.liveScreenVideo,
    livePointerControl: livePointerControl ?? this.livePointerControl,
    pasteKeys: pasteKeys ?? this.pasteKeys,
    screenVideoKbps: screenVideoKbps ?? this.screenVideoKbps,
    screenVideoHeight: screenVideoHeight ?? this.screenVideoHeight,
    screenVideoFps: screenVideoFps ?? this.screenVideoFps,
    speakAfterQuietMs: speakAfterQuietMs ?? this.speakAfterQuietMs,
    screenshotScale: screenshotScale ?? this.screenshotScale,
    screenshotJpegQuality: screenshotJpegQuality ?? this.screenshotJpegQuality,
    assistantKeepAliveSeconds: assistantKeepAliveSeconds ?? this.assistantKeepAliveSeconds,
    confirmBeforeBash: confirmBeforeBash ?? this.confirmBeforeBash,
    runBashInTerminal: runBashInTerminal ?? this.runBashInTerminal,
    micMode: micMode ?? this.micMode,
    imageTokenCost: imageTokenCost ?? this.imageTokenCost,
    thinkingEarcon: thinkingEarcon ?? this.thinkingEarcon,
    liveVoice: liveVoice ?? this.liveVoice,
    workspaceDir: workspaceDir ?? this.workspaceDir,
    imageFullCount: imageFullCount ?? this.imageFullCount,
    imageScaledCount: imageScaledCount ?? this.imageScaledCount,
    imageScaleDivisor: imageScaleDivisor ?? this.imageScaleDivisor,
    theme: theme ?? this.theme,
    editApplyDelay: editApplyDelay ?? this.editApplyDelay,
    cameraReplacesScreenshot: cameraReplacesScreenshot ?? this.cameraReplacesScreenshot,
    fallbackToDirectOnLimit: fallbackToDirectOnLimit ?? this.fallbackToDirectOnLimit,
    echoCancellation: echoCancellation ?? this.echoCancellation,
    recordingRate: recordingRate ?? this.recordingRate,
    androidAudioRoute: androidAudioRoute ?? this.androidAudioRoute,
    stopWordDetection: stopWordDetection ?? this.stopWordDetection,
    stopWords: stopWords ?? this.stopWords,
    usageGuardPercent: usageGuardPercent ?? this.usageGuardPercent,
    chatPaneFraction: chatPaneFraction ?? this.chatPaneFraction,
    replyDelayMs: replyDelayMs ?? this.replyDelayMs,
    idleStandbySeconds: idleStandbySeconds ?? this.idleStandbySeconds,
    useLatestModels: useLatestModels ?? this.useLatestModels,
    knownModels: knownModels ?? this.knownModels,
    screenSize: screenSize ?? this.screenSize,
    extraInstructions: extraInstructions ?? this.extraInstructions,
  );

  /// The most GPT-Live's microphone audio may use (Opus); null: WebRTC's own
  /// choice, about 32 kbit/s.
  int? get liveMicKbps => recordingRate >= 48000 ? 64 : null;

  /// Whether a change requires reconnecting the live session.
  bool sessionDiffers(AppSettings o) =>
      o.backendMode != backendMode ||
      o.webSearchEnabled != webSearchEnabled ||
      o.extraInstructions.trim() != extraInstructions.trim() ||
      o.textModelEnabled != textModelEnabled ||
      o.pointerAgentOn != pointerAgentOn ||
      // Editing a saved API key must not reconnect an active Codex session.
      (authMode == AuthMode.apiKey && o.apiKey != apiKey) ||
      o.voiceModel != voiceModel ||
      o.realtimeModel != realtimeModel ||
      o.voice != voice ||
      o.liveVoice != liveVoice ||
      (backendMode.isLive && o.liveMicKbps != liveMicKbps) ||
      (backendMode.isLive
          ? liveModelSeesVideo(voiceModel) &&
                (o.liveEagerness != liveEagerness ||
                    o.delegateModel != delegateModel ||
                    o.textReasoningEffort != textReasoningEffort ||
                    o.liveUsesApiKey != liveUsesApiKey ||
                    o.liveSeesScreenVideo != liveSeesScreenVideo ||
                    (liveSeesScreenVideo &&
                        (o.screenVideoKbps != screenVideoKbps ||
                            o.screenVideoHeight != screenVideoHeight ||
                            o.screenVideoFps != screenVideoFps ||
                            o.livePointerControl != livePointerControl)) ||
                    (liveUsesApiKey && o.apiKey != apiKey))
          : o.replyDelayMs != replyDelayMs);

  Map<String, Object?> toJson() => {
    'backendMode': backendMode.name,
    'apiKey': apiKey,
    'voiceModel': voiceModel,
    'realtimeModel': realtimeModel,
    'voice': voice,
    'compressionThreshold': compressionThreshold,
    'compressionModel': compressionModel,
    'delegateModel': delegateModel,
    'textModelEnabled': textModelEnabled,
    'textReasoningEffort': textReasoningEffort,
    'imageModel': imageModel,
    'imageQuality': imageQuality,
    'imageSize': imageSize,
    'imageFormat': imageFormat,
    'webSearchEnabled': webSearchEnabled,
    'useLunaPointer': useLunaPointer,
    'livePointerAgent': livePointerAgent,
    'screenshotDelayMs': screenshotDelayMs,
    'autoScreenshot': autoScreenshot,
    'liveScreenVideo': liveScreenVideo,
    'livePointerControl': livePointerControl.name,
    'pasteKeys': pasteKeys.name,
    'screenVideoKbps': screenVideoKbps,
    'screenVideoHeight': screenVideoHeight,
    'screenVideoFps': screenVideoFps,
    'speakAfterQuietMs': speakAfterQuietMs,
    'screenshotScale': screenshotScale,
    'screenshotJpegQuality': screenshotJpegQuality,
    'assistantKeepAliveSeconds': assistantKeepAliveSeconds,
    'confirmBeforeBash': confirmBeforeBash,
    'runBashInTerminal': runBashInTerminal,
    'micMode': micMode.name,
    'imageTokenCost': imageTokenCost,
    'thinkingEarcon': thinkingEarcon,
    'liveVoice': liveVoice,
    'workspaceDir': workspaceDir,
    'imageFullCount': imageFullCount,
    'imageScaledCount': imageScaledCount,
    'imageScaleDivisor': imageScaleDivisor,
    'theme': theme.name,
    'editApplyDelay': editApplyDelay,
    'cameraReplacesScreenshot': cameraReplacesScreenshot,
    'fallbackToDirectOnLimit': fallbackToDirectOnLimit,
    'echoCancellation': echoCancellation,
    'recordingRate': recordingRate,
    'androidAudioRoute': androidAudioRoute.name,
    'stopWordDetection': stopWordDetection,
    'stopWords': stopWords,
    'usageGuardPercent': usageGuardPercent,
    'chatPaneFraction': chatPaneFraction,
    'replyDelayMs': replyDelayMs,
    'replyDelayDefault': kDefaultReplyDelayMs,
    'idleStandbySeconds': idleStandbySeconds,
    'useLatestModels': useLatestModels,
    'knownModels': knownModels,
    'screenSize': screenSize,
    'extraInstructions': extraInstructions,
  };

  factory AppSettings.fromJson(Map<String, Object?> j) {
    const d = AppSettings();
    int i(String k, int def) => (j[k] as num?)?.toInt() ?? def;
    String s(String k, String def) {
      final v = j[k];
      return v is String && v.isNotEmpty ? v : def;
    }

    bool b(String k, bool def) => j[k] is bool ? j[k] as bool : def;
    final savedImageModel = s('imageModel', d.imageModel).trim();
    final savedImageFormat = s('imageFormat', d.imageFormat).trim().toLowerCase();
    return AppSettings(
      backendMode:
          BackendMode.values.asNameMap()[j['backendMode']] ??
          // Settings written before backend modes existed.
          (j['authMode'] == AuthMode.apiKey.name ? BackendMode.apiKey : d.backendMode),
      apiKey: j['apiKey'] as String? ?? '',
      voiceModel: s('voiceModel', d.voiceModel),
      realtimeModel: s('realtimeModel', d.realtimeModel),
      voice: s('voice', d.voice),
      compressionThreshold: i('compressionThreshold', d.compressionThreshold).clamp(1000, 1000000),
      compressionModel: s('compressionModel', d.compressionModel),
      delegateModel: s('delegateModel', d.delegateModel),
      textModelEnabled: b('textModelEnabled', d.textModelEnabled),
      textReasoningEffort: textReasoningEffortChoices.contains(j['textReasoningEffort'])
          ? j['textReasoningEffort'] as String
          : d.textReasoningEffort,
      // Move the previous default forward without replacing custom choices.
      imageModel: savedImageModel.isEmpty || savedImageModel == 'gpt-image-flare-2.1' ? d.imageModel : savedImageModel,
      imageQuality: const ['low', 'medium', 'high', 'xhigh', 'max', 'auto'].contains(j['imageQuality'])
          ? j['imageQuality'] as String
          : d.imageQuality,
      imageSize: imageSizeChoices.contains(j['imageSize']) ? j['imageSize'] as String : d.imageSize,
      imageFormat: savedImageFormat == 'jpg'
          ? 'jpeg'
          : imageFormatChoices.contains(savedImageFormat)
          ? savedImageFormat
          : d.imageFormat,
      webSearchEnabled: b('webSearchEnabled', d.webSearchEnabled),
      useLunaPointer: b('useLunaPointer', d.useLunaPointer),
      livePointerAgent: b('livePointerAgent', d.livePointerAgent),
      screenshotDelayMs: i('screenshotDelayMs', d.screenshotDelayMs).clamp(0, 10000),
      autoScreenshot: b('autoScreenshot', d.autoScreenshot),
      liveScreenVideo: b('liveScreenVideo', d.liveScreenVideo),
      livePointerControl: LivePointerControl.values.asNameMap()[j['livePointerControl']] ?? d.livePointerControl,
      pasteKeys: PasteKeys.values.asNameMap()[j['pasteKeys']] ?? d.pasteKeys,
      screenVideoKbps: i('screenVideoKbps', d.screenVideoKbps).clamp(kMinScreenVideoKbps, kMaxScreenVideoKbps),
      screenVideoHeight: kScreenVideoHeights.contains(j['screenVideoHeight'])
          ? j['screenVideoHeight'] as int
          : d.screenVideoHeight,
      screenVideoFps: i('screenVideoFps', d.screenVideoFps).clamp(kMinScreenVideoFps, kMaxScreenVideoFps),
      speakAfterQuietMs: i('speakAfterQuietMs', d.speakAfterQuietMs).clamp(0, kMaxSpeakAfterQuietMs),
      screenshotScale: switch (j['screenshotScale']) {
        final num v when v.isFinite && v <= 0 => 0.0,
        final num v when v.isFinite => v.toDouble().clamp(0.25, 1.0),
        _ => d.screenshotScale,
      },
      screenshotJpegQuality: i('screenshotJpegQuality', d.screenshotJpegQuality).clamp(kMinScreenshotJpegQuality, 100),
      assistantKeepAliveSeconds: i('assistantKeepAliveSeconds', d.assistantKeepAliveSeconds).clamp(0, 600),
      confirmBeforeBash: b('confirmBeforeBash', d.confirmBeforeBash),
      runBashInTerminal: b('runBashInTerminal', d.runBashInTerminal),
      micMode: MicMode.values.asNameMap()[j['micMode']] ?? d.micMode,
      imageTokenCost: i('imageTokenCost', d.imageTokenCost),
      thinkingEarcon: b('thinkingEarcon', d.thinkingEarcon),
      liveVoice: s('liveVoice', d.liveVoice),
      workspaceDir: j['workspaceDir'] as String? ?? '',
      imageFullCount: i('imageFullCount', d.imageFullCount).clamp(1, 50),
      imageScaledCount: i('imageScaledCount', d.imageScaledCount).clamp(0, 100),
      imageScaleDivisor: i('imageScaleDivisor', d.imageScaleDivisor).clamp(2, 10),
      theme: AppTheme.values.asNameMap()[j['theme']] ?? d.theme,
      editApplyDelay: kEditApplyDelays.contains(i('editApplyDelay', d.editApplyDelay))
          ? i('editApplyDelay', d.editApplyDelay)
          : d.editApplyDelay,
      cameraReplacesScreenshot: b('cameraReplacesScreenshot', d.cameraReplacesScreenshot),
      fallbackToDirectOnLimit: b('fallbackToDirectOnLimit', d.fallbackToDirectOnLimit),
      echoCancellation: b('echoCancellation', d.echoCancellation),
      recordingRate: kRecordingRates.contains(j['recordingRate']) ? j['recordingRate']! as int : d.recordingRate,
      androidAudioRoute: AndroidAudioRoute.values.asNameMap()[j['androidAudioRoute']] ?? d.androidAudioRoute,
      stopWordDetection: b('stopWordDetection', d.stopWordDetection),
      stopWords: j['stopWords'] is List
          ? [
              for (final w in j['stopWords'] as List)
                if (w is String && w.trim().isNotEmpty) w.trim().toLowerCase(),
            ]
          : d.stopWords,
      usageGuardPercent: i('usageGuardPercent', d.usageGuardPercent).clamp(0, 100),
      chatPaneFraction: ((j['chatPaneFraction'] as num?)?.toDouble() ?? d.chatPaneFraction).clamp(
        kChatPaneMinFraction,
        kChatPaneMaxFraction,
      ),
      replyDelayMs: j['replyDelayDefault'] == null && j['replyDelayMs'] == _oldReplyDelayMs
          ? d.replyDelayMs
          : i('replyDelayMs', d.replyDelayMs).clamp(kMinReplyDelayMs, kMaxReplyDelayMs),
      idleStandbySeconds: i('idleStandbySeconds', d.idleStandbySeconds).clamp(0, kMaxIdleStandbySeconds),
      useLatestModels: b('useLatestModels', d.useLatestModels),
      knownModels: j['knownModels'] is List ? (j['knownModels'] as List).whereType<String>().toList() : d.knownModels,
      screenSize: j['screenSize'] is String ? j['screenSize'] as String : d.screenSize,
      extraInstructions: j['extraInstructions'] is String ? j['extraInstructions'] as String : d.extraInstructions,
    );
  }
}

/// JSON-file settings persistence (file mode 0600 since it may hold a key).
class SettingsStore {
  SettingsStore(this.path);
  final String path;

  Future<AppSettings> load() async {
    final f = File(path);
    if (!await f.exists()) return const AppSettings();
    try {
      final j = jsonDecode(await f.readAsString());
      return j is Map ? AppSettings.fromJson(j.cast()) : const AppSettings();
    } catch (_) {
      return const AppSettings();
    }
  }

  int _saves = 0, _saved = 0;

  /// Saves may overlap: each has its own temporary file and the newest wins.
  Future<void> save(AppSettings s) async {
    final number = ++_saves;
    final f = File(path);
    await f.parent.create(recursive: true);
    final tmp = File('$path.$number.tmp');
    await tmp.writeAsString(const JsonEncoder.withIndent('  ').convert(s.toJson()), flush: true);
    if (Platform.isLinux || Platform.isMacOS) {
      await Process.run('chmod', ['600', tmp.path]);
    }
    if (number < _saved) {
      await tmp.delete();
      return;
    }
    _saved = number;
    tmp.renameSync(path);
  }
}

/// "stop, hold on" -> ["stop", "hold on"] (lower case, no empties).
List<String> parseStopWords(String text) => [
  for (final w in text.split(RegExp(r'[,;\n]')))
    if (w.trim().isNotEmpty) w.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' '),
];
