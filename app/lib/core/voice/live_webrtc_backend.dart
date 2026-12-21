import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../platform/audio_io.dart';
import '../audio/playback_clock.dart';
import '../audio/wav.dart';
import '../auth/auth.dart';
import '../context/context_manager.dart';
import '../media/media_context.dart' show isMediaQuestion, isScreenQuestion, mediaCaptureCommand;
import '../net/early_connection.dart';
import '../net/realtime_socket.dart';
import '../notes/pinned_note.dart';
import '../pipeline/vad.dart';
import '../prompts.dart' show kRecentConversationNote, withLiveActions;
import '../responses/reasoning.dart';
import '../responses/request_timing.dart';
import '../../tools/pointer_tools.dart' show kVideoGrid, withImageWidth, withScreenUnits;
import '../settings/settings.dart'
    show LivePointerControl, kLiveVoices, kRealtimeModels, kVoiceModels, liveModelSeesVideo;
import 'context_images.dart';
import 'context_sync.dart';
import 'delegation_executor.dart';
import 'live_api_protocol.dart';
import 'live_audio_replay.dart';
import 'live_context_delivery.dart';
import 'live_rtc_transport.dart';
import 'pinned_context.dart';
import 'spoken_actions.dart';
import 'voice_backend.dart';

const kLiveModels = kVoiceModels;

/// Full attachment analysis is retained in chat; Live gets one bounded cue.
/// Long analysis is not copied or silently truncated into the spoken context.
@visibleForTesting
String buildLiveAttachmentReplyCue(WrittenResponse result) {
  if (result.failed) {
    return 'The attachment analysis failed. The written reply explains the problem. '
        'Tell the user to try sending the attachment again. Do not claim success or start another action.';
  }
  final complete =
      'The attachment request produced this actual result: ${result.text}\n'
      'Say this result briefly, once. The complete answer is visible in the written reply. Do not start another action.';
  if (utf8.encode(complete).length <= kLiveContextMaxUtf8Bytes) return complete;
  return 'The app completed the attachment analysis. The full answer is in the written reply. '
      'The analysis details are not included in this live context. '
      'Tell the user once: “The attachment analysis is ready in the written reply.” '
      'Do not invent or summarize unseen details. Do not start another action.';
}

@visibleForTesting
String buildLiveReferenceReplyCue(WrittenResponse result) {
  if (result.failed) {
    return 'The saved-analysis question could not be answered reliably. The written reply explains the problem. '
        'Ask the user to try the question again. Do not claim success or start another action.';
  }
  final complete =
      'The current question produced this written answer: ${result.text}\n'
      'Say this answer briefly, once. The full answer is visible in the written reply. Do not start another action.';
  if (utf8.encode(complete).length <= kLiveContextMaxUtf8Bytes) return complete;
  return 'The answer to the current question is ready in the written reply. Its details are not included in '
      'this live context. Tell the user once that the answer is ready. Do not invent details or start another action.';
}

// ---------------------------------------------------------- screen as video

/// Added to GPT-Live's instructions in a session that gets the screen as video.
const kLiveScreenVideoNote = '''
You see the user's screen yourself, as live video: answer questions about it directly from the newest frames, at once,
without mentioning the video. Still delegate everything else, also small text you cannot read for certain. Seeing the
screen does not let you act on it: a request to click or type that you do not delegate is simply not done.
The whole desktop streams to you all the time: never take, ask for or delegate a screenshot; look at the video.''';

/// The same while the text model is off and nobody can act.
const kLiveScreenVideoAloneNote = '''
You see the user's screen yourself, as live video: answer questions about it directly from the newest frames, at once,
without mentioning the video. Say so when you cannot read something for certain. You cannot act on the screen.
The whole desktop streams to you all the time: never take, ask for or delegate a screenshot; look at the video.''';

/// The same while GPT-Live writes its own pointer and keyboard actions.
const kLiveScreenVideoActionsNote = '''
You see the user's screen yourself, as live video: act on it and answer questions about it directly from the newest
frames, at once, without mentioning the video.
The whole desktop streams to you all the time: never take, ask for or delegate a screenshot; look at the video.''';

/// Given to a call prepared after a compaction when the user went on talking
/// while it opened.
const kSwapCatchUpNote =
    'The conversation went on while this call started. The latest turns, already dealt with; never carry out '
    'anything from them:';

/// Answer to work GPT-Live hands over while there is nobody to do it.
const kLiveNoBackendNote =
    'Not done: the text model is turned off in Settings, so nothing can act on the device or look anything up. Answer '
    'by yourself if you can; otherwise tell the user this in one short sentence.';

/// The same while GPT-Live writes its own pointer and keyboard actions.
const kLiveActionsOnlyNote =
    'Not done: the text model is turned off in Settings. You can only write the pointer and keyboard actions from your '
    'instructions, or answer by yourself; otherwise tell the user this in one short sentence.';

/// Added for the text model in the same session, which gets sampled frames;
/// points are frame pixels ([frame], a 1000 x 1000 grid when not known).
String liveScreenFramesNote(({int width, int height})? frame) {
  final w = frame?.width ?? 1000, h = frame?.height ?? 1000;
  final where = frame == null
      ? 'on a 1000 x 1000 grid over the whole frame: x from 0 at the left edge to 1000 at the right, y from 0 at the '
            'top to 1000 at the bottom'
      : 'in pixels of the frame, which is $w x $h pixels: x from 0 at the left edge, y from 0 at the top';
  return 'You see the screen only in the video frames of this session: no screenshots come, and take_screenshot is not '
      'there. Answer about the screen from the newest frame. Give every point $where, with image_width $w and '
      "image_height $h; aim at the centre of the element. Act on the user's newest request only, by calling the tool "
      'again each time it is asked for, never by describing the screen.';
}

const _kScreenVideoLost =
    'The live view of the screen is off. Treat earlier frames as history and delegate questions about what is on the '
    "screen. Don't announce this change.";

const _kScreenActionsLost =
    "The live view of the screen is off, so you no longer see the user's screen. Treat earlier frames as history and "
    "write no more click, move, scroll or drag actions. Don't announce this change. When the user asks for one, or "
    'about the screen, ';

// ------------------------------------------------------------- call creation

class LiveCall {
  const LiveCall({required this.callId, required this.answerSdp});
  final String callId;
  final String answerSdp;
}

/// POSTs the SDP offer; returns the call id and SDP answer. `live/sessions`
/// replies with JSON, `realtime/calls` with bare SDP and a `Location`.
typedef LiveCallCreator = Future<LiveCall> Function(Uri uri, Map<String, String> headers, Map<String, Object?> body);

class LiveCallException implements Exception {
  LiveCallException(this.message, {this.status});
  final String message;
  final int? status;
  @override
  String toString() => 'gpt-live call failed${status == null ? '' : ' (HTTP $status)'}: $message';
}

Future<LiveCall> createLiveCallHttp(
  Uri uri,
  Map<String, String> headers,
  Map<String, Object?> body, {
  EarlyConnection? early,
}) async {
  final http = early?.client() ?? (HttpClient()..connectionTimeout = const Duration(seconds: 10));
  try {
    final req = await http.postUrl(uri);
    headers.forEach(req.headers.set);
    req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
    req.add(utf8.encode(jsonEncode(body)));
    final res = await req.close().timeout(const Duration(seconds: 20));
    final text = await utf8.decodeStream(res);
    if (res.statusCode != 201 && res.statusCode != 200) {
      throw LiveCallException(redactSecrets(text.length > 300 ? text.substring(0, 300) : text), status: res.statusCode);
    }
    if (text.trimLeft().startsWith('{')) {
      final reply = jsonDecode(text);
      if (reply case {'session': {'id': final String id}, 'transport': {'sdp': final String sdp}}
          when RegExp(r'^[A-Za-z0-9_-]{1,200}$').hasMatch(id) && sdp.trimLeft().startsWith('v=')) {
        return LiveCall(callId: id, answerSdp: sdp);
      }
      throw LiveCallException('unexpected reply', status: res.statusCode);
    }
    final loc = res.headers.value('location') ?? '';
    final id = loc.split('/').where((s) => s.isNotEmpty).lastOrNull;
    if (id == null || !text.trimLeft().startsWith('v=')) {
      throw LiveCallException('unexpected reply (location="$loc")', status: res.statusCode);
    }
    return LiveCall(callId: id, answerSdp: text);
  } finally {
    http.close();
  }
}

// ------------------------------------------------------------------ metrics

/// Wall-clock phases of [LiveWebRtcBackend.connect].
class LiveConnectTimings {
  Duration? offer, callCreate, sideband, sessionStarted;
  @override
  String toString() =>
      'offer=${offer?.inMilliseconds}ms call=${callCreate?.inMilliseconds}ms '
      'sideband=${sideband?.inMilliseconds}ms session.started=${sessionStarted?.inMilliseconds}ms';
}

// ------------------------------------------------------------------- backend

