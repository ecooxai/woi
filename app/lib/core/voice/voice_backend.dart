import 'dart:async';
import 'dart:typed_data';

import '../../platform/audio_io.dart';
import '../auth/auth.dart';
import '../context/audio_retention.dart';
import '../context/context_manager.dart';
import '../responses/request_timing.dart';

/// Audio format used everywhere between the app and the voice backend:
/// signed 16-bit little-endian PCM, 24 kHz, mono.
const int kVoiceSampleRate = 24000;
const int kVoiceBytesPerSecond = kVoiceSampleRate * 2;

/// A function the model may call. [parameters] is a JSON-schema object.
class ToolSpec {
  const ToolSpec({required this.name, required this.description, required this.parameters});

  final String name;
  final String description;
  final Map<String, Object?> parameters;

  /// OpenAI-realtime style `session.tools[]` entry.
  Map<String, Object?> toJson() => {
    'type': 'function',
    'name': name,
    'description': description,
    'parameters': parameters,
  };
}

/// Everything a backend needs to open a live session.
class SessionConfig {
  const SessionConfig({
    required this.model,
    required this.voice,
    required this.instructions,
    this.tools = const [],
    this.credentials,
    this.priorContext,
    this.recentContext,
    this.currentContext,
    this.retainedUserAudio,
    this.environment,
    this.pinnedNote,
    this.phone = false,
  });

  final String model;
  final String voice;
  final String instructions;
  final List<ToolSpec> tools;
  final Credentials? credentials;

  /// Summary of earlier (compacted) conversation, to be injected on
  /// (re)connect so the model keeps long-term context.
  final String? priorContext;

  /// Text of the turns after [priorContext] (still verbatim in the
  /// conversation). Backends that cannot replay items (gpt-live) put it in
  /// the startup instructions.
  final String? recentContext;

  /// [priorContext] and [recentContext] as they are now, for a backend that
  /// reconnects by itself during a session.
  final ({String? summary, String? recent}) Function()? currentContext;

  /// Snapshot of the five retained user recordings, read lazily on direct
  /// Realtime (re)connect. Text-only backends use [recentContext] transcripts.
  /// Files remain owned by chat history and are never deleted during replay.
  final List<RetainedUserAudio> Function()? retainedUserAudio;

  /// Real user name, \$HOME and workspace dir, for prompts of models that
  /// run tools (so they never invent paths like /home/oai).
  final String? environment;

  /// The conversation note, pinned in the context every turn (never
  /// compacted). See [PinnedNoteSync] for how backends keep it current.
  final String? pinnedNote;

  /// Woi runs on a phone: a screenshot there steps Woi aside, so tools must
  /// not capture the screen speculatively.
  final bool phone;
}

/// A backend that can stream the screen to the model as video.
abstract interface class ScreenVideoBackend {
  /// Whether the model is getting the screen right now.
  bool get sendsScreenVideo;

  /// Whether the model sees the screen as video, also while the call's video
  /// starts: a screenshot would only show it the same again.
  bool get seesScreenVideo;
}

/// Events emitted by a [VoiceBackend].
sealed class BackendEvent {
  const BackendEvent();
}

/// Partial user transcript. [itemId] names the user turn it belongs to (the
/// conversation item id in direct mode, a client turn key for gpt-live); the
/// pipeline uses it to keep words, screenshot and audio in one message even
/// when the transcription arrives after the assistant started replying.
class UserTranscriptDelta extends BackendEvent {
  const UserTranscriptDelta(this.text, {this.itemId});
  final String text;
  final String? itemId;
}

/// Final user transcript (replaces the partial text); see [UserTranscriptDelta].
class UserTranscriptDone extends BackendEvent {
  const UserTranscriptDone(this.text, {this.itemId, this.noSpeech = false});
  final String text;
  final String? itemId;

  /// The server saw no user turn for [itemId] (a local VAD false start); an
  /// empty message without a screenshot may be dropped.
  final bool noSpeech;
}

class AssistantTranscriptDelta extends BackendEvent {
  const AssistantTranscriptDelta(this.text);
  final String text;
}

class AssistantTranscriptDone extends BackendEvent {
  const AssistantTranscriptDone(this.text);
  final String text;
}

/// A chunk of assistant speech, PCM16 24 kHz mono.
class AssistantAudioDelta extends BackendEvent {
  const AssistantAudioDelta(this.pcm16, {this.held = false});
  final Uint8List pcm16;

  /// For the message only: the backend plays it itself later (GPT-Live
  /// holds its voice until the user is quiet).
  final bool held;
}

/// [ToolCall.caller] of a step the app took by itself, without a model.
const kToolCallerApp = 'Woi';

class ToolCall extends BackendEvent {
  const ToolCall(this.callId, this.name, this.argsJson, {this.caller, this.request});
  final String callId;
  final String name;
  final String argsJson;

  /// Who chose this call: a model, or [kToolCallerApp]. Null means the voice
  /// model of the session.
  final String? caller;

  /// The model request that led to this call, up to the complete call.
  final RequestTiming? request;
}