/// gpt-live-* over WebRTC "AVAS" (research/REALTIME_API.md §3).
///
/// * Media: a [LiveRtcTransport] (flutter_webrtc in the app) owns the mic and
///   speaker, so the pipeline must not capture or play ([ManagedAudioBackend]).
/// * Events: sideband WebSocket `wss://api.openai.com/v1/live/{call_id}`.
///   Its continuous output stream feeds [AssistantAudioDelta] (levels and
///   reply clips) during assistant turns, and the server's echo of the mic
///   feeds a local VAD ([SpeechStarted]/[SpeechStopped], ~0.3 s earlier than
///   `turn.*`) plus utterance clips via [openManagedMic].
/// * No function tools: `delegation.created` is resolved on the client by a
///   [DelegationExecutor]; registry tools are run by the pipeline (emitted as
///   [ToolCall], answered with [sendToolResult]) so confirmations and the
///   transcript UI work as usual; the result goes back with
///   `delegation.context.append` and the voice model speaks it.
/// * gpt-live 1.2 and later use the public API's `live/sessions` protocol
///   ([LiveApiSocket]) with the same login: a Responses model inside the
///   session gets the pictures, chooses click points and calls the app's
///   tools, which the same [DelegationExecutor] runs.
/// * With [sessionCredentials] (an API key) that session is opened on the
///   public API instead: replies start about 0.4 s sooner and GPT-Live sees a
///   video track, which the login silently drops. A refused key falls back to
///   the login, unless the key itself is the login ([SessionConfig.credentials]).
class LiveWebRtcBackend extends VoiceBackend
    implements
        ManagedAudioBackend,
        ReplayableAudioBackend,
        LiveContextSync,
        PinnedNoteSync,
        ContextImageSink,
        ScreenVideoBackend {
  LiveWebRtcBackend({
    required this.transportFactory,
    RealtimeConnector? sideband,
    this._createCall,
    this.delegationModelFactory,
    this.credentialsProvider,
    this.toolRunner,
    this.audioReplay,
    this.delegationObserver,
    this.callsUrl = 'https://chatgpt.com/backend-api/codex/realtime/calls?intent=quicksilver&architecture=avas',
    this.sidebandBase = 'wss://api.openai.com/v1/live',
    this.sessionsUrl = 'https://chatgpt.com/backend-api/codex/live/sessions',
    this.sessionsSidebandBase = 'wss://api.openai.com/v1/live/sessions',
    this.keySessionsUrl = 'https://api.openai.com/v1/live/sessions',
    this.sessionCredentials,
    this.sessionVoice = 'marin',
    this.sessionModel = 'gpt-6-luna',
    this.textModel = true,
    this.pointerControl = LivePointerControl.textModel,
    this.sessionStartTimeout = const Duration(seconds: 15),
    this.delegationFastModel = 'gpt-6-luna',
    this.delegationReasoningEffort = 'medium',
    this.delegationReasoningEffortProvider,
    this.recentConversation,
    this.speechEagerness = 'high',
    this.vadStopMs = 550,
    this.speakAfterQuietMs,
    this.quietReplyPlayer,
    this.swapQuiet = const Duration(milliseconds: 1500),
    this.swapPoll = const Duration(milliseconds: 250),
    this.swapAttempts = 3,
  }) : _connectSideband = sideband;

  // Do not let the generic missed-Pong watchdog retire an otherwise active
  // live call. Native event-channel loss and reply deadlines still handle loss.
  static Future<RealtimeSocket> _connectLiveSideband(Uri uri, Map<String, String> headers, EarlyConnection? early) =>
      IoRealtimeSocket.connect(uri, headers, pingInterval: null, early: early);

  final LiveRtcTransportFactory transportFactory;

  /// Null: the real ones, over connections opened ahead.
  final RealtimeConnector? _connectSideband;
  final LiveCallCreator? _createCall;

  /// Builds the Responses client for delegations (default: [ResponsesDelegationModel]).
  final DelegationModel Function(Credentials? creds)? delegationModelFactory;

  /// Fresh credentials per delegation request (token refresh); defaults to
  /// the ones from [SessionConfig].
  final Future<Credentials?> Function()? credentialsProvider;

  /// Runs tools directly instead of round-tripping through the pipeline
  /// ([ToolCall] → [sendToolResult]). Used by headless tests.
  final DelegationToolRunner? toolRunner;

  @override
  final LiveAudioReplay? audioReplay;
  final DelegationObserver? delegationObserver;
  final String callsUrl;
  final String sidebandBase;
  final String sessionsUrl;
  final String sessionsSidebandBase;
  final String keySessionsUrl;

  /// API key for GPT-Live 1.2 sessions; null keeps them on the login.
  final Future<Credentials?> Function()? sessionCredentials;

  /// Voice of a session opened with the API key, which may not use the
  /// [kLiveVoices] of the login.
  final String sessionVoice;

  /// The user's text model: sees the screenshots and calls the tools inside a
  /// GPT-Live 1.2 session.
  final String sessionModel;

  /// False: the user turned the text model off. GPT-Live has no tools of its
  /// own, so it can then only talk.
  final bool textModel;

  /// Whether GPT-Live clicks and types by itself in a session that shows it
  /// the screen: it writes the action into its reply ([SpokenActionParser]).
  final LivePointerControl pointerControl;

  /// The text model gets no pointer and keyboard tools in [s].
  /// The call streams the screen: the model inside it sees the frames, so it
  /// gets no screenshots.
  static bool _seesVideo(_LiveSession? s) => s != null && s.screen != null && !s.screenLost;

  bool _handsOff(_LiveSession s) => s.writesActions && pointerControl == LivePointerControl.liveOnly;

  /// A key the server refused, so a reconnect does not ask again at once.
  static ({String key, DateTime until})? _refusedKey;
  final Duration sessionStartTimeout;
  final String delegationFastModel;

  /// How readily GPT-Live 1.2 starts to reply in a pause: low, medium (the
  /// server's default) or high. Fixed for the length of a session.
  final String speechEagerness;

  /// Speed options this account or server turned down; not sent again.
  final _refusedOptions = <String>{};

  /// Thinking for text delegations. Pointer control has its own none effort.
  final String? delegationReasoningEffort;
  final String? Function()? delegationReasoningEffortProvider;

  /// What was said and done since the summary. Without it the text model
  /// cannot answer "what did I just tell you" or do "that" again.
  final String Function()? recentConversation;
  final int vadStopMs;

  /// The model may answer while the user still talks (full duplex): its
  /// text shows at once, but its voice waits until the user has been quiet
  /// this long (ms; 0 or null: speak at once). Needs [quietReplyPlayer].
  final int Function()? speakAfterQuietMs;

  /// Plays a held reply later through the system output: the WebRTC track
  /// only plays in real time. Null: replies always play at once.
  final Future<PcmPlayer> Function()? quietReplyPlayer;

  /// Compaction swap ([applySummary]): how long the call must have been idle,
  /// how often to check, and how many prepared sessions may be discarded
  /// because the conversation moved on before giving up.
  final Duration swapQuiet;
  final Duration swapPoll;
  final int swapAttempts;

  final _events = StreamController<BackendEvent>.broadcast();
  final _delegations = StreamController<DelegationReport>.broadcast();
  _LiveSession? _session;
  // Includes prepared and retiring calls until their native capture closes.
  final _sessions = <_LiveSession>{};
  LiveRtcTransport? get _rtc => _session?.rtc;
  SessionConfig? _config;
  String? _summary;
  String? _pinnedNote;
  DelegationExecutor? _executor;
  DelegationModel? _delegationModel;
  bool _closed = false;
  String? callId;
  final timings = LiveConnectTimings();

  // ---- audio timeline (session ms → output stream)
  int? _firstOutMs;
  final _out = _PcmTimeline(maxMs: 30000);
  int _outEndMs = 0;

  // ---- assistant turn state
  bool _assistantOpen = false;
  int _assistantStartMs = 0;
  int _emittedUntilMs = 0;
  int? _assistantCloseAtMs;
  String _assistantClosingText = '';
  Timer? _closeTimer;
  bool _speakerMuted = false;
  bool _interrupted = false;
  // Pipeline is deciding whether an interruption was just "stop": a new
  // assistant turn stays muted meanwhile.
  bool _replyHeld = false;
  // After "stop": the model's reply to it stays muted and hidden, and
  // delegations it starts are declined.
  DateTime? _dropUntil;
  String? _dropKey;
  bool _dropTurn = false;

  // ---- user speech state
  late final EnergyVad _vad = EnergyVad(stopMs: vadStopMs);
  // What the local VAD hears now (the server-side user turn can close while
  // the user still talks), and when the voice last ended.
  bool _voiceActive = false;
  DateTime? _voiceEndedAt;
  // Reply audio held while the user talks; played once they are quiet.
  _QuietReply? _heldReply;
  Timer? _quietTimer;
  bool _userSpeaking = false;
  // Client key of the user turn the pipeline is filling. It stays open across
  // VAD pauses until the server finishes the turn or the assistant takes the
  // floor, so one spoken turn is one message.
  String? _openUserKey;
  int _userSeq = 0;
  // Server user turn id → client key; transcripts can complete after the
  // assistant started answering.
  final Map<String, String> _keyByTurn = {};
  String? _transcriptKey;
  final Set<_ManagedMic> _mics = {};
  bool _inputEnabled = true;
  bool _captureSuspended = false;

  // ---- images (for delegation) and pending tool calls
  DelegationImage? _latestImage;

  /// Camera frame / media image per slot, for delegations.
  final Map<String, DelegationImage> _contextImages = {};

  // Explicit composer attachments belong to the next typed dispatch. Keep
  // their identity separate from camera/media/screen context and consume once.
  final Map<String, DelegationImage> _pendingAttachmentImages = {};

  @override
  void setContextImage(String slot, DelegationImage? image) {
    if (image == null) {
      _contextImages.remove(slot);
      _pendingAttachmentImages.remove(slot);
    } else {
      _contextImages[slot] = image;
      if (slot.startsWith('attachment:')) _pendingAttachmentImages[slot] = image;
      _offerPictures();
    }
  }

  DateTime? _picturesOfferedAt;
  DateTime? _userSpokeAt;

  /// Gives the model inside an API session the newest pictures it has not
  /// seen. Each one costs tokens in every later request, so between spoken
  /// requests at most one batch per [_pictureInterval] is sent.
  static const _pictureInterval = Duration(seconds: 10);
  static const _pictureMaxAge = Duration(minutes: 1);

  void _offerPictures({bool speaking = false}) {
    final api = _session?.api;
    if (api == null || !textModel || _closed || _discardRetiredReplies) return;
    // A running delegation gets its own fresh pictures with the tool results.
    if (api.delegating) return;
    final now = DateTime.now();
    final last = _picturesOfferedAt;
    // The capture of a short request can arrive just after its last word.
    final spoke = _userSpokeAt;
    final requested = _userSpeaking || (spoke != null && now.difference(spoke) < const Duration(seconds: 3));
    if (!speaking && !requested && last != null && now.difference(last) < _pictureInterval) return;
    bool fresh(DelegationImage i) => i.persistent || now.difference(i.capturedAt) <= _pictureMaxAge;
    var sent = false;
    void offer(DelegationImage image, String text) {
      if (!fresh(image) || api.hasSeen(image)) return;
      api.offerPicture(image, text);
      sent = true;
    }

    for (final MapEntry(:key, :value) in _contextImages.entries) {
      // Composer attachments go with their typed request, not the next spoken one.
      if (!key.startsWith('attachment:')) offer(value, 'Newest $key picture. Not the screen.');
    }
    final shot = _latestImage;
    // A call that streams the screen shows it to this model as video.
    if (shot != null && !_seesVideo(_session)) offer(shot, 'Current screen.');
    if (sent) _picturesOfferedAt = now;
  }

  final Map<String, Completer<String>> _pendingTools = {};
  int _toolSeq = 0;

  // ---- delegation tracking (for spoken-latency metrics)
  final Map<String, (DelegationReport, Stopwatch)> _awaitingSpeech = {};

  late final _ManagedPlayer _player = _ManagedPlayer(this);

  // ---- compaction swap (applySummary)
  _LiveContextApply? _pendingApply;
  String _appliedWrittenContext = '';
  bool Function()? _appliedWrittenCurrent;
  Object? _appliedContextOwner;

  @visibleForTesting
  Duration typedContextPrepareTimeout = const Duration(seconds: 20);
  Completer<ContextApplyResult>? _applyDone;
  _LiveSession? _preparing;
  bool _swapping = false;
  Timer? _applyTimer;
  int _activity = 0;
  DateTime _lastActivity = DateTime.now();

  @override
  Stream<BackendEvent> get events => _events.stream;

  /// Completed delegations with timings (`spoken` filled when the assistant
  /// starts talking after the result was appended).
  Stream<DelegationReport> get delegations => _delegations.stream;

  @override
  bool get hasServerVad => true;

  @override
  ContextAccounting get contextAccounting => ContextAccounting.textEstimate;

  @override
  bool get seesScreenVideo => !_closed && _seesVideo(_session);

  @override
  bool get sendsScreenVideo {
    final s = _session;
    return s != null && !_closed && !s.closed && s.screenShared;
  }

  /// An assistant turn is open, a tool or delegation (or typed action) runs,
  /// or the model was just handed a result it has not voiced yet.
  @override
  bool get busy =>
      _assistantOpen ||
      _pendingTools.isNotEmpty ||
      _runningActions > 0 ||
      _settleTimers > 0 ||
      _pendingReply != null ||
      _pendingApply?.owner != null ||
      !(_session?.contextDelivery?.isIdle ?? true);

  /// Delegations / typed actions still executing (not yet appended).
  int _runningActions = 0;
  // Stop retires results still waiting on a tool/model, even when the live
  // session is kept for a subsequent question. Session identity alone is not
  // sufficient: a cancelled executor returns a failure report asynchronously.
  int _actionGeneration = 0;

  /// Results handed to the model whose spoken answer has not started yet.
  int _settleTimers = 0;
  int _assistantTurns = 0;
  _LivePendingReply? _pendingReply;
  bool _requiresFreshReplyContext = false;
  bool _discardRetiredReplies = false;
  bool _voiceRecoveryNoticeSent = false;
  bool _nativeCaptureReleaseFailed = false;
  bool _nativeCaptureFailureReported = false;

  @override
  bool get voiceInputNeedsReconnect => _discardRetiredReplies;
  int _typedInputGeneration = 0;

  /// Maximum silence before an accepted outcome is confirmed. Real response
  /// output extends the deadline, allowing long useful answers to finish.
  @visibleForTesting
  Duration responseWaitTimeout = const Duration(seconds: 60);

  @visibleForTesting
  Duration responseCompletionTimeout = const Duration(minutes: 5);

  /// See [DelegationExecutor.lookAfterInput].
  @visibleForTesting
  Duration lookAfterInput = const Duration(seconds: 1);

  /// How long after a delegation / typed-action result was appended the
  /// model may stay silent before the turn counts as finished
  /// ([ResponseDone]), so the status line does not stay on "Thinking…" when
  /// the model voices nothing (e.g. after a fast-path action).
  Duration settleAfterResult = const Duration(seconds: 5);

  void _settleLater() {
    final turns = _assistantTurns;
    final session = _session;
    final generation = _actionGeneration;
    final typedGeneration = _typedInputGeneration;
    _settleTimers++;
    Timer(settleAfterResult, () {
      _settleTimers--;
      if (_closed ||
          !identical(_session, session) ||
          generation != _actionGeneration ||
          typedGeneration != _typedInputGeneration ||
          _assistantOpen ||
          _assistantTurns != turns) {
        return;
      }
      if (_pendingReply != null) {
        debugPrint('gpt-live: accepted request is still awaiting a confirmed reply');
        return;
      }
      debugPrint('gpt-live: result not voiced within ${settleAfterResult.inSeconds}s; turn settled');
      _emit(const ResponseDone());
    });
  }

  /// Until when GPT-Live's remark about a silently finished click or typing
  /// is swallowed. Anything new from the user ends it at once.
  DateTime? _quietUntil;

  bool get _staySilent {
    final until = _quietUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  // ---- "Got it…" before a click
  // The spoken request is a click or typing that has not run yet. GPT-Live's
  // remark before it is hidden, unless it turns out to be a question.
  bool _controlAsked = false;
  int _controlTurn = 0;
  bool _ackHeld = false;
  final _ackText = StringBuffer();
  Timer? _ackTimer;

  /// How long an "Okay…" may wait for its click before it is heard after all.
  static const ackHold = Duration(milliseconds: 1500);

  static final _ackStart = RegExp(
    r"^(?:i|i['’]ll|i['’]m|i (?:will|am)|let|let me|let['’]s|got|got it|okay|ok|sure|on it|all ?right|will do|right|"
    r"right away|done|one (?:moment|second|sec)|just|no problem|absolutely|of course|yes|yep|yeah|certainly|great|"
    r'clicking|tapping|pressing|typing|entering|scrolling|pasting|selecting|moving|saving|opening)(?=$|[\s,.!…])'
    r"(?!\s+(?:can['’]?t|cannot|can|don['’]?t|didn['’]?t|couldn['’]?t|see|need|not))",
    caseSensitive: false,
  );

  void _noteControlRequest() {
    final api = _session?.api;
    if (api == null || _controlAsked || api.userTurn == _controlTurn) return;
    if (!(_executor?.isControlRequest(api.userText) ??
        (_writesActions && DelegationExecutor.asksForControl(api.userText)))) {
      return;
    }
    _controlTurn = api.userTurn;
    _controlAsked = true;
    // Speech is heard slightly before its transcript arrives.
    if (!_assistantOpen) _mute();
  }

  void _onAckText(String text) {
    _ackText.write(text);
    final said = _ackText.toString().trim();
    if (said.isNotEmpty && !_ackStart.hasMatch(said)) _releaseAck();
  }

  /// No click came of it: the user hears and reads it like any reply.
  void _releaseAck() {
    _controlAsked = false;
    if (!_ackHeld) return;
    _clearAck(emit: true);
    if (_spoken.busy) {
      _tagMuted = true;
      return;
    }
    if (_assistantOpen && _speakerMuted && !_interrupted && !_dropTurn && !_replyHeld) {
      _speakerMuted = false;
      _speaker(true, 'not a remark before a click');
    }
  }

  void _clearAck({bool emit = false}) {
    _ackTimer?.cancel();
    final text = _ackText.toString();
    _ackText.clear();
    _ackHeld = false;
    if (emit && text.isNotEmpty && !_dropTurn) _showText(text);
  }

  void _dropAck() {
    if (!_ackHeld) return;
    _clearAck();
    _dropTurn = true;
    _interrupted = true;
    _mute();
  }

  /// The click ran: what GPT-Live says from here on is its outcome.
  void _controlFinished({required bool silent}) {
    if (!_controlAsked) return;
    _controlAsked = false;
    if (silent) return;
    if (_assistantOpen && _dropTurn) {
      _session?.api?.endAssistantTurn();
      _finishAssistant();
    }
    if (!_assistantOpen && _speakerMuted && !_replyHeld && !_dropping) {
      _speakerMuted = false;
      _speaker(true, 'click finished');
    }
  }

  /// The user sees a click or typed text happen: no speech, no "Thinking…".
  void _settleSilently() {
    if (!_assistantOpen) _emit(const ResponseDone());
  }

  // ---- actions GPT-Live writes into its reply
  final _spoken = SpokenActionParser();
  Timer? _spokenTimer;

  /// Actions of the reply in progress; null until it contains one.
  _SpokenRun? _spokenRun;

  /// The speaker is off because an action is being written.
  bool _tagMuted = false;

  /// The reply as GPT-Live wrote it, commands included, and how much of it
  /// the chat has. Once a command runs, the chat shows the raw text, so the
  /// user can read the command that was carried out.
  final _rawReply = StringBuffer();
  int _shownLen = 0;
  bool _showCommands = false;

  /// Done since the user last spoke. GPT-Live may repeat one when it remarks
  /// on it ([_spokenEcho]).
  final _spokenDone = <String>{};
  bool _spokenEcho = false;

  /// Since the user last spoke: an action failed, or the text model got work.
  bool _spokenFailed = false;
  bool _handedOver = false;

  /// The request, when it was typed.
  String? _typedRequest;

  bool get _writesActions => _session?.writesActions ?? false;
  String get _userRequest => _typedRequest ?? _session?.api?.userText ?? '';

  static final _wantsWords = RegExp(
    r'\?|\b(?:tell|what|which|why|how|who|where|say|explain|describe|summari[sz]e)\b',
    caseSensitive: false,
  );
  static final _moreSteps = RegExp(r'\b(?:and|then|after|before|until|when)\b', caseSensitive: false);

  void _newRequest({String? typed}) {
    _typedRequest = typed;
    _spokenDone.clear();
    _spokenEcho = _spokenFailed = _handedOver = false;
  }

  void _resetSpoken() {
    _spokenTimer?.cancel();
    _spoken
      ..finish()
      ..takeActions();
    _spokenRun = null;
    _tagMuted = false;
    _rawReply.clear();
    _shownLen = 0;
    _showCommands = false;
  }

  /// Puts [text] of the reply in the chat.
  void _showText(String text) {
    if (text.isEmpty) return;
    _shownLen += text.length;
    _emit(AssistantTranscriptDelta(text));
  }

  /// Puts the raw reply not yet in the chat there, commands included.
  void _showRaw() {
    final all = _rawReply.toString();
    if (all.length <= _shownLen) return;
    _emit(AssistantTranscriptDelta(all.substring(_shownLen)));
    _shownLen = all.length;
  }

  /// Takes the actions out of a piece of the reply; returns its other text.
  String _readSpoken(String piece) {
    final text = _spoken.add(piece);
    _takeSpoken();
    if (_tagMuted && text.trim().isNotEmpty && !_spoken.busy) {
      _tagMuted = false;
      if (_assistantOpen && _speakerMuted && !_interrupted && !_dropTurn && !_replyHeld && !_ackHeld) {
        _speakerMuted = false;
        _speaker(true, 'not an action');
      }
    }
    return text;
  }

  void _takeSpoken() {
    _spokenTimer?.cancel();
    final patience = _spoken.patience;
    if (patience != null) {
      _spokenTimer = Timer(patience, () {
        _spoken.settle();
        _takeSpoken();
      });
    }
    final session = _session;
    if (session == null) return;
    if (_spoken.acted && _spokenRun == null) {
      _spokenRun = _SpokenRun(session, _actionGeneration);
      // Held words reach the chat with the raw text that follows.
      _clearAck();
      _showCommands = !_dropping && !_discardRetiredReplies;
      _controlAsked = true;
      // The user sees it happen, so nothing of this reply is heard.
      if (!_wantsWords.hasMatch(_userRequest)) {
        _dropTurn = true;
        _interrupted = true;
      }
    }
    if ((_spoken.busy || _spoken.acted) && !_tagMuted) {
      _tagMuted = true;
      if (!_speakerMuted) _mute();
    }
    if (_showCommands) _showRaw();
    final run = _spokenRun;
    if (run == null) return;
    for (final action in _spoken.takeActions()) {
      _startSpoken(run, action);
    }
  }

  /// The reply is complete: returns [text] without its actions.
  String _endSpoken(String text) {
    _spokenTimer?.cancel();
    final acted = _spoken.acted;
    _spoken.finish();
    _takeSpoken();
    final run = _spokenRun;
    if (acted && run != null && run.seen == 0) {
      run.error = 'the position could not be read';
      _spokenFinished(run);
    }
    if (!acted && run == null) return text;
    final reader = SpokenActionParser();
    return '${reader.add(text)}${reader.finish()}'.trim();
  }

  void _startSpoken(_SpokenRun run, SpokenAction action) {
    run.seen++;
    final ms = DateTime.now().millisecondsSinceEpoch;
    String? skip;
    if (_dropping || _discardRetiredReplies) {
      skip = 'stopped';
    } else if (_spokenFailed) {
      skip = 'one before it failed';
    } else if (_spokenEcho && _spokenDone.contains('$action')) {
      skip = 'done already';
    } else if (_handedOver && DelegationExecutor.asksForControl(_userRequest)) {
      skip = 'the text model does it';
    }
    debugPrint('gpt-live action ${action.tool}${skip == null ? '' : ' left out ($skip)'} t=$ms');
    if (skip != null) return;
    _noteActivity();
    final spoke = _userSpokeAt;
    final took = _typedRequest != null || spoke == null ? null : DateTime.now().difference(spoke);
    run.open++;
    _runningActions++;
    run.chain = run.chain.then((_) async {
      try {
        // Clicks on several points come a second apart, moves faster.
        final last = run.lastStart;
        if (action.gap > Duration.zero && last != null) {
          final wait = last.add(action.gap).difference(DateTime.now());
          if (wait > Duration.zero) await Future<void>.delayed(wait);
        }
        if (_current(run) && run.error == null) {
          run.lastStart = DateTime.now();
          run.error = await _performSpoken(run, action, took);
          if (run.error == null) _spokenDone.add('$action');
        }
      } catch (e) {
        run.error = '$e';
      } finally {
        run.open--;
        _runningActions--;
      }
      if (_current(run) && run.open == 0) _spokenFinished(run);
    });
  }

  bool _current(_SpokenRun run) =>
      !_closed && !run.session.closed && identical(_session, run.session) && run.generation == _actionGeneration;

  /// Runs [action] as a tool call of the voice model; returns what went wrong.
  Future<String?> _performSpoken(_SpokenRun run, SpokenAction action, Duration? took) async {
    if (action.args.containsKey('image_width') && !run.session.screenShared) {
      return 'the live view of the screen is off';
    }
    final id = 'live_${++_toolSeq}';
    final args = jsonEncode(action.args);
    final String result;
    final runner = toolRunner;
    if (runner != null) {
      result = await runner(id, action.tool, args);
    } else {
      final done = _pendingTools[id] = Completer<String>();
      _emit(
        ToolCall(
          id,
          action.tool,
          args,
          request: took == null
              ? null
              : RequestTiming(model: run.session.model, purpose: RequestTiming.chose, total: took),
        ),
      );
      result = await done.future.timeout(
        const Duration(minutes: 6),
        onTimeout: () {
          _pendingTools.remove(id);
          return '{"ok":false,"error":"tool timed out"}';
        },
      );
    }
    Object? reply;
    try {
      reply = jsonDecode(result);
    } catch (_) {}
    if (reply is! Map || (reply['ok'] != false && reply['error'] == null)) return null;
    return '${reply['error'] ?? 'it did not work'}';
  }

  void _spokenFinished(_SpokenRun run) {
    final error = run.error;
    if (error == null) {
      final silent = !_wantsWords.hasMatch(_userRequest) && !_userSpeaking;
      _controlFinished(silent: true);
      if (silent) _quietUntil = DateTime.now().add(const Duration(seconds: 4));
      _settleSilently();
      return;
    }
    if (_spokenFailed) return;
    _spokenFailed = true;
    _quietUntil = null;
    debugPrint('gpt-live action failed');
    // What it says next is about the failure and must be heard.
    _controlAsked = true;
    _controlFinished(silent: false);
    _appendContext(
      'The pointer or keyboard action was not done: ${error.length > 300 ? error.substring(0, 300) : error}. '
      'Tell the user in one short sentence. Do not try again.',
      purpose: LiveTextPurpose.actionResult,
    );
  }

  String get transportDescription => _rtc?.description ?? '-';

  /// Delegations received but not yet reported on [delegations].
  int get pendingDelegations => _pendingDelegations;
  int _pendingDelegations = 0;

  void _emit(BackendEvent e) {
    if (!_events.isClosed) _events.add(e);
  }

  // ------------------------------------------------------------- connect

  @override
  Future<void> connect(SessionConfig config) async {
    final creds = config.credentials;
    if (creds == null) {
      throw StateError('gpt-live needs a ChatGPT (Codex) login (run `codex login`) or an API key');
    }
    if (creds.mode == AuthMode.apiKey && !liveModelSeesVideo(config.model)) {
      throw StateError('"${config.model}" needs the Codex login. With an API key, use gpt-live-1.2 or newer.');
    }
    _config = config;
    final prior = config.priorContext?.trim();
    _summary = prior == null || prior.isEmpty ? null : prior;
    _pinnedNote = config.pinnedNote;
    final total = Stopwatch()..start();
    final s = await _openSession(
      config,
      composeInstructions(config.instructions, _summary, config.recentContext, note: _pinnedNote),
      activate: true,
      timed: true,
    );
    timings.sessionStarted = total.elapsed;
    s.rtc.setMicEnabled(_inputEnabled);
    debugPrint(
      'gpt-live connected: ${s.model} voice=${s.voice} call=${s.callId} $timings '
      'eagerness=${s.eagerness ?? '-'} login=${s.byKey ? 'api-key' : 'chatgpt'} '
      'screen-video=${s.screen != null} via ${s.rtc.description}',
    );

    if (!textModel) return;
    final api = liveModelSeesVideo(config.model);
    final dm =
        delegationModelFactory?.call(creds) ?? ResponsesDelegationModel(credentialsProvider ?? () async => creds);
    _delegationModel = dm;
    if (dm is ResponsesDelegationModel) unawaited(dm.warmUp());
    _executor = DelegationExecutor(
      model: dm,
      tools: _handsOff(s) ? _withoutPointer(config.tools) : config.tools,
      runTool: toolRunner ?? _runToolViaPipeline,
      observer: delegationObserver,
      latestScreenshot: () => _latestImage,
      contextImages: () => _contextImages.values.toList(),
      contextNote: _delegationNote,
      environment: () => config.environment,
      pinnedNote: () => _pinnedNote,
      fastModel: api ? sessionModel : delegationFastModel,
      reasoningEffort: delegationReasoningEffort,
      reasoningEffortProvider: delegationReasoningEffortProvider,
      speculativeCapture: !config.phone,
      directControl: api,
      heard: () => _session?.api?.heard,
      lookAfterInput: lookAfterInput,
      sessionSeesVideo: () => _seesVideo(_session),
    );
    _offerPictures();
  }

  /// The tools of the text model inside the session. It searches the web on
  /// the server (6 s in a live test; 20 s as a function that asks another
  /// model), unless the account refused that.
  List<Map<String, Object?>> _sessionTools(SessionConfig config, _LiveSession s) => [
    for (final t in _handsOff(s) ? _withoutPointer(config.tools) : config.tools)
      if (t.name == _searchTool && !_refusedOptions.contains(_searchTool))
        {'type': _searchTool}
      else if (t.name != 'take_screenshot' || !_seesVideo(s))
        (_seesVideo(s)
                ? withScreenUnits(
                    t,
                    width: s.screen?.screenFrameSize?.width ?? kVideoGrid,
                    height: s.screen?.screenFrameSize?.height ?? kVideoGrid,
                  )
                : s.screen != null
                ? withImageWidth(t)
                : t)
            .toJson(),
  ];

  static List<ToolSpec> _withoutPointer(List<ToolSpec> tools) => [
    for (final t in tools)
      if (!kPointerKeyboardTools.contains(t.name)) t,
  ];

  /// The service checks the tools only after the call has started, and keeps
  /// the call: give it the function instead.
  bool _hostedSearchRefused(Map<String, Object?> error) {
    final s = _session, config = _config;
    if (s?.api == null || config == null || _refusedOptions.contains(_searchTool)) return false;
    if (error['code'] != 'responses_validation_failed' || !'${error['message']}'.contains(_searchTool)) return false;
    _refusedOptions.add(_searchTool);
    debugPrint('gpt-live: no web search on the server; using the app tool');
    _sendSessionTools(config, s!);
    return true;
  }

  void _sendSessionTools(SessionConfig config, _LiveSession s) {
    s.api?.send(
      jsonEncode({
        'type': 'session.update',
        'event_id': 'woi_tools',
        'session': {
          'delegation': {
            'type': 'responses',
            'responses': {'tools': _sessionTools(config, s)},
          },
        },
      }),
    );
  }

  /// gpt-live instructions are immutable: the note reaches the voice model
  /// at startup and on every compaction swap, and every delegation gets the
  /// current note in its input.
  @override
  void setPinnedNote(String? markdown) => _pinnedNote = markdown;

  /// Startup instructions: the session's instructions are immutable and
  /// `session.initial_items` does not exist (§3.2), so earlier context goes
  /// here as text.
  static String composeInstructions(String base, String? summary, String? recent, {String? note}) {
    final b = StringBuffer(note == null ? base : withPinnedNote(base, note));
    if (summary != null && summary.trim().isNotEmpty) {
      b.write('\n\nEarlier in this conversation (summary):\n${summary.trim()}');
    }
    if (recent != null && recent.trim().isNotEmpty) {
      b.write('\n\nMost recent turns, verbatim (continue from here; do not greet again):\n${recent.trim()}');
    }
    return b.toString();
  }

  void _onSessionEvent(_LiveSession session, String raw, {required bool rtcControl}) {
    if (_closed || session.closed || session.connectionLost) return;
    final Map<String, Object?> event;
    try {
      event = (jsonDecode(raw) as Map).cast<String, Object?>();
    } catch (_) {
      return;
    }
    // Either bootstrap notification can establish startup. Native controls
    // still wait for their own channel before this call accepts input.
    if (event['type'] == 'session.started' && !session.started.isCompleted) {
      final level = _map(event['session'])[_eagernessOption];
      if (level is String) session.eagerness = level;
      session.started.complete();
    }
    if (session.usesApi) {
      // The sideband carries every event; the data channel only repeats them.
      if (rtcControl) return;
    } else if (session.controlSource != null) {
      final media = event['type'] == 'session.input_audio.append' || event['type'] == 'session.output_audio.delta';
      // Never merge uncorrelated receipts or duplicate transcripts across
      // transports. This choice is fixed for the whole native session.
      if (rtcControl == media) return;
    }
    if (!identical(_session, session)) {
      // A prepared call only confirms the context it is given before the swap.
      session.contextDelivery?.handleEvent(event);
      return;
    }
    try {
      _onSideband(event);
    } catch (error, stack) {
      debugPrint('live event handler: $error\n$stack');
    }
  }

  void _sessionConnectionLost(_LiveSession session, int? code, String? reason, {bool controlFailure = false}) {
    if (session.closed || session.connectionLost) return;
    session.connectionLost = true;
    // Resolve startup without an unobserved error before its await is attached;
    // _openSession checks the lost/closed state before accepting this call.
    if (!session.started.isCompleted) session.started.complete();
    if (!_closed && identical(_session, session)) {
      _onConnectionLost(code, reason, controlFailure: controlFailure);
    }
    unawaited(session.close());
  }

  static const _eagernessOption = 'speech_eagerness';
  static const _tierOption = 'service_tier';

  static const _searchTool = 'web_search';

  /// Whether a rejected call is worth one more try without the options that
  /// only make replies faster: the one the error names, else all of them.
  bool _refuseOptions(LiveCallException e) {
    if (e.status != 400 && e.status != 403 && e.status != 422) return false;
    final left = {_eagernessOption, _tierOption, _searchTool}.difference(_refusedOptions);
    if (left.isEmpty) return false;
    final named = left.where(e.message.contains);
    _refusedOptions.addAll(named.isEmpty ? left : named.toList());
    return true;
  }

  /// No option can help: the key itself is not accepted or has no credit.
  static bool _refusesKey(_LiveSession s, LiveCallException e) =>
      s.byKey && const {401, 402, 403, 404, 429}.contains(e.status);

  /// Streams the screen to the live call [s]. Only the call the user hears
  /// gets it; closing the call ends the capture.
  void _shareScreen(_LiveSession s) {
    final screen = s.screen;
    if (screen == null) return;
    unawaited(() async {
      final on = await screen.shareScreen(true);
      s.screenShared = on && s.screen != null;
      // The model inside sees no video now: it gets screenshots again.
      final lost = !on && s.screen != null && !s.screenLost;
      if (lost) s.screenLost = true;
      await s.started.future;
      final config = _config;
      if (lost && config != null && textModel && !s.closed) _sendSessionTools(config, s);
      if (!on && s.screen != null && !_closed && !s.closed && identical(_session, s)) {
        _appendContext(
          !s.writesActions
              ? _kScreenVideoLost
              : textModel && pointerControl == LivePointerControl.both
              ? '${_kScreenActionsLost}delegate it.'
              : '${_kScreenActionsLost}say in one short sentence that you cannot see the screen now.',
          channel: 'developer',
        );
      }
    }());
  }

  /// Creates a call (offer → call → answer → sideband → session.started).
  /// With [activate] its events drive the backend at once; otherwise the
  /// session is prepared muted and only [_swapTo] makes it live.
  Future<_LiveSession> _openSession(
    SessionConfig config,
    String instructions, {
    required bool activate,
    bool timed = false,
  }) async {
    final creds = config.credentials!;
    // The user signed in with a key: there is no ChatGPT login to fall back to.
    final keyOnly = creds.mode == AuthMode.apiKey;
    final model = config.model.trim();
    final voice = config.voice.trim();
    if (model.isEmpty) {
      throw StateError('Choose a nonempty gpt-live audio model in Settings.');
    }
    if (kRealtimeModels.contains(model) || model.startsWith('gpt-realtime-')) {
      throw StateError('"$model" is a realtime audio model. Select its realtime option in Settings.');
    }
    if (!keyOnly && !kLiveVoices.contains(voice)) {
      throw StateError('gpt-live does not support the voice "$voice". Choose a supported live voice in Settings.');
    }
    // Forward explicit custom model IDs. The provider can reject them visibly;
    // silently using another model would misrepresent the user's selection.
    final usesApi = liveModelSeesVideo(model);
    var headers = creds.headers(live: !usesApi);
    if (_closed) throw StateError('Live backend is closed');
    final s = _LiveSession(transportFactory(), model, voice, usesApi: usesApi);
    _sessions.add(s);
    s.onClosed = () => _sessions.remove(s);
    if (activate) {
      _session = s;
      // Muted / push-to-talk: no mic audio leaves while connecting either.
      s.rtc.setMicEnabled(_inputEnabled);
    } else {
      _preparing = s;
      s.rtc
        ..setMicEnabled(false)
        ..setSpeakerEnabled(false);
    }
    var callUri = Uri.parse(usesApi ? sessionsUrl : callsUrl);
    if (usesApi && (keyOnly || sessionCredentials != null)) {
      final key = keyOnly ? creds : await sessionCredentials!();
      final refused = _refusedKey;
      final skip =
          !keyOnly && refused != null && refused.key == key?.bearerToken && DateTime.now().isBefore(refused.until);
      if (key != null && !skip) {
        s.byKey = true;
        s.voice = sessionVoice;
        callUri = Uri.parse(keySessionsUrl);
        headers = key.headers();
      }
    }
    final createCall = _createCall, connectSideband = _connectSideband;
    // Both hosts are reached while the offer is being made: about 0.2 s each
    // that the first words after a wake do not have to wait.
    var callLine = createCall == null ? EarlyConnection(callUri) : null;
    final sideLine = connectSideband == null
        ? EarlyConnection(Uri.parse(usesApi ? sessionsSidebandBase : sidebandBase))
        : null;
    Future<LiveCall> create(Map<String, Object?> body) => createCall != null
        ? createCall(callUri, headers, body)
        : createLiveCallHttp(callUri, headers, body, early: callLine);
    try {
      final rtcEvents = s.controlSource;
      if (rtcEvents != null) {
        // Subscribe before createOffer: the native channel can open and emit
        // its bootstrap event while the sideband handshake is in flight.
        s.controlSub = rtcEvents.controlEvents.listen(
          (raw) => _onSessionEvent(s, raw, rtcControl: true),
          onDone: () => _sessionConnectionLost(s, null, 'live event channel closed', controlFailure: true),
          onError: (Object _) => _sessionConnectionLost(s, null, 'live event channel error', controlFailure: true),
        );
      }
      // A held recording can outlive a network reconnect or context swap.
      // Apply capture ownership before the new transport opens any device.
      await s.rtc.setCaptureSuspended(_captureSuspended);
      var sw = Stopwatch()..start();
      final offer = await s.rtc.createOffer();
      if (_closed || s.closed || s.connectionLost) throw LiveCallException('live session closed while preparing offer');
      if (timed) timings.offer = sw.elapsed;
      final rtc = s.rtc;
      if (s.byKey && rtc is LiveRtcScreenVideo && (rtc as LiveRtcScreenVideo).offersScreenVideo) {
        s.screen = rtc as LiveRtcScreenVideo;
        // The capture opens while the server answers.
        if (activate) _shareScreen(s);
      }
      sw = Stopwatch()..start();
      final note = _pinnedNote;
      final instructionsIn = instructions;
      String instructed() {
        s.writesActions = s.screen != null && pointerControl != LivePointerControl.textModel;
        if (s.screen == null) return instructionsIn;
        // The desktop streams to it: screenshots are not its business.
        final instructions = instructionsIn.replaceFirst('"undo that", screenshots,', '"undo that",');
        if (!s.writesActions) {
          return '$instructions\n\n${textModel ? kLiveScreenVideoNote : kLiveScreenVideoAloneNote}';
        }
        final all = withLiveActions(
          instructions,
          textModel: textModel,
          textModelActs: pointerControl == LivePointerControl.both,
        );
        return '$all\n\n$kLiveScreenVideoActionsNote';
      }

      Map<String, Object?> request() => {
        if (usesApi) 'transport': {'type': 'webrtc', 'sdp': offer} else 'sdp': offer,
        'session': {
          'model': model,
          'instructions': instructed(),
          'audio': {
            'output': {'voice': s.voice},
          },
          if (usesApi && !_refusedOptions.contains(_eagernessOption)) _eagernessOption: speechEagerness,
          'delegation': usesApi && textModel
              ? {
                  'type': 'responses',
                  'responses': {
                    'model': sessionModel,
                    'reasoning': ?textReasoning(
                      sessionModel,
                      supportedEffort(
                        sessionModel,
                        delegationReasoningEffortProvider == null
                            ? delegationReasoningEffort
                            : delegationReasoningEffortProvider!(),
                      ),
                    ),
                    if (!_refusedOptions.contains(_tierOption)) _tierOption: 'priority',
                    'instructions': [
                      DelegationExecutor.sessionInstructions(
                        environment: config.environment,
                        pinnedNote: note,
                        memory: _delegationNote(),
                        pointerAgent: config.tools.any((t) => t.name == 'control_pointer'),
                        handsOff: _handsOff(s),
                        video: _seesVideo(s),
                      ),
                      if (_seesVideo(s)) liveScreenFramesNote(s.screen?.screenFrameSize),
                    ].join('\n\n'),
                    'tools': _sessionTools(config, s),
                  },
                }
              : {'type': 'client'},
        },
      };
      Future<LiveCall> createWithRetry() async {
        try {
          return await create(request());
        } on LiveCallException catch (e) {
          if (!usesApi || _refusesKey(s, e) || !_refuseOptions(e)) rethrow;
          debugPrint('gpt-live: server refused ${_refusedOptions.join(', ')}; connecting without');
          return create(request());
        }
      }

      LiveCall call;
      try {
        call = await createWithRetry();
      } on LiveCallException catch (e) {
        final status = e.status;
        if (keyOnly || !s.byKey || status == null || status < 400 || status >= 500) rethrow;
        // The same offer goes to the login, which hears but sees no video.
        _refusedKey = (
          key: headers['Authorization']!.substring('Bearer '.length),
          until: DateTime.now().add(const Duration(minutes: 10)),
        );
        _refusedOptions.clear();
        s.byKey = false;
        s.voice = voice;
        if (s.screen case final screen?) unawaited(screen.shareScreen(false));
        s.screen = null;
        s.screenShared = false;
        callLine?.drop();
        callUri = Uri.parse(sessionsUrl);
        headers = creds.headers();
        callLine = createCall == null ? EarlyConnection(callUri) : null;
        debugPrint('gpt-live: API key refused: $e');
        _emit(
          BackendError(
            'The saved API key could not open GPT-Live (HTTP $status). Using the ChatGPT login, without live screen '
            'video.',
            code: 'live_key_refused',
          ),
        );
        call = await createWithRetry();
      }
      if (timed) timings.callCreate = sw.elapsed;
      s.callId = call.callId;
      if (activate) callId = call.callId;
      await s.rtc.setAnswer(call.answerSdp);
      if (s.closed) throw LiveCallException('closed while connecting');

      sw = Stopwatch()..start();
      final RealtimeSocket ws;
      try {
        final uri = Uri.parse(usesApi ? '$sessionsSidebandBase/${call.callId}/attach' : '$sidebandBase/${call.callId}');
        final socket = connectSideband != null
            ? await connectSideband(uri, headers)
            : await _connectLiveSideband(uri, headers, sideLine);
        if (usesApi) {
          ws = s.api = LiveApiSocket(socket)
            ..startNote = note
            ..onSearch = ((e) {
              if (identical(_session, s)) _emit(e);
            })
            ..onHistoryLarge = () => _askRenewal(s);
        } else {
          ws = socket;
        }
      } catch (e) {
        throw LiveCallException(
          'sideband rejected: ${redactSecrets('$e')} (an invalid session config kills the call silently)',
        );
      }
      if (_closed || s.closed || s.connectionLost) {
        // This socket did not exist when the session's cached close ran.
        // Retire the newly acquired resource before publishing it anywhere.
        try {
          await ws.close();
        } catch (_) {}
        throw LiveCallException('live session retired during sideband connection');
      }
      if (timed) timings.sideband = sw.elapsed;
      s.ws = ws;
      s.contextDelivery = LiveContextDeliveryQueue(
        send: (event) => ws.send(jsonEncode(event)),
        onDiagnostic: Platform.environment['WOI_LIVE_CONTEXT_TRACE'] == '1'
            ? (metadata) => debugPrint(
                'gpt-live context ${jsonEncode({'call_id': s.callId, 'time_ms': DateTime.now().millisecondsSinceEpoch, ...metadata})}',
              )
            : null,
        onError: (message, code, fatal) {
          if (!_closed && identical(_session, s)) {
            _emit(BackendError(redactSecrets(message), code: code, fatal: fatal));
          }
        },
      );
      if (s.closed) throw LiveCallException('closed while connecting');
      s.sub = ws.messages.listen(
        (raw) => _onSessionEvent(s, raw, rtcControl: false),
        onDone: () => _sessionConnectionLost(s, ws.closeCode, ws.closeReason),
        onError: (Object _) => _sessionConnectionLost(s, ws.closeCode, 'sideband stream error'),
      );
      await Future.wait<void>([s.started.future, if (rtcEvents != null) rtcEvents.waitForControlReady()]).timeout(
        sessionStartTimeout,
        onTimeout: () =>
            throw LiveCallException('live session events not ready within ${sessionStartTimeout.inSeconds}s'),
      );
      if (_closed || s.closed || s.connectionLost) {
        throw LiveCallException('live session closed while connecting');
      }
      return s;
    } catch (_) {
      await s.close();
      rethrow;
    } finally {
      callLine?.drop();
      sideLine?.drop();
      if (identical(_preparing, s)) _preparing = null;
    }
  }

  /// The sideband of the live call closed on its own (e.g. 1006 = the TCP
  /// connection dropped without a close frame). Unblock everything that was
  /// in flight and report a reconnectable loss; the pipeline reconnects with
  /// backoff and restores the context (summary + recent turns).
  void _onConnectionLost(int? code, String? reason, {bool controlFailure = false}) {
    debugPrint('gpt-live ${controlFailure ? 'control channel' : 'sideband'} closed (${code ?? '-'} ${reason ?? ''})');
    if (controlFailure) _retirePendingReply(requireFresh: true);
    _session?.contextDelivery?.close();
    _executor?.cancelPending();
    if (_userSpeaking) _userStopped();
    if (_assistantOpen) {
      _interrupted = true;
      _finishAssistant();
    }
    for (final c in _pendingTools.values) {
      if (!c.isCompleted) c.complete('{"ok":false,"error":"voice connection lost"}');
    }
    _pendingTools.clear();
    _emit(
      BackendError(
        controlFailure
            ? 'Live result delivery disconnected. Reconnect before sending more. Saved results were not replayed.'
            : 'gpt-live connection lost (${code ?? '-'}${reason == null || reason.isEmpty ? '' : ' $reason'})',
        code: controlFailure ? 'live_control_channel_lost' : 'connection_lost',
        fatal: true,
      ),
    );
  }

  // ------------------------------------------------- compaction (§3.2)

  /// Applies a compaction to the live call. gpt-live keeps its own growing
  /// context and its instructions are immutable, so "apply" means: the next
  /// client delegation gets [summary] as memory right away (a model inside the
  /// session keeps the memory the call was opened with), and once the call is
  /// idle (no user speech, no assistant turn or audio, no delegation or
  /// tool in flight, quiet for [swapQuiet]) a new call is prepared with
  /// instructions + [summary] + [recentTurns], muted, while the old one keeps
  /// serving. It is swapped in only if nothing happened meanwhile (otherwise
  /// it is discarded and prepared again), so no response is interrupted.
  @override
  Future<ContextApplyResult> applySummary(String summary, {String? recentTurns}) {
    if (_closed || _config == null || _nativeCaptureReleaseFailed) {
      return Future.value(
        const ContextApplyResult(ContextApplyMethod.skipped, detail: 'not connected or capture release unconfirmed'),
      );
    }
    _summary = summary.trim();
    final owned = _pendingApply?.owner == null ? null : _pendingApply;
    if (_discardRetiredReplies && owned == null) {
      return Future.value(
        const ContextApplyResult(ContextApplyMethod.skipped, detail: 'voice input awaits a fresh request'),
      );
    }
    final written = _guardCurrent(_appliedWrittenCurrent) ? _appliedWrittenContext : '';
    // A normal compaction may update memory while mandatory preparation is
    // pending, but cannot replace its complete payload, ownership or guards.
    _pendingApply = _LiveContextApply(
      summary: _summary!,
      recent: recentTurns,
      written: owned?.written ?? written,
      isCurrent: owned?.isCurrent ?? (written.isEmpty ? null : _appliedWrittenCurrent),
      canApply: owned?.canApply,
      owner: owned?.owner,
    );
    final c = _applyDone ??= Completer<ContextApplyResult>();
    _scheduleApply(Duration.zero);
    return c.future;
  }

  static bool _guardCurrent(bool Function()? guard) {
    try {
      return guard?.call() ?? true;
    } catch (_) {
      return false;
    }
  }

  bool _applyCurrent(_LiveContextApply apply) => _guardCurrent(apply.isCurrent) && _guardCurrent(apply.canApply);

  @override
  FutureOr<bool> prepareTypedInputContext({
    required String writtenContext,
    required String recentContext,
    required bool Function() isCurrent,
  }) {
    if (_closed || _config == null || !_guardCurrent(isCurrent)) return false;
    if (_nativeCaptureReleaseFailed) {
      _reportNativeCaptureFailure();
      return false;
    }
    // New input supersedes an unresolved old reply at an owned boundary.
    if (_pendingReply != null) _retirePendingReply(requireFresh: true);
    if (writtenContext == _appliedWrittenContext && !_requiresFreshReplyContext) {
      _appliedWrittenCurrent = isCurrent;
      return true;
    }
    final owner = Object();
    final generation = _actionGeneration;
    var retired = false;
    bool current() => !retired && !_closed && generation == _actionGeneration && _guardCurrent(isCurrent);
    _noteActivity();
    final activity = _activity;
    _pendingApply = _LiveContextApply(
      summary: _summary ?? '',
      recent: _requiresFreshReplyContext
          ? 'Earlier unfinished requests were stopped or superseded. Do not resume them; answer only the next new request.\n$recentContext'
          : recentContext,
      written: writtenContext,
      isCurrent: current,
      // Any intervening user/assistant activity makes this input snapshot
      // ambiguous. Keep the draft instead of guessing which turn it follows.
      canApply: () => _activity == activity,
      owner: owner,
    );
    final c = _applyDone ??= Completer<ContextApplyResult>();
    _scheduleApply(Duration.zero);
    return () async {
      var accepted = false;
      try {
        final result = await c.future.timeout(typedContextPrepareTimeout);
        accepted =
            result.method == ContextApplyMethod.reconnected && identical(_appliedContextOwner, owner) && current();
      } catch (_) {
        // A failed/expired context refresh never turns into a contextless send.
      }
      if (!accepted) {
        retired = true;
        _retireOwnedApply(owner);
        if (_discardRetiredReplies && !_nativeCaptureReleaseFailed) {
          _noticeVoiceRecovery(reason: 'Context preparation did not finish.');
        }
      }
      return accepted;
    }();
  }

  void _retireOwnedApply(Object owner) {
    if (!identical(_pendingApply?.owner, owner)) return;
    _applyTimer?.cancel();
    final preparing = _preparing;
    if (preparing != null) unawaited(preparing.close());
    _finishApply(const ContextApplyResult(ContextApplyMethod.skipped, detail: 'input context retired'));
  }

  Timer? _renewalTimer;

  /// Asks for a compacted new call; again every [renewalRetry] while the old
  /// one is still in use (a busy conversation can delay the swap).
  @visibleForTesting
  Duration renewalRetry = const Duration(seconds: 30);

  void _askRenewal(_LiveSession s) {
    final api = s.api;
    if (_closed || api == null || !identical(_session, s) || (_renewalTimer?.isActive ?? false)) return;
    _renewalTimer = Timer(renewalRetry, () => _askRenewal(s));
    if (_pendingApply != null) return; // A new call is already on its way.
    debugPrint('gpt-live: session history ${api.historyItems} items, ${api.historyBytes} bytes; renewing');
    _emit(const SessionHistoryLarge());
  }

  void _noteActivity() {
    _activity++;
    _lastActivity = DateTime.now();
  }

  bool get _idle =>
      !_assistantOpen &&
      !_userSpeaking &&
      _openUserKey == null &&
      _keyByTurn.isEmpty &&
      _pendingTools.isEmpty &&
      _pendingDelegations == 0 &&
      _pendingReply == null &&
      (_session?.contextDelivery?.isIdle ?? true) &&
      !_player.isPlaying;

  bool get _quiet => _idle && DateTime.now().difference(_lastActivity) >= swapQuiet;

  void _scheduleApply([Duration? delay]) {
    _applyTimer?.cancel();
    _applyTimer = Timer(delay ?? swapPoll, _tryApply);
  }

  void _tryApply() {
    final want = _pendingApply;
    if (want == null || _swapping) return;
    if (_closed || _nativeCaptureReleaseFailed || !_applyCurrent(want)) {
      _finishApply(const ContextApplyResult(ContextApplyMethod.skipped, detail: 'context no longer current'));
      return;
    }
    // Only a typed request's context waits for a pause before it opens.
    if (want.owner != null && !_quiet) return _scheduleApply();
    unawaited(_swap());
  }

  void _finishApply(ContextApplyResult r) {
    final c = _applyDone;
    _applyDone = null;
    _pendingApply = null;
    if (c != null && !c.isCompleted) c.complete(r);
  }

  Future<void> _swap() async {
    _swapping = true;
    final batch = _applyDone;
    var result = const ContextApplyResult(ContextApplyMethod.skipped, detail: 'conversation kept moving');
    try {
      for (var attempt = 0; attempt < swapAttempts; attempt++) {
        // A compaction opens its new call at once, in the background; only a
        // typed request's own context waits for a pause first.
        while (_pendingApply?.owner != null && !_closed && identical(batch, _applyDone) && !_quiet) {
          final waiting = _pendingApply;
          if (waiting == null || !_applyCurrent(waiting)) break;
          await Future<void>.delayed(swapPoll);
        }
        if (!identical(batch, _applyDone)) break;
        final want = _pendingApply;
        final cfg = _config;
        if (_closed || want == null || cfg == null || !_applyCurrent(want)) {
          result = const ContextApplyResult(ContextApplyMethod.skipped, detail: 'context no longer current');
          break;
        }
        final activity = _activity;
        final _LiveSession next;
        try {
          if (want.owner != null) {
            // Mandatory typed preparation owns a replacement, not overlapping
            // native capture. Muting a track alone does not release its device.
            final old = _session;
            _retirePendingReply(requireFresh: true);
            if (old != null) {
              if (!old.closed) {
                try {
                  await old.rtc.setCaptureSuspended(true);
                } catch (_) {
                  // Native teardown can clear its references before failing.
                  // A later retry must not treat that empty state as proof of
                  // release and open a second capture on this backend.
                  _nativeCaptureReleaseFailed = true;
                  if (!_closed && identical(batch, _applyDone) && _applyCurrent(want)) {
                    _reportNativeCaptureFailure();
                  }
                  result = const ContextApplyResult(
                    ContextApplyMethod.skipped,
                    detail: 'native capture release unconfirmed',
                  );
                  break;
                }
              }
              if (_closed || !identical(batch, _applyDone) || !_applyCurrent(want)) {
                await old.close();
                break;
              }
              await old.close();
              if (_closed || !identical(batch, _applyDone) || !_applyCurrent(want)) break;
            }
          }
          final recent = [
            if (want.recent?.trim().isNotEmpty ?? false) want.recent!,
            if (want.written.isNotEmpty) want.written,
          ].join('\n\n');
          next = await _openSession(
            cfg,
            composeInstructions(cfg.instructions, want.summary, recent, note: _pinnedNote),
            activate: false,
          );
        } catch (e) {
          result = ContextApplyResult(ContextApplyMethod.skipped, detail: 'reconnect failed: $e');
          if (want.owner != null) break;
          continue;
        }
        if (_closed || !identical(batch, _applyDone) || !_applyCurrent(want)) {
          await next.close();
          break;
        }
        if (want.owner == null) {
          // The old call keeps serving while the new one waits for a pause.
          final ready = await _awaitSwapMoment(next, want, batch, activity);
          if (ready == null) {
            await next.close();
            break;
          }
          if (!ready) {
            final died = next.closed || next.connectionLost;
            await next.close();
            if (!died) attempt--; // The conversation moved on: not a failure.
            continue;
          }
        } else if (activity != _activity || !_idle || !identical(want, _pendingApply)) {
          await next.close();
          continue;
        }
        _appliedWrittenContext = want.written;
        _appliedWrittenCurrent = want.isCurrent;
        _appliedContextOwner = want.owner;
        _swapTo(next);
        result = ContextApplyResult(ContextApplyMethod.reconnected, detail: 'call ${next.callId}');
        break;
      }
    } finally {
      _swapping = false;
      // Stop can finish this batch immediately while its socket still opens.
      // That retired preparation must not finish or clear a newer request.
      if (identical(batch, _applyDone)) {
        _finishApply(result);
      } else if (_pendingApply != null) {
        _scheduleApply(Duration.zero);
      }
    }
  }

  /// Keeps the prepared call [next] until the current one is quiet. Turns
  /// said meanwhile are given to [next] before the swap. True: swap now;
  /// false: prepare again; null: give up.
  Future<bool?> _awaitSwapMoment(
    _LiveSession next,
    _LiveContextApply want,
    Completer<ContextApplyResult>? batch,
    int activity,
  ) async {
    var told = activity;
    while (true) {
      if (_closed || !identical(batch, _applyDone) || !_applyCurrent(want)) return null;
      if (!identical(want, _pendingApply) || next.closed || next.connectionLost) return false;
      if (_quiet) {
        if (told == _activity) return true;
        final recent = recentConversation?.call().trim() ?? '';
        final seen = _activity;
        final accepted =
            recent.isEmpty ||
            await next.contextDelivery!
                .append('$kSwapCatchUpNote\n$recent', channel: 'developer')
                .timeout(const Duration(seconds: 5), onTimeout: () => false);
        if (!accepted) return false;
        told = seen;
        continue;
      }
      await Future<void>.delayed(swapPoll);
    }
  }

  /// Makes [next] the live call (synchronously, between turns) and closes
  /// the old one.
  void _swapTo(_LiveSession next) {
    final old = _session;
    _session = next;
    _renewalTimer?.cancel();
    _requiresFreshReplyContext = false;
    _discardRetiredReplies = false;
    _voiceRecoveryNoticeSent = false;
    callId = next.callId;
    _closeTimer?.cancel();
    _out.clear();
    _firstOutMs = null;
    _outEndMs = 0;
    _emittedUntilMs = 0;
    _assistantStartMs = 0;
    _assistantCloseAtMs = null;
    _interrupted = false;
    _speakerMuted = false;
    _controlAsked = false;
    _controlTurn = 0;
    _clearAck();
    _resetSpoken();
    _transcriptKey = null;
    _vad.reset();
    _player.clock.reset();
    next.rtc
      ..setSpeakerEnabled(true)
      ..setMicEnabled(_inputEnabled);
    debugPrint('gpt-live: compacted context, switched call ${old?.callId} -> ${next.callId}');
    if (old != null) unawaited(old.close());
    _shareScreen(next);
    _picturesOfferedAt = null;
    _offerPictures();
  }

  // -------------------------------------------------------------- sideband

  void _onSideband(Map<String, Object?> ev) {
    _session?.contextDelivery?.handleEvent(ev);
    final type = ev['type'];
    if (_discardRetiredReplies &&
        (type == 'session.output_audio.delta' ||
            type == 'session.input_audio.append' ||
            type == 'output_transcript.added' ||
            type == 'input_transcript.added' ||
            type == 'turn.created' ||
            type == 'turn.delta' ||
            type == 'turn.done')) {
      return;
    }
    switch (type) {
      case 'session.output_audio.delta':
        _onOutputAudio(ev);
      case 'session.input_audio.append':
        final a = ev['audio'];
        if (a is String) _onInputEcho(base64Decode(a));
      case 'input_transcript.added':
        // Words of the user turn in progress (no turn id on this event).
        final key = _transcriptKey ?? _openUserKey ?? _userStarted();
        final t = _itemText(ev);
        if (t.isNotEmpty) _emit(UserTranscriptDelta(t, itemId: key));
        _noteControlRequest();
      case 'output_transcript.added':
        _touchPendingReply(progress: _itemText(ev).trim().isNotEmpty);
        _openAssistant(_int(ev['start_ms']));
        final raw = _itemText(ev);
        if (_writesActions) _rawReply.write(raw);
        final t = _writesActions ? _readSpoken(raw) : raw;
        if (_showCommands) {
          // [_readSpoken] showed it raw.
        } else if (_ackHeld) {
          _onAckText(t);
        } else if (t.isNotEmpty && !_dropTurn) {
          _showText(t);
        }
        _markSpoken();
      case 'turn.created':
        final turn = _map(ev['turn']);
        if (turn['role'] == 'user') {
          _bindUserTurn('${turn['id'] ?? ''}');
        } else if (turn['role'] == 'assistant') {
          final reply = _pendingReply;
          final id = '${turn['id'] ?? ''}';
          if (reply != null && !reply.accepted) reply.canAssociate = false;
          if (reply != null && reply.accepted && reply.canAssociate && !_discardRetiredReplies && id.isNotEmpty) {
            if (reply.turnId == null) {
              reply.turnId = id;
              reply.responding = true;
              reply.completeBy = DateTime.now().add(responseCompletionTimeout);
            } else if (reply.turnId != id) {
              reply.canAssociate = false;
            }
          }
          _openAssistant(_int(turn['start_ms']));
        }
      case 'turn.done':
        _noteActivity();
        final turn = _map(ev['turn']);
        final text = '${turn['transcript'] ?? ''}'.trim();
        if (text.isNotEmpty) debugPrint('gpt-live ${turn['role']}: $text');
        if (turn['role'] == 'user') {
          final id = '${turn['id'] ?? ''}';
          final key = _keyByTurn.remove(id) ?? _transcriptKey ?? _openUserKey ?? 'user_${++_userSeq}';
          if (_userSpeaking && key == _openUserKey) _userStopped();
          if (_transcriptKey == key) _transcriptKey = null;
          if (_openUserKey == key) _openUserKey = null;
          _emit(UserTranscriptDone(text, itemId: key));
        } else if (turn['role'] == 'assistant') {
          final reply = _pendingReply;
          // API sessions can answer before they acknowledge the text.
          final answered =
              reply != null && (reply.session.usesApi || (reply.canAssociate && reply.turnId == '${turn['id'] ?? ''}'));
          if (answered && text.isNotEmpty) {
            _retirePendingReply();
            if (_pendingApply != null) _scheduleApply(Duration.zero);
          }
          _closeAssistant(_int(turn['end_ms']), text);
        }
      case 'delegation.created':
        _onDelegation(ev);
      case 'delegation.context.appended':
        final id = '${ev['delegation_item_id'] ?? ''}';
        final w = _awaitingSpeech[id];
        if (w != null) w.$1.appended ??= w.$2.elapsed;
      case 'error':
        final err = _map(ev['error']);
        if (_hostedSearchRefused(err)) return;
        _emit(BackendError('gpt-live: ${err['message'] ?? 'error'}', code: err['code'] as String?));
      case 'session.context.appended' ||
          'session.usage.updated' ||
          'session.started' ||
          'session.updated' ||
          'turn.delta':
        break;
    }
  }

  static Map<String, Object?> _map(Object? o) => o is Map ? o.cast<String, Object?>() : const {};
  static int _int(Object? o) => o is num ? o.toInt() : 0;
  static String _itemText(Map<String, Object?> ev) => '${_map(ev['item'])['text'] ?? ''}';

  // ---- output audio / assistant turns

  void _onOutputAudio(Map<String, Object?> ev) {
    final d = ev['delta'];
    if (d is! String) return;
    final pcm = base64Decode(d);
    _touchPendingReply(progress: pcm.any((byte) => byte != 0));
    final start = _int(ev['start_ms']);
    _firstOutMs ??= start;
    _out.add(start, pcm);
    _outEndMs = start + pcmDurationMs(pcm.length);
    if (_assistantOpen) _flushAssistantAudio();
  }

  void _openAssistant(int startMs) {
    if (_assistantOpen) return;
    _noteActivity();
    _assistantOpen = true;
    _assistantTurns++;
    _assistantCloseAtMs = null;
    _assistantStartMs = startMs;
    _emittedUntilMs = startMs;
    _interrupted = false;
    _resetSpoken();
    _spokenEcho = _staySilent;
    final remark = _controlAsked && !_dropping;
    _dropTurn = _dropping || _discardRetiredReplies || _staySilent || (remark && _runningActions > 0);
    _ackHeld = remark && !_dropTurn;
    debugPrint(
      'gpt-live turn open (muted=$_speakerMuted held=$_replyHeld drop=$_dropTurn) t=${DateTime.now().millisecondsSinceEpoch}',
    );
    if (!_dropTurn && _heldReply == null && _userStillTalking) _holdReply();
    if (_dropTurn) {
      _interrupted = true;
      _mute();
    } else if (_ackHeld) {
      _ackText.clear();
      _ackTimer?.cancel();
      _ackTimer = Timer(ackHold, _releaseAck);
      _mute();
    } else if (_replyHeld) {
      _mute();
    } else if (_speakerMuted) {
      _speakerMuted = false;
      _speaker(true, 'new assistant turn');
    }
    // Full duplex: once the assistant takes the floor the user turn is over.
    if (_userSpeaking) _userStopped();
    final open = _openUserKey;
    _openUserKey = null;
    if (open != null && !_keyByTurn.containsValue(open)) {
      // Local VAD fired but the server never opened a user turn (echo or
      // noise): close the empty message.
      _emit(UserTranscriptDone('', itemId: open, noSpeech: true));
    }
    _flushAssistantAudio();
  }

  void _flushAssistantAudio() {
    final until = _assistantCloseAtMs ?? _outEndMs;
    if (until > _emittedUntilMs) {
      final pcm = _out.slice(_emittedUntilMs, until);
      _emittedUntilMs = until;
      if (pcm.isNotEmpty && !_speakerMuted && !_dropTurn) {
        final q = _heldReply;
        if (q == null) {
          _emit(AssistantAudioDelta(pcm));
        } else {
          // Kept for the message now; heard once the user is quiet.
          _emit(AssistantAudioDelta(pcm, held: true));
          q.add(pcm);
        }
      }
    }
    final closeAt = _assistantCloseAtMs;
    if (closeAt != null && _outEndMs >= closeAt) _finishAssistant();
  }

  void _closeAssistant(int endMs, String text) {
    if (!_assistantOpen) _openAssistant(endMs);
    // The chat shows commands as written: a failed one can close it early.
    final raw = text.isNotEmpty ? text : _rawReply.toString();
    if (_writesActions) _assistantClosingText = raw;
    var said = _writesActions ? _endSpoken(text) : text;
    if (_showCommands) said = raw;
    // Telling about a failed action can already have closed it.
    if (!_assistantOpen) return;
    _assistantCloseAtMs = endMs < _assistantStartMs ? _assistantStartMs : endMs;
    _assistantClosingText = said;
    _flushAssistantAudio();
    if (_assistantOpen) {
      // Audio for the last frame may still be in flight.
      _closeTimer?.cancel();
      _closeTimer = Timer(const Duration(milliseconds: 600), _finishAssistant);
    }
  }

  void _finishAssistant() {
    if (!_assistantOpen) return;
    _noteActivity();
    _closeTimer?.cancel();
    _assistantOpen = false;
    _assistantCloseAtMs = null;
    if (_ackHeld) _clearAck();
    if (!_dropTurn || _showCommands) _emit(AssistantTranscriptDone(_assistantClosingText));
    _emit(ResponseDone(cancelled: _interrupted));
    _interrupted = false;
    _dropTurn = false;
    _showCommands = false;
  }

  /// Saves the session timeline slice of an assistant turn (§3.5).
  Uint8List outputAudio(int startMs, int endMs) => _out.slice(startMs, endMs);

  // ---- input echo / user speech

  void _onInputEcho(Uint8List pcm) {
    const chunk = kVoiceBytesPerSecond ~/ 50; // 20 ms
    for (var o = 0; o + 1 < pcm.length; o += chunk) {
      final c = Uint8List.sublistView(pcm, o, (o + chunk).clamp(0, pcm.length));
      switch (_vad.process(c)) {
        case VadEvent.speechStarted:
          _voiceActive = true;
          _userStarted();
        case VadEvent.speechStopped:
          _voiceActive = false;
          _voiceEndedAt = DateTime.now().subtract(Duration(milliseconds: vadStopMs));
          if (_userSpeaking) _userStopped();
        case null:
      }
      for (final m in _mics) {
        m.push(c);
      }
    }
  }

  /// Starts (or resumes) the open user turn; returns its key.
  String _userStarted() {
    final key = _openUserKey ??= 'user_${++_userSeq}';
    _noteActivity();
    if (_userSpeaking) return key;
    _userSpeaking = true;
    _quietUntil = null;
    _controlAsked = false;
    _newRequest();
    if (key != _dropKey) _dropUntil = null;
    final dm = _delegationModel;
    if (dm is ResponsesDelegationModel) unawaited(dm.warmUpIfIdle());
    _offerPictures(speaking: true);
    if (textModel) _session?.api?.offerNote(_pinnedNote);
    _emit(SpeechStarted(itemId: key));
    return key;
  }

  void _userStopped() {
    _noteActivity();
    _userSpeaking = false;
    _userSpokeAt = DateTime.now();
    _emit(SpeechStopped(itemId: _openUserKey));
  }

  /// Ties server user turn [turnId] to the open client turn (opening one if
  /// needed). A second server turn while the first is still unfinished gets
  /// its own key/message.
  String _bindUserTurn(String turnId) {
    final existing = _keyByTurn[turnId];
    if (existing != null) return existing;
    final open = _openUserKey;
    if (open != null && _keyByTurn.containsValue(open)) {
      if (_userSpeaking) _userStopped();
      _openUserKey = null;
    }
    final key = _userStarted();
    if (turnId.isNotEmpty) _keyByTurn[turnId] = key;
    _transcriptKey = key;
    return key;
  }

  // ---- delegation

  void _onDelegation(Map<String, Object?> ev) {
    final item = _map(ev['item']);
    final id = '${item['id'] ?? ''}';
    final content = item['content'];
    final text = content is List
        ? content.whereType<Map>().where((c) => c['type'] == 'input_text').map((c) => c['text'] ?? '').join(' ').trim()
        : '';
    final ex = _executor;
    final session = _session;
    if (!textModel && id.isNotEmpty && session != null && !session.closed) {
      if (!session.delegationIds.add(id)) return;
      debugPrint('gpt-live: declined delegation (text model off)');
      unawaited(
        session.contextDelivery!
            .append(
              session.writesActions ? kLiveActionsOnlyNote : kLiveNoBackendNote,
              delegationId: id,
              purpose: LiveTextPurpose.actionResult,
            )
            .then((accepted) {
              if (accepted && !_closed && identical(_session, session)) _settleLater();
            }),
      );
      return;
    }
    if (id.isEmpty || ex == null || session == null || session.closed) return;
    // Sideband duplicates must not execute the same tool request twice.
    if (!session.delegationIds.add(id)) return;
    _noteActivity();
    final own = session.api?.delegation(id);
    if (_dropping || _discardRetiredReplies) {
      debugPrint('gpt-live: declined delegation "$text" (user said stop)');
      if (session.usesApi) {
        own?.abandon();
        return;
      }
      unawaited(
        session.contextDelivery!
            .append(
              'Not done: the user said stop / cancel. Do nothing and say nothing.',
              delegationId: id,
              purpose: LiveTextPurpose.actionResult,
            )
            .then((accepted) {
              if (accepted && !_closed && identical(_session, session)) _settleLater();
            }),
      );
      return;
    }
    if (session.writesActions) {
      final request = _userRequest;
      if (_spokenRun?.error == null &&
          (_spokenDone.isNotEmpty || (_spokenRun?.open ?? 0) > 0) &&
          DelegationExecutor.asksForControl(request) &&
          !_moreSteps.hasMatch(request)) {
        debugPrint('gpt-live: left out a delegation; its own action did it');
        own?.abandon();
        return;
      }
      _handedOver = true;
    }
    _dropAck();
    debugPrint('gpt-live delegation started t=${DateTime.now().millisecondsSinceEpoch}');
    final sw = Stopwatch()..start();
    final generation = _actionGeneration;
    final typedGeneration = _typedInputGeneration;
    _pendingDelegations++;
    _runningActions++;
    final precedingReply = _pendingReply;
    final unambiguous =
        precedingReply == null ||
        (precedingReply.canAssociate && precedingReply.accepted && precedingReply.turnId == null);
    // The provider has handed this current request to bounded local work.
    // Running delegation ownership keeps compaction busy until its result is
    // appended; a live-answer silence timer must not expire during that work.
    if (precedingReply != null) _retirePendingReply();
    unawaited(() async {
      final DelegationReport report;
      try {
        report = await ex.execute(text, id: id, session: own);
      } finally {
        _runningActions--;
      }
      if (_closed || session.closed || !identical(_session, session) || generation != _actionGeneration) {
        _pendingDelegations--;
        return;
      }
      _awaitingSpeech[id] = (report, sw);
      if (typedGeneration != _typedInputGeneration) {
        _reportDelegation(id);
        return;
      }
      if (own != null) {
        // GPT-Live already has this result and speaks it by itself.
        report.appended = sw.elapsed;
        debugPrint('live session delegation "$text": ${report.timingSummary()}');
        if (session.api?.historyFull ?? false) {
          // Nothing more comes from this session; make way for the new one.
          _emit(BackendError('${report.error ?? report.resultText}'));
          _controlFinished(silent: false);
          _reportDelegation(id);
          _settleLater();
          return;
        }
        final silent = report.silentControl && !_userSpeaking && _runningActions == 0;
        _controlFinished(silent: silent);
        if (silent) {
          _quietUntil = DateTime.now().add(const Duration(seconds: 4));
          _settleSilently();
        } else {
          _quietUntil = null;
          _settleLater();
        }
        Timer(const Duration(seconds: 12), () => _reportDelegation(id));
        return;
      }
      final pendingReply = _beginPendingReply(session, unambiguous: unambiguous);
      final accepted = await session.contextDelivery!.append(
        delegationResultNote(report),
        delegationId: id,
        purpose: LiveTextPurpose.actionResult,
      );
      _acceptPendingReply(pendingReply, accepted);
      debugPrint('live delegation "$text": ${report.timingSummary()}');
      if (!accepted) {
        _reportDelegation(id);
        return;
      }
      if (!_closed && identical(_session, session)) _settleLater();
      // Report even if the model never speaks.
      Timer(const Duration(seconds: 12), () => _reportDelegation(id));
    }());
  }

  /// What the model is told when a delegation finishes: the real outcome
  /// (failures included) and how to voice it, without repeating filler.
  static String delegationResultNote(DelegationReport report) {
    final failed =
        report.error != null ||
        report.resultText.startsWith('Not fully done') ||
        report.resultText.startsWith('Failed');
    return '${report.resultText}\n'
        '${failed ? 'This did NOT fully succeed. ' : ''}'
        'Tell the user the actual outcome above in one short sentence. Do not repeat any earlier "on it" '
        'acknowledgement and do not claim anything the result does not show.';
  }

  void _markSpoken() {
    for (final id in _awaitingSpeech.keys.toList()) {
      final (r, sw) = _awaitingSpeech[id]!;
      if (r.appended == null) continue;
      r.spoken = sw.elapsed;
      _reportDelegation(id);
    }
  }

  void _reportDelegation(String id) {
    final w = _awaitingSpeech.remove(id);
    if (w == null) return;
    _pendingDelegations--;
    if (!_delegations.isClosed) _delegations.add(w.$1);
  }

  Future<String> _runToolViaPipeline(String callId, String name, String argsJson) {
    final id = 'dlg_${++_toolSeq}_$callId';
    final c = Completer<String>();
    _pendingTools[id] = c;
    _emit(
      ToolCall(
        id,
        name,
        argsJson,
        caller: _executor?.callerOf(callId) ?? kToolCallerApp,
        request: _executor?.requestOf(callId),
      ),
    );
    return c.future.timeout(
      const Duration(minutes: 6),
      onTimeout: () {
        _pendingTools.remove(id);
        return jsonEncode({'ok': false, 'error': 'tool timed out'});
      },
    );
  }

  // ------------------------------------------------------------ client API

  @override
  void sendAudio(Uint8List pcm16) {
    // Mic audio must travel over RTP (the WebRTC track); see openManagedMic.
  }

  @override
  void sendText(String text) => _sendText(text);

  @override
  bool usesWrittenReferenceAnswer(String text, {required String referenceText}) {
    final ex = _executor;
    return ex != null &&
        referenceText.trim().isNotEmpty &&
        !_actsOnTyped(text, ex, hasAttachments: _pendingAttachmentImages.isNotEmpty) &&
        !_hasTypedAction(text.trim(), ex, hasAttachments: _pendingAttachmentImages.isNotEmpty);
  }

  /// GPT-Live itself clicks or types what this typed request asks for.
  bool _actsOnTyped(String text, DelegationExecutor? ex, {required bool hasAttachments}) =>
      _writesActions &&
      (ex == null || pointerControl == LivePointerControl.liveOnly) &&
      !hasAttachments &&
      DelegationExecutor.asksForControl(text);

  bool _hasTypedAction(String text, DelegationExecutor ex, {required bool hasAttachments}) =>
      hasAttachments ||
      looksLikeAction(text) ||
      (ex.tools.any((tool) => tool.name == 'web_search') && needsWebLookup(text)) ||
      _asksAboutContextImages(text);

  @override
  void sendTextWithWrittenResult(
    String text, {
    required bool Function(WrittenResponse) onResult,
    String? referenceText,
    bool Function()? isReferenceCurrent,
  }) =>
      _sendText(text, onWrittenResult: onResult, referenceText: referenceText, isReferenceCurrent: isReferenceCurrent);

  void _sendText(
    String text, {
    bool Function(WrittenResponse)? onWrittenResult,
    String? referenceText,
    bool Function()? isReferenceCurrent,
  }) {
    _typedInputGeneration++;
    _releaseAck();
    _noteActivity();
    final t = text.trim();
    if (t.isEmpty) return;
    _quietUntil = null;
    _newRequest(typed: t);
    // Typed turn -> "turn open" (first audio) latency in QA logs.
    debugPrint('gpt-live typed turn t=${DateTime.now().millisecondsSinceEpoch}');
    final ex = _executor;
    // Typed text never starts a delegation on gpt-live, so action requests
    // are carried out here and the model only voices the real outcome.
    final attachments = Map<String, DelegationImage>.of(_pendingAttachmentImages);
    final ownAction = _actsOnTyped(t, ex, hasAttachments: attachments.isNotEmpty);
    if (!ownAction && ex != null && _hasTypedAction(t, ex, hasAttachments: attachments.isNotEmpty)) {
      if (_runTypedAction(t, ex, attachedImages: attachments.values.toList(), onWrittenResult: onWrittenResult)) {
        for (final entry in attachments.entries) {
          if (identical(_pendingAttachmentImages[entry.key], entry.value)) {
            _pendingAttachmentImages.remove(entry.key);
          }
        }
      }
      return;
    }
    if (!ownAction &&
        ex != null &&
        onWrittenResult != null &&
        referenceText != null &&
        referenceText.trim().isNotEmpty) {
      _runReferenceAnswer(t, ex, referenceText, isReferenceCurrent, onWrittenResult);
      return;
    }
    if (!textModel && attachments.isNotEmpty) {
      _pendingAttachmentImages.clear();
      _appendContext(
        'The user typed: $t\nThey attached a picture. You cannot see it, because the text model is off: say so.',
      );
      return;
    }
    // No user-text item on this transport. Context without a channel makes
    // the model answer (the 'developer' channel is read silently; §3.2).
    _appendContext('The user typed (instead of speaking): $t');
  }

  /// "what do you see?" with the camera on, "what's in this image" with
  /// media open: only the delegation model can look, so it answers.
  /// "what's on my screen?" with a screenshot held (assist gesture, screen
  /// share, auto screenshot) likewise.
  bool _asksAboutContextImages(String t) =>
      isMediaQuestion(t) ||
      (_latestImage != null && isScreenQuestion(t)) ||
      mediaCaptureCommand(t) != null ||
      (_contextImages.containsKey('camera') && DelegationExecutor.needsScreen(t));

  _LivePendingReply _beginPendingReply(_LiveSession session, {bool unambiguous = true}) {
    final canAssociate =
        unambiguous && _pendingReply == null && !_assistantOpen && !_userSpeaking && _openUserKey == null;
    _retirePendingReply();
    final reply = _LivePendingReply(session, canAssociate: canAssociate);
    _pendingReply = reply;
    return reply;
  }

  void _acceptPendingReply(_LivePendingReply reply, bool accepted) {
    if (!identical(_pendingReply, reply)) return;
    if (!accepted || _closed || reply.session.closed || !identical(_session, reply.session)) {
      _retirePendingReply(requireFresh: !accepted);
      return;
    }
    reply.accepted = true;
    reply.deadline = DateTime.now().add(responseWaitTimeout);
    final poll = responseWaitTimeout < const Duration(milliseconds: 250)
        ? responseWaitTimeout
        : const Duration(milliseconds: 250);
    reply.timer = Timer.periodic(poll, (_) {
      if (!identical(_pendingReply, reply) || _closed || !identical(_session, reply.session)) {
        reply.timer?.cancel();
        return;
      }
      final now = DateTime.now();
      if (now.isBefore(reply.deadline!) && (reply.completeBy == null || now.isBefore(reply.completeBy!))) return;
      if (reply.session.usesApi) {
        // Its turns are rebuilt from transcripts, so silence proves nothing.
        _retirePendingReply();
        _emit(const ResponseDone());
        return;
      }
      _retirePendingReply(requireFresh: true);
      _emit(
        BackendError(
          reply.responding
              ? 'The live reply stopped before it could be confirmed complete. Your request and attachments are saved. Reconnect, then resend your request.'
              : 'A live answer could not be confirmed. Your request and attachments are saved. Reconnect, then resend your request.',
          code: 'live_response_timeout',
          fatal: true,
        ),
      );
    });
  }

  void _touchPendingReply({required bool progress}) {
    if (!progress) return;
    final reply = _pendingReply;
    if (reply != null && !reply.accepted) reply.canAssociate = false;
    if (reply != null && reply.turnId != null && reply.canAssociate && !_discardRetiredReplies) {
      reply.deadline = DateTime.now().add(responseWaitTimeout);
    }
  }

  void _retirePendingReply({bool requireFresh = false}) {
    _pendingReply?.timer?.cancel();
    _pendingReply = null;
    if (requireFresh) {
      _requiresFreshReplyContext = true;
      _discardRetiredReplies = true;
      _rtc?.setMicEnabled(false);
      if (_assistantOpen) {
        _dropTurn = true;
        _interrupted = true;
      }
      _mute();
      // This call is intentionally disposable. A retired open turn must not
      // keep the owned fresh-context preparation waiting for its old done event.
      if (_assistantOpen) _finishAssistant();
    }
  }

  void _appendContext(String text, {LiveTextPurpose purpose = LiveTextPurpose.userMessage, String? channel}) {
    final session = _session;
    if (_closed || session == null || session.closed) return;
    final reply = channel == 'developer' ? null : _beginPendingReply(session);
    unawaited(
      session.contextDelivery!.append(text, purpose: purpose, channel: channel).then((accepted) {
        if (reply != null) _acceptPendingReply(reply, accepted);
        if (accepted && channel != 'developer' && !_closed && identical(_session, session)) _settleLater();
      }),
    );
  }

  void _runReferenceAnswer(
    String text,
    DelegationExecutor ex,
    String referenceText,
    bool Function()? isReferenceCurrent,
    bool Function(WrittenResponse) onWrittenResult,
  ) {
    final session = _session;
    if (_closed || session == null || session.closed) return;
    final generation = _actionGeneration;
    final typedGeneration = _typedInputGeneration;
    final userGeneration = _userSeq;
    final note = _pinnedNote;
    final savedReference = note == null || note.trim().isEmpty
        ? referenceText
        : '$referenceText\n\n${pinnedNoteBlock(note)}';
    bool referenceCurrent() {
      try {
        return isReferenceCurrent?.call() ?? false;
      } catch (_) {
        return false;
      }
    }

    _pendingDelegations++;
    _runningActions++;
    unawaited(() async {
      final DelegationReport report;
      try {
        report = referenceCurrent()
            ? await ex.answerFromReference(text, referenceText: savedReference, id: 'reference_${++_toolSeq}')
            : (DelegationReport(id: 'reference_${++_toolSeq}', request: text)
                ..model = ex.fastModel
                ..effort = supportedEffort(ex.fastModel, ex.effort)
                ..error = StateError('Saved reference changed.'));
      } finally {
        _pendingDelegations--;
        _runningActions--;
      }
      if (_closed || session.closed || !identical(_session, session) || generation != _actionGeneration) return;
      final current = referenceCurrent();
      if (!current) {
        report
          ..error = StateError('Saved reference changed.')
          ..answerText = ''
          ..resultText = 'The saved analysis changed. Ask the question again.';
      }
      final failed = !current || report.error != null || report.answerText.trim().isEmpty;
      final outcome = WrittenResponse(
        text: !current
            ? 'The saved analysis changed before I could verify the answer. Please ask your question again.'
            : failed
            ? 'I couldn’t answer from the saved analysis. It is still available in chat. Please try the question again.'
            : report.answerText.trim(),
        model: report.model,
        failed: failed,
      );
      debugPrint('live reference answer: ${report.timingSummary()}');
      var accepted = false;
      try {
        accepted = onWrittenResult(outcome);
      } catch (_) {
        _emit(const BackendError('The answer could not be saved. Please try your question again.'));
      }
      if (accepted && typedGeneration == _typedInputGeneration && userGeneration == _userSeq) {
        _appendContext(buildLiveReferenceReplyCue(outcome), purpose: LiveTextPurpose.actionResult);
      }
      if (!_delegations.isClosed) _delegations.add(report);
    }());
  }

  bool _runTypedAction(
    String text,
    DelegationExecutor ex, {
    List<DelegationImage> attachedImages = const [],
    bool Function(WrittenResponse)? onWrittenResult,
  }) {
    final session = _session;
    if (_closed || session == null || session.closed) return false;
    final generation = _actionGeneration;
    final typedGeneration = _typedInputGeneration;
    _pendingDelegations++;
    _runningActions++;
    unawaited(() async {
      final DelegationReport report;
      try {
        report = await ex.execute(
          text,
          id: 'typed_${++_toolSeq}',
          attachedImages: attachedImages,
          writtenImageAnswer: onWrittenResult != null,
        );
      } finally {
        _pendingDelegations--;
        _runningActions--;
      }
      if (_closed || session.closed || !identical(_session, session) || generation != _actionGeneration) return;
      debugPrint('live typed action "$text": ${report.timingSummary()}');
      if (onWrittenResult != null) {
        final answer = report.answerText.trim();
        final failed = report.error != null || answer.isEmpty;
        final written = failed
            ? report.tools.isEmpty
                  ? 'I couldn’t analyze this attachment. Please try sending it again.'
                  : 'I couldn’t finish the attachment analysis. Review the recorded tool results before sending it again.'
            : answer;
        // The result must survive a missing/rejected live narration. Preserve
        // provider diagnostics in the report, never in the user's error text.
        final outcome = WrittenResponse(text: written, model: report.model, failed: failed);
        var accepted = false;
        try {
          accepted = onWrittenResult(outcome);
        } catch (_) {
          _emit(const BackendError('The attachment analysis could not be saved. Please try sending it again.'));
        }
        // The full analysis is already visible under its originating request.
        // A single bounded cue avoids staging a second copy through Live,
        // where a receipt alone does not guarantee response activation.
        if (accepted && typedGeneration == _typedInputGeneration) {
          _appendContext(buildLiveAttachmentReplyCue(outcome), purpose: LiveTextPurpose.actionResult);
        }
        if (!_delegations.isClosed) _delegations.add(report);
        return;
      }
      if (typedGeneration != _typedInputGeneration) {
        if (!_delegations.isClosed) _delegations.add(report);
        return;
      }
      if (ex.directControl && report.silentControl) {
        _appendContext('The user typed: "$text". The app did it. Say nothing about it.', channel: 'developer');
        _settleSilently();
        if (!_delegations.isClosed) _delegations.add(report);
        return;
      }
      _appendContext(
        'The user typed: "$text". The app processed the request. Result: ${report.resultText}\n'
        'Tell the user the outcome in one short sentence, exactly as reported; if it failed or was not done, '
        'say so plainly. Do not start another action for this request.',
        purpose: LiveTextPurpose.actionResult,
      );
      if (!_delegations.isClosed) _delegations.add(report);
    }());
    return true;
  }

  @override
  String? sendImage(Uint8List png, {String? note}) {
    // gpt-live context is text only; images are kept for delegations.
    _latestImage = DelegationImage(png: png, capturedAt: DateTime.now(), note: note);
    _offerPictures();
    return null;
  }

  String _screenMemory = '';

  /// Descriptions of older screenshots; delegations get them with the summary.
  @override
  void updateScreenMemory(String text) => _screenMemory = text.trim();

  /// Last screen size change, for every later delegation.
  String _screenResizedNote = '';

  @override
  void screenResized(int width, int height, String note) {
    final s = _session;
    _screenResizedNote = note;
    if (_closed || s == null || s.closed) return;
    unawaited(() async {
      await s.screen?.screenResized(width, height);
      if (_closed || s.closed || !identical(_session, s)) return;
      final frame = _seesVideo(s) ? s.screen?.screenFrameSize : null;
      if (frame != null) {
        _screenResizedNote =
            '$note Screen video frames are now ${frame.width} x ${frame.height} pixels; '
            'give screen positions in those pixels.';
      }
      final config = _config;
      if (config != null && textModel) _sendSessionTools(config, s);
      _appendContext(_screenResizedNote, channel: 'developer');
    }());
  }

  String? _delegationNote() {
    final recent = recentConversation?.call().trim() ?? '';
    final parts = [
      if (_summary != null && _summary!.trim().isNotEmpty) _summary!.trim(),
      if (recent.isNotEmpty) '$kRecentConversationNote\n$recent',
      if (_screenMemory.isNotEmpty) 'Earlier screens (described):\n$_screenMemory',
      if (_screenResizedNote.isNotEmpty) _screenResizedNote,
      if (_appliedWrittenContext.isNotEmpty && _guardCurrent(_appliedWrittenCurrent)) _appliedWrittenContext,
    ];
    return parts.isEmpty ? null : parts.join('\n\n');
  }

  @override
  void sendToolResult(String callId, String jsonOutput) {
    final c = _pendingTools.remove(callId);
    if (c != null && !c.isCompleted) c.complete(jsonOutput);
  }

  /// Stop / barge-in: gpt-live is full duplex and yields by itself when the
  /// user talks; locally we silence the remote track until the next turn.
  @override
  void cancelPendingTools() {
    _actionGeneration++;
    _controlAsked = false;
    _dropAck();
    final session = _session;
    if (session != null && !session.closed) {
      _retirePendingReply(requireFresh: true);
      _noticeVoiceRecovery();
    }
    if (_pendingApply != null) {
      _applyTimer?.cancel();
      final preparing = _preparing;
      if (preparing != null) unawaited(preparing.close());
      _finishApply(const ContextApplyResult(ContextApplyMethod.skipped, detail: 'stopped'));
    }
    _pendingAttachmentImages.clear();
    _executor?.cancelPending();
    _session?.contextDelivery?.cancelPending();
  }

  void _reportNativeCaptureFailure() {
    if (_closed || _nativeCaptureFailureReported) return;
    _nativeCaptureFailureReported = true;
    _emit(
      const BackendError(
        'Microphone capture could not be released safely. Your message and attachments are kept. Reconnect before trying again.',
        code: 'live_capture_release_failed',
        fatal: true,
      ),
    );
  }

  void _noticeVoiceRecovery({String reason = 'Stopped.'}) {
    if (_voiceRecoveryNoticeSent || _closed) return;
    _voiceRecoveryNoticeSent = true;
    _emit(
      BackendError(
        '$reason Voice input is paused. Choose Reconnect before speaking again, or send a typed message to prepare a fresh session.',
        code: 'live_voice_paused',
      ),
    );
  }

  @override
  void cancelResponse() {
    // Ordinary speech/typed barge-in only silences narration. Explicit Stop
    // uses cancelPendingTools, so an approval or new question keeps its task.
    // The caller heard the assistant: mute even when no turn is tracked as
    // open (turn events can lag the audio); the next turn unmutes.
    if (_assistantOpen || _player.isPlaying) _interrupted = true;
    _mute();
  }

  // ---- reply voice held until the user is quiet

  @override
  bool get keepsReplyTextOnBargeIn => true;

  @override
  bool get replyVoiceWaiting {
    final q = _heldReply;
    return q != null && q.player == null && !q.starting;
  }

  int get _quietMs => quietReplyPlayer == null ? 0 : (speakAfterQuietMs?.call() ?? 0);

  /// Whether a reply must not be heard yet: the user talks, or stopped less
  /// than [speakAfterQuietMs] ago.
  bool get _userStillTalking {
    final ms = _quietMs;
    if (ms <= 0) return false;
    if (_voiceActive || _userSpeaking) return true;
    final end = _voiceEndedAt;
    return end != null && DateTime.now().difference(end).inMilliseconds < ms;
  }

  void _holdReply() {
    _heldReply = _QuietReply();
    _rtc?.setSpeakerEnabled(false);
    debugPrint('gpt-live reply voice held until the user is quiet t=${DateTime.now().millisecondsSinceEpoch}');
    _quietTimer?.cancel();
    _quietTimer = Timer.periodic(const Duration(milliseconds: 100), (_) => _checkQuiet());
  }

  void _checkQuiet() {
    final q = _heldReply;
    if (q == null) return;
    if (q.player == null && !q.starting) {
      if (_userStillTalking) {
        // A reply the user talked over for this long is stale.
        if (DateTime.now().difference(q.since) > const Duration(seconds: 30)) _dropQuiet('stale');
        return;
      }
      q.starting = true;
      debugPrint('gpt-live held reply plays (${q.pendingMs} ms) t=${DateTime.now().millisecondsSinceEpoch}');
      unawaited(_startQuiet(q));
      return;
    }
    final p = q.player;
    if (p != null && !_assistantOpen && !p.isPlaying && !_player.clock.isPlaying) _dropQuiet('done');
  }

  Future<void> _startQuiet(_QuietReply q) async {
    PcmPlayer? p;
    try {
      p = await quietReplyPlayer!();
    } catch (e) {
      debugPrint('gpt-live held reply player failed: $e');
    }
    if (!identical(_heldReply, q) || p == null) {
      if (p != null) unawaited(p.close());
      if (identical(_heldReply, q)) _dropQuiet('no player');
      return;
    }
    q.player = p;
    q.onPlay = (pcm) {
      p!.write(pcm);
      _player.clock.onWrite(pcm);
    };
    q.flush();
  }

  /// Stops a held reply (barge-in, stop, close) and gives the WebRTC track
  /// back.
  void _dropQuiet(String why) {
    final q = _heldReply;
    if (q == null) return;
    _heldReply = null;
    _quietTimer?.cancel();
    _quietTimer = null;
    final p = q.player;
    // close() alone: stop() would spawn a warm player just to kill it.
    if (p != null) unawaited(p.close().catchError((Object _) {}));
    if (why != 'done') _player.clock.reset();
    if (!_speakerMuted) _rtc?.setSpeakerEnabled(true);
    debugPrint('gpt-live held reply ended ($why) t=${DateTime.now().millisecondsSinceEpoch}');
  }

  void _mute() {
    _speakerMuted = true;
    // A reply cut off or dropped is not heard later either; a merely muted
    // one (ack, action tag being read) keeps its held voice.
    if (_interrupted || _dropTurn) _dropQuiet('cut');
    _speaker(false, 'mute');
    _player.clock.reset();
  }

  bool get _dropping {
    final u = _dropUntil;
    return u != null && DateTime.now().isBefore(u);
  }

  /// "Stop": silence now and swallow the model's answer to it (full duplex,
  /// so there is nothing to cancel server-side; the model yields by itself).
  @override
  void stopAndDrop() {
    _dropQuiet('stop');
    _dropKey = _openUserKey;
    _dropUntil = DateTime.now().add(const Duration(seconds: 4));
    if (_assistantOpen) {
      _interrupted = true;
      _dropTurn = true;
    }
    _mute();
  }

  @override
  void setReplyHold(bool hold) {
    if (_replyHeld == hold) return;
    _replyHeld = hold;
    if (!hold && _assistantOpen && _speakerMuted && !_interrupted && !_dropTurn && !_ackHeld) {
      _speakerMuted = false;
      _speaker(true, 'hold released');
    }
  }

  /// Remote track on/off, logged with wall-clock ms (barge-in timing in QA).
  void _speaker(bool on, String why) {
    // A held reply plays locally; the live track stays off meanwhile.
    _rtc?.setSpeakerEnabled(on && _heldReply == null);
    debugPrint('gpt-live speaker ${on ? 'on' : 'off'} ($why) t=${DateTime.now().millisecondsSinceEpoch}');
  }

  // ------------------------------------------------------- managed audio

  @override
  Future<MicStream> openManagedMic() async {
    if (_nativeCaptureReleaseFailed) {
      throw StateError('Microphone capture release is unconfirmed. Reconnect before trying again.');
    }
    final m = _ManagedMic(this);
    _mics.add(m);
    // Opening the observation stream must preserve the current PTT/mute gate,
    // including a release while native capture is asynchronously resuming.
    try {
      // Resume may need a new native stream after exclusive held capture.
      // Do not report an open managed mic before that operation completes.
      await _rtc?.setCaptureSuspended(_captureSuspended);
      return m;
    } catch (_) {
      await m.close();
      rethrow;
    }
  }

  @override
  PcmPlayer get managedPlayer => _player;

  @override
  void setInputEnabled(bool enabled) {
    _inputEnabled = enabled;
    _rtc?.setMicEnabled(enabled && !_discardRetiredReplies);
    if (enabled && _discardRetiredReplies) _noticeVoiceRecovery();
  }

  @override
  Future<void> setCaptureSuspended(bool suspended) async {
    if (_nativeCaptureReleaseFailed) {
      // Cleanup may request resume after a failed hold. Keep capture paused;
      // another hold cannot turn cleared native references into proof of release.
      if (suspended) {
        throw StateError('Microphone capture release is unconfirmed. Reconnect before trying again.');
      }
      return;
    }
    _captureSuspended = suspended;
    // Update the desired state synchronously. Sessions created during the
    // await inherit it before createOffer and cannot reacquire the device.
    try {
      await Future.wait([for (final session in _sessions.toList()) session.rtc.setCaptureSuspended(suspended)]);
    } catch (_) {
      if (suspended) {
        _nativeCaptureReleaseFailed = true;
        _retirePendingReply(requireFresh: true);
        _applyTimer?.cancel();
        _finishApply(
          const ContextApplyResult(ContextApplyMethod.skipped, detail: 'native capture release unconfirmed'),
        );
        _reportNativeCaptureFailure();
      }
      rethrow;
    }
  }

  void _micClosed(_ManagedMic m) {
    _mics.remove(m);
    if (_mics.isEmpty) setInputEnabled(false);
  }

  // ----------------------------------------------------------------- close

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _retirePendingReply();
    _executor?.cancelPending();
    _ackTimer?.cancel();
    _spokenTimer?.cancel();
    _closeTimer?.cancel();
    _dropQuiet('closed');
    _renewalTimer?.cancel();
    _applyTimer?.cancel();
    _finishApply(const ContextApplyResult(ContextApplyMethod.skipped, detail: 'closed'));
    for (final c in _pendingTools.values) {
      if (!c.isCompleted) c.complete('{"ok":false,"error":"session closed"}');
    }
    _pendingTools.clear();
    await Future.wait([for (final session in _sessions.toList()) session.close()]);
    _delegationModel?.close();
    for (final m in _mics.toList()) {
      await m.close();
    }
    _player.clock.dispose();
    await _events.close();
    await _delegations.close();
  }
}