/// A web search the text model runs on the server by itself: sent when it
/// starts and again, with the same [id], when it ends.
class HostedSearch extends BackendEvent {
  const HostedSearch(this.id, {this.query = '', this.model, this.done = false, this.ok = true, this.request});
  final String id;
  final String query;
  final String? model;

  /// The model request that led to this search.
  final RequestTiming? request;
  final bool done, ok;
}

/// The written answer of such searches with the pages it cites.
class HostedSearchAnswer extends BackendEvent {
  const HostedSearchAnswer(
    this.text, {
    required this.sources,
    this.query = '',
    this.model,
    this.duration,
    this.request,
  });
  final String text;
  final List<Map<String, String>> sources;
  final String query;
  final String? model;
  final Duration? duration;

  /// The model request that wrote this answer, up to the complete text.
  final RequestTiming? request;
}

class Usage extends BackendEvent {
  const Usage(this.inputTokens, this.outputTokens, this.totalContextTokens);
  final int inputTokens;
  final int outputTokens;
  final int totalContextTokens;
}

/// The user started talking. A repeated [itemId] continues that turn (e.g.
/// a short pause the server treats as one turn) instead of opening a new one.
class SpeechStarted extends BackendEvent {
  const SpeechStarted({this.itemId, this.deferred = false});
  final String? itemId;

  /// The server started a turn while Woi was speaking but neither cut Woi
  /// off nor will answer it by itself: the pipeline decides
  /// ([VoiceBackend.acceptTurn] to interrupt, [VoiceBackend.dropEchoTurn]
  /// for echo).
  final bool deferred;
}

class SpeechStopped extends BackendEvent {
  const SpeechStopped({this.itemId});
  final String? itemId;
}

/// [BackendError.code] of an idle session whose connection dropped ([VoiceBackend.setIdle]).
const String kIdleClosedCode = 'idle_closed';

class BackendError extends BackendEvent {
  const BackendError(this.message, {this.code, this.fatal = false});
  final String message;
  final String? code;
  final bool fatal;
}

/// The live session's history nears a fixed limit of the service: compact the
/// conversation in the background, then continue in a new session
/// ([LiveContextSync.applySummary]).
class SessionHistoryLarge extends BackendEvent {
  const SessionHistoryLarge();
}

class ResponseDone extends BackendEvent {
  const ResponseDone({this.cancelled = false});
  final bool cancelled;
}

/// A completed typed analysis, separate from any optional spoken response.
/// Provider diagnostics stay out of [text]; failures give a safe retry message.
class WrittenResponse {
  const WrittenResponse({required this.text, required this.model, this.failed = false});
  final String text;
  final String model;
  final bool failed;
}

/// A realtime speech-to-speech session (OpenAI-realtime style).
///
/// Implementations: [MockVoiceBackend] today; a WebSocket backend later.
/// After [sendToolResult] the backend is expected to continue the response
/// (i.e. issue `response.create` itself).
abstract class VoiceBackend {
  Stream<BackendEvent> get events;

  /// Whether the backend detects speech itself and emits [SpeechStarted] /
  /// [SpeechStopped]. When false the turn pipeline runs a local energy VAD.
  bool get hasServerVad => true;

  /// How [ContextManager] measures this backend's context.
  ContextAccounting get contextAccounting => ContextAccounting.usage;

  /// Work in flight that will still produce events (a response being
  /// generated, a delegation or tool running). While true the pipeline keeps
  /// showing "Thinking…" however long it takes.
  bool get busy => false;

  /// A retired live call cannot safely receive another spoken request.
  /// Reconnect, or let the next typed input prepare a fresh call.
  bool get voiceInputNeedsReconnect => false;

  /// The reply's voice waits until the user is quiet (nothing heard yet):
  /// speaking on is not a barge-in, the reply text keeps streaming.
  bool get replyVoiceWaiting => false;

  /// Full duplex (GPT-Live): talking over a reply only mutes its voice; its
  /// text keeps streaming and the next reply's text is not held back.
  bool get keepsReplyTextOnBargeIn => false;

  Future<void> connect(SessionConfig config);

  /// Continuous microphone audio, PCM16 24 kHz mono.
  void sendAudio(Uint8List pcm16);

  /// [bufferedMs] of audio captured before the session was ready follow
  /// right away (oldest first). A server-VAD backend widens its turn start
  /// so the first turn reaches back to the start of that audio: on a quiet
  /// mic the VAD fires late, and the first words would be lost.
  /// [firstVoicedMs]: where speech starts in that audio; the widened start
  /// reaches back no further than just before it.
  void beginPreConnectFlush(int bufferedMs, {int? firstVoicedMs}) {}

  /// The first utterance of the flushed audio is over (a pause the server
  /// VAD ends a turn on followed it): later turns, even inside the same
  /// flush, get the normal turn start again, so they cannot reach back into
  /// the first one.
  void endPreConnectFirstTurn() {}

  /// While idle (the assistant panel closed, mic off, session kept warm) no
  /// audio is sent and a dropped connection is not re-established: the
  /// backend emits a fatal [BackendError] with code [kIdleClosedCode]
  /// instead, and the next activation connects again.
  void setIdle(bool idle) {}