class _LivePendingReply {
  _LivePendingReply(this.session, {required this.canAssociate});
  final _LiveSession session;
  bool canAssociate;
  bool accepted = false;
  bool responding = false;
  String? turnId;
  DateTime? deadline;
  DateTime? completeBy;
  Timer? timer;
}

class _LiveContextApply {
  const _LiveContextApply({
    required this.summary,
    required this.recent,
    required this.written,
    this.isCurrent,
    this.canApply,
    this.owner,
  });
  final String summary;
  final String? recent;
  final String written;
  final bool Function()? isCurrent;
  final bool Function()? canApply;
  final Object? owner;
}

// ------------------------------------------------------------------ helpers

/// The actions GPT-Live wrote into one reply, carried out one after another.
class _SpokenRun {
  _SpokenRun(this.session, this.generation);
  final _LiveSession session;
  final int generation;
  Future<void> chain = Future.value();
  int seen = 0, open = 0;
  String? error;

  /// When the last action started; the next one keeps its gap from it.
  DateTime? lastStart;
}

/// One gpt-live call: WebRTC media plus its sideband socket.
class _LiveSession {
  _LiveSession(this.rtc, this.model, this.voice, {this.usesApi = false})
    : controlSource = rtc is LiveRtcEventSource ? rtc as LiveRtcEventSource : null;
  final LiveRtcEventSource? controlSource;
  final LiveRtcTransport rtc;
  final String model;
  String voice;

  /// Uses the `live/sessions` protocol ([api] once its sideband is open).
  final bool usesApi;
  LiveApiSocket? api;

  /// Opened with the API key instead of the login.
  bool byKey = false;

  /// Set when this call has a video line for the screen that the server uses.
  LiveRtcScreenVideo? screen;

  /// GPT-Live was told to write pointer and keyboard actions itself.
  bool writesActions = false;

  /// [screen] is being sent.
  bool screenShared = false;

  /// Sharing [screen] failed: the model inside sees no video and needs
  /// screenshots again.
  bool screenLost = false;
  RealtimeSocket? ws;
  LiveContextDeliveryQueue? contextDelivery;
  final delegationIds = <String>{};
  StreamSubscription<String>? sub;
  StreamSubscription<String>? controlSub;
  bool connectionLost = false;
  String? callId;

  /// What the server reports it uses.
  String? eagerness;
  final started = Completer<void>();
  bool closed = false;
  void Function()? onClosed;
  Future<void>? _closing;

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    closed = true;
    if (!started.isCompleted) started.complete();
    contextDelivery?.close();
    // Native release must begin even if a socket's close handshake is held.
    // Observe each eager future immediately, and join all cleanup before the
    // session relinquishes ownership. Capture-suspension errors are latched
    // separately by the backend before any replacement is allowed.
    Future<void> attempt(Future<void> Function() operation) async {
      try {
        await operation();
      } catch (_) {}
    }