  void sendText(String text);

  /// Prepare saved written analysis before accepting a new typed request.
  /// Backends that already share complete chat context need no preparation.
  /// False leaves the new request unsent and retryable. The owner guard must
  /// still hold when a prepared context becomes active, not only on return.
  FutureOr<bool> prepareTypedInputContext({
    required String writtenContext,
    required String recentContext,
    required bool Function() isCurrent,
  }) => true;

  /// Whether this ordinary typed input should answer from an explicit saved
  /// analysis. Action/media routes remain the backend's existing decision.
  bool usesWrittenReferenceAnswer(String text, {required String referenceText}) => false;

  /// Backends with a separate typed analysis may publish its written outcome.
  /// The caller owns the request/conversation identity and must reject late or
  /// duplicate callbacks. Returning true confirms a visible written outcome;
  /// false suppresses any acknowledgement of saving it. Other backends keep
  /// their ordinary transcript route.
  void sendTextWithWrittenResult(
    String text, {
    required bool Function(WrittenResponse) onResult,
    String? referenceText,
    bool Function()? isReferenceCurrent,
  }) {
    sendText(text);
  }

  /// Adds a screenshot to the model context. Returns the id of the context
  /// item that holds it when the backend can later [replaceImage] it.
  String? sendImage(Uint8List png, {String? note});

  /// Replaces the screenshot item [itemId] with a smaller copy ([png]) or a
  /// text description ([text]), between responses. Returns the new item id,
  /// or null if not supported / the item is gone.
  Future<String?> replaceImage(String itemId, {Uint8List? png, String? text}) async => null;

  /// Descriptions of earlier screenshots that left the context (for
  /// backends whose model context is text only and that delegate actions).
  void updateScreenMemory(String text) {}

  /// The screen is now [width] x [height] pixels: [note] tells the model so
  /// (positions it saw before no longer hold).
  void screenResized(int width, int height, String note) {}

  void sendToolResult(String callId, String jsonOutput);

  void cancelResponse();

  /// Explicit Stop must also cancel queued tools when no audio is playing.
  /// Backends with a local tool executor override this independently of audio.
  void cancelPendingTools() {}

  /// Local playback was paused ([paused] true) or resumed from the same
  /// point: a later truncation uses the position heard before the pause.
  void playbackPaused(bool paused) {}

  /// The user asked to stop ("stop", "cancel", "never mind"): cancel what is
  /// playing and drop the reply the model makes to that request (no spoken
  /// acknowledgement, no delegated action).
  void stopAndDrop() => cancelResponse();

  /// A user turn was Woi's own voice heard back (echo): drop the reply to it
  /// like [stopAndDrop], forget the turn ([itemId], the server's user item)
  /// and close the tool calls its reply made ([callIds]) without running
  /// them or asking for another reply.
  void dropEchoTurn({String? itemId, List<String> callIds = const []}) => stopAndDrop();

  /// The input audio of user turn [itemId] exactly as the server took it
  /// (from its speech start, prefix padding included, to its speech end), or
  /// null when unknown. The local clip of a turn starts when the server's
  /// speech start arrives, which can be seconds after the speech began.
  Uint8List? turnAudio(String? itemId) => null;

  /// How far (ms, smoothed) the server's turn detection runs behind the audio
  /// sent: a slow uplink queues the audio (and large images block it), so
  /// every reply comes that much later. Null when unknown.
  int? get uplinkLagMs => null;

  /// A [SpeechStarted.deferred] turn is the user after all: it gets a reply
  /// once it ends (the caller interrupts Woi with [cancelResponse]).
  void acceptTurn() {}

  /// While held, the next reply must not become audible (the pipeline is
  /// still deciding whether the user's interruption was just "stop").
  /// Backends that play audio themselves implement this; for PCM backends the
  /// pipeline buffers instead.
  void setReplyHold(bool hold) {}

  Future<void> close();
}

/// Optional capability of a [VoiceBackend] that owns the audio devices itself
/// (e.g. WebRTC capturing the mic and playing the reply with built-in echo
/// cancellation). The pipeline must then not open its own mic or play
/// [AssistantAudioDelta] on a platform player: it uses [openManagedMic] (for
/// levels and utterance clips) and [managedPlayer] (whose `write` only feeds
/// levels / `isPlaying`; the audio is already audible). [VoiceBackend.sendAudio]
/// is ignored by such backends.
abstract interface class ManagedAudioBackend {
  /// What the backend actually captures (PCM16 24 kHz mono) plus its level.
  Future<MicStream> openManagedMic();

  PcmPlayer get managedPlayer;

  /// Gates the outgoing mic (push-to-talk / mute).
  void setInputEnabled(bool enabled);

  /// Gives the native microphone to an explicit recorder. Unlike input
  /// muting, this must await capture release, including reconnecting sessions.
  /// The state persists through all sessions until it is explicitly lifted.
  Future<void> setCaptureSuspended(bool suspended);
}