    final nativeClosed = attempt(rtc.close);
    try {
      ws?.send(jsonEncode({'type': 'session.close'}));
    } catch (_) {}
    await attempt(() async {
      await sub?.cancel();
    });
    await attempt(() async {
      await controlSub?.cancel();
    });
    await attempt(() async {
      await ws?.close();
    });
    await nativeClosed;
    onClosed?.call();
  }
}

/// Reply audio waiting for the user to be quiet, then fed to a player.
class _QuietReply {
  final since = DateTime.now();
  final _pending = <Uint8List>[];
  bool starting = false;
  PcmPlayer? player;
  void Function(Uint8List pcm)? onPlay;

  int get pendingMs => _pending.fold(0, (n, c) => n + pcmDurationMs(c.length));

  void add(Uint8List pcm) {
    final play = onPlay;
    if (play == null) {
      _pending.add(pcm);
    } else {
      play(pcm);
    }
  }

  void flush() {
    final play = onPlay;
    if (play == null) return;
    for (final c in _pending) {
      play(c);
    }
    _pending.clear();
  }
}

/// Sparse PCM store keyed by session milliseconds (200 ms frames).
class _PcmTimeline {
  _PcmTimeline({required this.maxMs});
  final int maxMs;
  final SplayTreeMap<int, Uint8List> _frames = SplayTreeMap();

  void clear() => _frames.clear();

  void add(int startMs, Uint8List pcm) {
    _frames[startMs] = pcm;
    final cutoff = startMs - maxMs;
    while (_frames.isNotEmpty && _frames.firstKey()! < cutoff) {
      _frames.remove(_frames.firstKey());
    }
  }

  /// PCM for [fromMs, toMs); gaps are filled with silence.
  Uint8List slice(int fromMs, int toMs) {
    if (toMs <= fromMs) return Uint8List(0);
    final bpm = kVoiceBytesPerSecond ~/ 1000; // 48 bytes per ms
    final out = Uint8List((toMs - fromMs) * bpm);
    for (final e in _frames.entries) {
      final s = e.key, pcm = e.value;
      final end = s + pcmDurationMs(pcm.length);
      if (end <= fromMs || s >= toMs) continue;
      final a = (fromMs > s ? fromMs : s), b = (toMs < end ? toMs : end);
      out.setRange((a - fromMs) * bpm, (b - fromMs) * bpm, pcm, (a - s) * bpm);
    }
    return out;
  }
}

/// The server's echo of what the WebRTC mic sent, in 20 ms chunks.
class _ManagedMic implements MicStream {
  _ManagedMic(this._owner);
  final LiveWebRtcBackend _owner;
  final _chunks = StreamController<Uint8List>.broadcast();
  final _level = ValueNotifier<double>(0);
  bool _closed = false;

  void push(Uint8List c) {
    if (_closed) return;
    final target = rmsToMeter(pcm16Rms(c));
    _level.value = target > _level.value ? target : _level.value * 0.85 + target * 0.15;
    _chunks.add(c);
  }

  @override
  Stream<Uint8List> get chunks => _chunks.stream;
  @override
  ValueListenable<double> get level => _level;

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _owner._micClosed(this);
    await _chunks.close();
    _level.dispose();
  }
}

/// WebRTC already plays the reply; this only tracks levels / audibility of
/// the [AssistantAudioDelta] stream for the orb and barge-in logic.
class _ManagedPlayer implements PcmPlayer {
  _ManagedPlayer(this._owner);
  final LiveWebRtcBackend _owner;
  final clock = PlaybackClock(outputLatency: const Duration(milliseconds: 120));

  @override
  void write(Uint8List pcm16) {
    if (!_owner._speakerMuted) clock.onWrite(pcm16);
  }

  @override
  Future<void> stop() async => clock.reset();
  @override
  bool get isPlaying => clock.isPlaying;
  @override
  ValueListenable<double> get level => clock.level;
  @override
  Future<void> close() async => clock.reset();
}
