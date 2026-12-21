import 'dart:async';

export 'clipboard/app_clipboard.dart';
export 'prompts.dart';

import 'dart:convert';
import 'dart:math' show max, min;
import 'dart:ui' show AppLifecycleState;

import 'package:flutter/foundation.dart';

import 'dart:io';

import '../platform/platform_services.dart';
import '../tools/builtin_tools.dart';
import '../platform/audio_io.dart';
import '../platform/camera.dart';
import '../platform/clipboard_access.dart';
import '../platform/media_capture.dart';
import '../platform/input_control.dart' show PasteKeysInput;
import '../platform/media_viewer.dart';
import '../tools/confirmation.dart';
import '../tools/app_tools.dart';
import '../tools/media_tools.dart';
import '../tools/note_tools.dart';
import '../tools/send_keys_tool.dart';
import '../tools/clipboard_tool.dart';
import '../tools/tool_registry.dart';
import '../tools/web_tools.dart';
import '../tools/image_tools.dart';
import '../tools/pointer_tools.dart';
import 'app_actions.dart';
import 'clipboard/clipboard_history.dart';
import 'background/chat_tasks.dart';
import 'pointer/luna_pointer_delegate.dart';
import 'images/image_generation.dart';
import 'images/generated_image_context.dart';
import 'auth/auth.dart';
import 'auth/pkce_login.dart';
import 'lab/model_click_lab.dart';
import 'lab/model_click_lab_backend.dart';
import 'context/audio_retention.dart';
import 'context/compressor.dart';
import 'context/context_manager.dart';
import 'context/image_tiers.dart';
import 'context/responses_compressor.dart';
import 'agents/agent_runs.dart';
import 'agents/luna_tool_executor.dart';
import 'agents/planner_runs.dart';
import 'delegate/delegate_backend.dart';
import 'delegate/responses_delegate.dart';
import 'edits/edit_review.dart';
import 'media/audio_describer.dart';
import 'media/held_audio_recorder.dart';
import 'media/media_context.dart';
import 'models/message.dart';
import 'models/model_catalog.dart';
import 'notes/note.dart';
import 'notes/note_controller.dart';
import 'notes/note_store.dart';
import 'notes/pinned_note.dart';
import 'audio/resample.dart';
import 'audio/stop_word_spotter.dart';
import 'pipeline/turn_pipeline.dart';
import 'prompts.dart';
import 'responses/responses_client.dart';
import 'responses/reasoning.dart';
import 'settings/settings.dart';
import 'search/web_search.dart';
import 'storage/history_store.dart';
import 'terminal/terminal_hub.dart';
import 'usage/codex_usage.dart';
import 'usage/model_guard.dart';
import 'util/usage_limit.dart';
import 'vision/click_locator.dart';
import 'voice/delegation_executor.dart';
import 'voice/backend_factory.dart';
import 'voice/pinned_context.dart';
import 'voice/voice_backend.dart';

/// Owns the long-lived services and exposes app-level actions to the UI.
class AppController extends ChangeNotifier {
  AppController({
    required this.platform,
    required this.confirmations,
    VoiceBackend Function()? backendFactory,
    Compressor? compressor,
    DelegateBackend? delegate,
    CodexAuthManager? authManager,
    CodexUsage? usage,
    ResponsesClient? pointerClient,
    this._toolAgentClientFactory,
    this._modelCatalogLoader,
  }) : _pointerClientOverride = pointerClient,
       _usageOverride = usage,
       _backendOverride = backendFactory,
       _compressorOverride = compressor,
       _delegateOverride = delegate,
       authManager = authManager ?? CodexAuthManager(path: platform.authPath);

  final PlatformServices platform;
  final ConfirmationService confirmations;
  final VoiceBackend Function()? _backendOverride;
  final Compressor? _compressorOverride;
  final DelegateBackend? _delegateOverride;
  final CodexUsage? _usageOverride;
  final ResponsesClient? _pointerClientOverride;
  final ResponsesClient Function()? _toolAgentClientFactory;
  final ModelCatalogLoader? _modelCatalogLoader;

  /// Durable actual worker runs, shared by the assistant panel and full app.
  late final AgentRunStore agents = AgentRunStore(path: '${platform.paths.dataDir}/agent_runs');
  late final AgentPlannerRuns _plannerAgents = AgentPlannerRuns(
    store: agents,
    conversationId: () => _ready ? pipeline.conversation.id : '',
  );
  late final LunaToolExecutor _toolAgents = LunaToolExecutor(
    store: agents,
    clientFactory:
        _toolAgentClientFactory ??
        () => ResponsesClient(credentials: credentials, reuseConnections: true, timeout: const Duration(seconds: 60)),
    conversationId: () => _ready ? pipeline.conversation.id : '',
    sessionIdentity: () => _ready ? '${identityHashCode(pipeline.backend)}' : '',
    pointerEnabled: () => _pointerAgent,
    enabled: () => _settings.textModelEnabled,
    workModel: () => _textWorker,
  );

  /// Codex login (~/.codex/auth.json) with refresh-near-expiry.
  final CodexAuthManager authManager;

  ModelClickLab? _modelClickLab;

  /// Isolated benchmark host; it never receives conversation history or uses
  /// the live assistant's pointer delegate. The desktop app serves it from
  /// launch; Advanced opens it in the browser.
  ModelClickLab get modelClickLab => _modelClickLab ??= ModelClickLab(
    backend: AppModelClickLabBackend(
      credentials: (mode) => resolveCredentials(mode, _settings.apiKey, manager: authManager),
      settings: () => _settings,
      evidenceDirectory: Directory('${platform.paths.dataDir}/model_click_lab'),
    ),
    opener: platform.urlOpener ?? defaultUrlOpener(),
  );

  /// Serves the click lab at its local address from launch (desktop); a
  /// failure is only logged.
  Future<void> serveModelClickLab() async {
    try {
      debugPrint('model click lab: ${await modelClickLab.serve()}');
    } catch (e) {
      debugPrint('model click lab: $e');
    }
  }

  /// Responses API (compression + delegation) with the current credentials.
  late final ResponsesClient responses = ResponsesClient(credentials: credentials);
  late final WebSearchService webSearch = WebSearchService(
    client: responses,
    model: () => delegationChoice.model,
    effort: () => _settings.textReasoningEffort,
  );
  late final ImageGenerationClient imageGeneration = ImageGenerationClient(credentials: credentials);
  late final BackgroundChatTasks backgroundTasks = BackgroundChatTasks(
    images: imageGeneration,
    search: webSearch,
    history: history,
    currentConversation: () => pipeline.conversation,
    onChanged: (conversation) {
      if (_ready) pipeline.backgroundConversationChanged(conversation);
    },
    onImageCompleted: (conversation, message) async {
      if (_ready) await pipeline.generatedImageCompleted(conversation, message);
    },
  );

  Future<Map<String, Object?>> generateImage(
    String prompt, {
    String? size,
    String action = 'generate',
    String? sourceMessageId,
  }) => backgroundTasks.generateImage(
    prompt: prompt,
    model: _settings.imageModel,
    quality: _settings.imageQuality,
    textModel: delegationChoice.model,
    size: size ?? _settings.imageSize,
    outputFormat: _settings.imageFormat,
    action: action,
    sourceMessageId: sourceMessageId,
  );
  late final Compressor compressor = _compressorOverride ?? ResponsesCompressor(responses);
  late final DelegateBackend delegate = GuardedDelegate(
    _delegateOverride ??
        ResponsesDelegate(
          responses,
          tools: () => tools,
          latestScreenshot: () => toolEnv.lastScreenshot?.png,
          imageContext: () async => [
            for (final item in await recentGeneratedImageContext(pipeline.conversation)) item.image,
          ],
          environment: environmentNote,
          cancellationEpoch: () => _delegateCancellationEpoch,
          // A live model that clicks itself is the only one that picks points.
          alsoExcluded: () => _settings.livePointerActive && _settings.livePointerControl == LivePointerControl.liveOnly
              ? kPointerKeyboardTools
              : _settings.liveModelClicks
              ? const {'control_pointer', 'click_screen', 'move_pointer', 'drag_pointer'}
              : _pointerAgent
              ? const {'click_screen', 'move_pointer'}
              : const {},
          reasoningEffortProvider: () => _settings.textReasoningEffort,
        ),
    _guard,
    onChoice: (c) {
      if (c.downgraded) debugPrint('delegation: ${c.reason}');
    },
  );

  /// ChatGPT/Codex rate-limit windows (5 h + week), from response headers
  /// and the usage endpoint (at launch, then every 10 min while active).
  late final CodexUsage usage = _usageOverride ?? CodexUsage(credentials: credentials);

  ModelChoice _guard(String selected) =>
      guardModel(selected, usage.snapshot, thresholdPercent: _settings.usageGuardPercent);

  /// The model compaction (and screenshot descriptions) actually use, with
  /// the reason when the usage guard overrides the selected one.
  ModelChoice get compactionChoice => _guard(_settings.compressionModel);

  /// The model `delegate_task` actually uses (see [compactionChoice]).
  ModelChoice get delegationChoice => _guard(_settings.delegateModel);

  /// The selected text model with the user's thinking level: it does the
  /// delegated tasks, web searches and (when on) the pointer actions.
  WorkModel get _textWorker {
    final model = delegationChoice.model;
    return (model: model, effort: supportedEffort(model, _settings.textReasoningEffort));
  }

  /// Whether the text model does the pointer actions in the session that is
  /// running, which after a fallback is not the one in Settings.
  bool get _pointerAgent => _settings.copyWith(backendMode: activeBackendMode).lunaPointerActive;

  /// The model that does [tool] when [caller] calls it, and its thinking
  /// level (null for the voice models, which have none).
  WorkModel _toolModel(String tool, String? caller) {
    final pointer = tool == 'control_pointer' || (_pointerAgent && const {'click_screen', 'move_pointer'}.contains(tool));
    if (pointer || const {'web_search', 'delegate_task'}.contains(tool)) return _textWorker;
    if (caller == null || caller == kToolCallerApp) return (model: caller ?? activeVoiceModel, effort: null);
    return (model: caller, effort: supportedEffort(caller, _settings.textReasoningEffort));
  }

  late final LunaPointerDelegate pointerDelegate = LunaPointerDelegate(
    model: () => _textWorker.model,
    effort: () => _settings.textReasoningEffort,
    userText: () => _ready ? pipeline.latestUserText : null,
    client:
        _pointerClientOverride ??
        ResponsesClient(credentials: credentials, reuseConnections: true, timeout: const Duration(seconds: 45)),
    capture: () =>
        platform.screen.capture(scale: _settings.screenshotScale, jpegQuality: _settings.screenshotJpegQuality),
    input: platform.input,
    enabled: () => _pointerAgent,
    onScreenshot: (shot, callId) async {
      toolEnv.lastScreenshot = shot;
      if (_ready) {
        await pipeline.attachScreenshot(
          shot,
          note: 'Pointer control screenshot',
          meta: {if (callId.isNotEmpty) 'pointerCallId': callId},
        );
      }
    },
  );

  int _delegateCancellationEpoch = 0;
  int _inputCancellationEpoch = 0;

  void _interruptTools() {
    _delegateCancellationEpoch++;
    agents.cancelAll();
    review.rejectAll();
    _interruptPointerControl();
  }

  void _interruptPointerControl() {
    _inputCancellationEpoch++;
    pointerDelegate.cancelPending();
    // Existing native target reset cancels any active input lease too (the
    // pointer feedback may already have begun).
    unawaited(platform.input.rememberTargetWindow().catchError((Object _) {}));
  }

  /// click_screen `target` resolution: the accessibility tree first (exact,
  /// ~0.2 s), then the text model on a full-resolution capture (~2 s; the
  /// realtime models see screenshots at ~512 px and miss by ~60 px). QA:
  /// WOI_CLICK_LOCATOR=off | element | vision.
  ClickLocator? _clickLocator() {
    final mode = Platform.environment['WOI_CLICK_LOCATOR'] ?? 'auto';
    if (mode == 'off') return null;
    final els = platform.elements;
    return ChainLocator([
      if (els != null && mode != 'vision') ElementLocator(els),
      if (mode != 'element')
        VisionLocator(
          client: responses,
          screen: platform.screen,
          model: () => _textWorker.model,
          effort: () => _settings.textReasoningEffort,
          enabled: () => _settings.textModelEnabled,
        ),
    ]);
  }

  /// The usage window that is below the guard threshold, if any.
  (String, UsageWindow)? get lowUsage => usage.snapshot?.lowWindow(_settings.usageGuardPercent);

  bool _usageLowNoticed = false;

  void _onUsageChanged() {
    if (!_ready) return;
    contextManager.compressionModel = compactionChoice.model;
    final low = lowUsage;
    if (low == null) {
      _usageLowNoticed = false;
    } else if (!_usageLowNoticed) {
      // Once per low period (again after the window resets and drops again).
      _usageLowNoticed = true;
      final n = usageLowNotice(low.$1, low.$2);
      debugPrint(n);
      pipeline.notice(n);
    }
    notifyListeners();
  }

  /// "ChatGPT usage low: 5h window 12% left (resets Thu 5 Nov 14:31). ..."
  String usageLowNotice(String label, UsageWindow w) {
    final r = w.resetsAt;
    final models = [
      if (compactionChoice.downgraded || delegationChoice.downgraded) 'delegation and compaction now use $kCheapModel',
      if (activeBackendMode == BackendMode.gptLive) 'gpt-live voice uses the same quota',
    ];
    return 'ChatGPT usage low: $label window ${w.remainingPercent.round()}% left'
        '${r == null ? '' : ' (resets ${UsageLimit.formatReset(r)})'}'
        '${models.isEmpty ? '.' : '. ${_cap(models.join('; '))}.'}';
  }

  static String _cap(String s) => s.isEmpty ? s : '${s[0].toUpperCase()}${s.substring(1)}';

  /// Polls the usage endpoint only while it can answer and the app is in use.
  void _syncUsagePolling() {
    usage.setActive(
      _ready &&
          !_inBackground &&
          !_windowHidden &&
          !_needsLogin &&
          _settings.authMode == AuthMode.codex &&
          (codexAuth?.isAvailable ?? false),
    );
  }

  /// Real user name, \$HOME and workspace dir for model prompts.
  String environmentNote() {
    final user = Platform.environment['USER'] ?? Platform.environment['LOGNAME'] ?? '';
    final home = platform.files.homeDir;
    final ws = platform.files.workspaceDir;
    return 'Environment: user name ${user.isEmpty ? 'unknown' : user}; home directory (\$HOME, ~) is $home; '
        'workspace directory (relative paths and the default shell cwd) is $ws. '
        'Use exactly these paths; never invent others such as /home/oai or /home/user.'
        '${platform.deviceNote.isEmpty ? '' : ' ${platform.deviceNote}'}'
        '${_screenSize == null ? '' : ' The screen is ${_screenSize!.$1} x ${_screenSize!.$2} pixels$_screenSizeSince.'}';
  }

  /// Screen size seen now (null: unknown or not checked yet).
  (int, int)? _screenSize;

  /// " (changed from A since Woi last ran)" when the size differs at launch.
  String _screenSizeSince = '';
  Timer? _screenSizeTimer;
  bool _checkingScreenSize = false;

  /// How often the screen size is checked while Woi runs.
  static const screenSizeCheckEvery = Duration(seconds: 10);

  /// Compares the screen size with the one in the settings; a different size
  /// is saved, positions measured on the old screen are dropped, and the
  /// running voice session is told. Nothing is said the first time a size is seen.
  Future<void> checkScreenSize({bool atLaunch = false}) async {
    final read = platform.screenSize;
    if (read == null || _checkingScreenSize) return;
    _checkingScreenSize = true;
    try {
      final size = await read();
      if (size == null || size.$1 <= 0 || size.$2 <= 0) return;
      final now = '${size.$1}x${size.$2}';
      final saved = _settings.screenSize;
      _screenSize = size;
      if (saved == now) return;
      if (atLaunch && saved.isNotEmpty) _screenSizeSince = ' (changed from $saved since Woi last ran)';
      if (atLaunch) {
        // Before the conversation and the session exist: only save it.
        _settings = _settings.copyWith(screenSize: now);
        await _settingsStore.save(_settings);
        return;
      }
      if (_ready) toolEnv.lastScreenshot = null;
      await updateSettings(_settings.copyWith(screenSize: now));
      if (saved.isEmpty) return;
      debugPrint('screen size changed: $saved -> $now');
      final note =
          'The screen resolution changed from $saved to $now pixels. '
          'Screen positions seen before no longer hold; look at the screen again before pointing.';
      if (_ready) pipeline.backend?.screenResized(size.$1, size.$2, note);
    } catch (e) {
      debugPrint('screen size check: $e');
    } finally {
      _checkingScreenSize = false;
    }
  }

  BackendSelection? _selection;

  /// Mode actually in use (gpt-live falls back to direct until registered).
  BackendMode get activeBackendMode => _selection?.mode ?? _settings.backendMode;

  /// Voice model of the running session.
  String get activeVoiceModel =>
      _selection?.model ?? (_settings.backendMode.isLive ? _settings.voiceModel : _settings.realtimeModel);

  /// Credentials for the selected mode; refreshes the Codex token when close
  /// to expiry and persists it back to auth.json.
  Future<Credentials?> credentials() => resolveCredentials(_settings.authMode, _settings.apiKey, manager: authManager);

  VoiceBackend _createBackend() {
    final o = _backendOverride;
    if (o != null) {
      _selection = null;
      return o();
    }
    final limit = _liveLimit;
    final BackendSelection sel;
    if (_settings.backendMode == BackendMode.gptLive &&
        _settings.fallbackToDirectOnLimit &&
        // The login's limit does not count for sessions on the API key.
        !_settings.liveUsesApiKey &&
        limit != null &&
        limit.activeAt(DateTime.now(), seenAt: _liveLimitSeen)) {
      // gpt-live is out of quota: Direct realtime until the limit resets.
      sel = createVoiceBackend(
        BackendContext(
          delegationObserver: _plannerAgents,
          settings: _settings.copyWith(backendMode: BackendMode.direct),
          textReasoningEffort: () => _settings.textReasoningEffort,
          recentConversation: () => contextManager.recentTurns(),
          credentials: credentials,
          audio: platform.audio,
        ),
      );
      _selection = BackendSelection(
        backend: sel.backend,
        mode: BackendMode.direct,
        model: sel.model,
        notice: 'gpt-live: ${limit.message}. Using Direct realtime (${_settings.realtimeModel}) until then.',
      );
    } else {
      sel = createVoiceBackend(
        BackendContext(
          delegationObserver: _plannerAgents,
          settings: _settings,
          credentials: credentials,
          audio: platform.audio,
          textReasoningEffort: () => _settings.textReasoningEffort,
          recentConversation: () => contextManager.recentTurns(),
          speakAfterQuietMs: () => _settings.speakAfterQuietMs,
        ),
      );
      _selection = sel;
    }
    final notice = _selection!.notice;
    // Once per limit, not on every reconnect attempt.
    if (notice != null && notice != _lastBackendNotice) {
      _lastBackendNotice = notice;
      debugPrint(notice);
      scheduleMicrotask(() {
        if (_ready) pipeline.notice(notice);
      });
    }
    notifyListeners();
    return sel.backend;
  }

  String? _lastBackendNotice;

  // gpt-live's usage limit (HTTP 429), remembered so a reconnect does not
  // hit it again before it resets.
  UsageLimit? _liveLimit;
  DateTime? _liveLimitSeen;

  /// The voice session failed on the ChatGPT usage limit. Returns true when
  /// one immediate retry makes sense (gpt-live with the Direct fallback on).
  Future<bool> _onUsageLimit(UsageLimit limit) async {
    if (_settings.backendMode != BackendMode.gptLive || activeBackendMode != BackendMode.gptLive) return false;
    _liveLimit = limit;
    _liveLimitSeen = DateTime.now();
    usage.onUsageLimit(limit);
    debugPrint('gpt-live: ${limit.message}; fallback to Direct ${_settings.fallbackToDirectOnLimit ? 'on' : 'off'}');
    return _settings.fallbackToDirectOnLimit;
  }

  late final SettingsStore _settingsStore = SettingsStore(platform.paths.settingsFile);
  late final HistoryStore history = HistoryStore(platform.paths);
  late final ClipboardHistoryController clipboardHistory = ClipboardHistoryController(
    clipboard: platform.clipboard,
    directory: Directory('${platform.paths.dataDir}/clipboard-history'),
  );

  /// The note of the active conversation (pinned in the model context).
  late final NoteController notes = NoteController(store: NoteStore(platform.paths.dataDir));

  /// Explicit list mutations (rename/delete) that can leave the active ID
  /// unchanged. Updated only after persistence, never for streaming deltas.
  int get conversationListRevision => _conversationListRevision;
  int _conversationListRevision = 0;

  /// Status notices alone do not turn a note into a chat. A custom name,
  /// non-system message or retained chat summary keeps the conversation title.
  bool get usesNoteTitle {
    final conversation = pipeline.conversation;
    return !conversation.customTitle &&
        conversation.messages.every((message) => message.kind == MessageKind.system) &&
        (conversation.summary?.trim().isEmpty ?? true);
  }

  int _pinnedRevision = -1;
  late final ContextManager contextManager;
  late final ToolRegistry tools;
  late final ToolEnvironment toolEnv;

  /// Built-in terminal tabs (Ctrl+3). Nothing runs until the view opens or
  /// the AI runs a command with "Run in terminal" on.
  late final TerminalHub terminals = TerminalHub(workingDirectory: () => platform.files.workspaceDir);

  /// Inline previews of AI note/file edits with the auto-apply countdown.
  late final EditReview review = EditReview(delaySeconds: () => _settings.editApplyDelay);

  /// Applied AI edits ("undo that") and file backups per conversation.
  late final EditHistory editHistory = EditHistory(
    backupRoot: '${platform.paths.dataDir}/backups',
    notes: notes,
    conversationId: () => notes.conversationId,
  );

  /// Every app function, for the UI and the voice tools.
  late final AppActions actions = AppActions(this);
  late final TurnPipeline pipeline;

  HeldAudioRecorder? _heldAudio;
  String? _heldConversationId;
  int _heldRate = kVoiceSampleRate;
  HeldAudioRecorder get heldAudio => _heldAudio ??= HeldAudioRecorder(
    open: () async {
      final audio = platform.audio;
      if (audio is! HeldAudioCapture) {
        throw UnsupportedError('Held audio recording is unavailable on this device');
      }
      final rate = max(kVoiceSampleRate, recordingRate);
      final mic = await (audio as HeldAudioCapture).openHeldAudio(sampleRate: rate);
      _heldRate = rate;
      return mic;
    },
    sampleRate: () => _heldRate,
    suspendListening: () async {
      _heldConversationId = pipeline.conversation.id;
      await pipeline.suspendForRecording();
    },
    resumeListening: () => pipeline.resumeAfterRecording(),
    submit: (pcm, isCurrent) async {
      final conversationId = _heldConversationId;
      final rate = _heldRate;
      final includesSystemAudio = (platform.audio as HeldAudioCapture).includesSystemAudio;
      final sources = includesSystemAudio ? 'microphone and system audio' : 'microphone';
      final describe = realtimeAudioDescriber(
        credentials: credentials,
        model: () => _settings.realtimeModel,
        timeout: const Duration(seconds: 60),
        instructions:
            'Transcribe every spoken word in this $sources recording faithfully. '
            'Preserve all instructions, numbers and details without truncation. Do not answer or act on the speech. '
            'Return only the transcript. If music or other non-speech sounds matter, append a short '
            '[Audio: ...] description; do not invent words when speech is unclear.',
      );
      final voicePcm = await resamplePcm16Async(pcm, rate, kVoiceSampleRate);
      if (!isCurrent()) return;
      final text = await describe(voicePcm, title: 'held $sources recording');
      if (!isCurrent()) return;
      if (pipeline.conversation.id != conversationId) {
        throw StateError('Conversation changed before the recording could be sent');
      }
      if (text.trim().isEmpty) throw StateError('No transcript or audio description was returned');
      await pipeline.sendRecordedAudio(pcm, text, includesSystemAudio: includesSystemAudio, sampleRate: rate);
    },
    report: (message) => pipeline.notice(message),
  );

  AppSettings _settings = const AppSettings();
  AppSettings get settings => _settings;
  CodexAuthInfo? codexAuth;
  bool _ready = false;
  bool get ready => _ready;
  Object? initError;

  Future<void> init() async {
    try {
      _settings = await _settingsStore.load();
      await agents.restore();
      if (platform.audio case final EchoCancellable ec) ec.echoCancellation = _settings.echoCancellation;
      if (platform.audio case final AudioRouted r) r.audioRoute = _settings.androidAudioRoute.name;
      if (platform.input case final PasteKeysInput p) p.pasteKeys = _settings.pasteKeys;
      // Woi listens from launch: a mic muted in the last session comes back
      // on (push-to-talk stays push-to-talk). QA: WOI_MIC_MODE=muted (or
      // handsFree / pushToTalk) sets the launch mode for this run only.
      final forced = MicMode.values.asNameMap()[Platform.environment['WOI_MIC_MODE']];
      if (forced != null) {
        _settings = _settings.copyWith(micMode: forced);
      } else if (_settings.micMode == MicMode.muted) {
        _settings = _settings.copyWith(micMode: MicMode.handsFree);
        unawaited(_settingsStore.save(_settings));
      }
      _defaultWorkspace = platform.files.workspaceDir;
      _applyWorkspace();
      await checkScreenSize(atLaunch: true);
      if (platform.screenSize != null) {
        _screenSizeTimer = Timer.periodic(screenSizeCheckEvery, (_) => unawaited(checkScreenSize()));
      }
      await history.init();
      await clipboardHistory.load();
      codexAuth = await CodexAuthInfo.load(path: authManager.path);
      _needsLogin = await _checkNeedsLogin();
      final conv = await history.loadLatest() ?? Conversation();
      if (BackgroundChatTasks.recoverInterrupted(conv)) await history.save(conv);
      await notes.open(conv.id);
      notes.onSaved = _onNoteSaved;

      contextManager = ContextManager(
        compressor: compressor,
        threshold: _settings.compressionThreshold,
        compressionModel: compactionChoice.model,
        imageTokenCost: _settings.imageTokenCost,
      );
      contextManager.pinnedTokens = pinnedNoteTokens(notes.text);
      _pinnedRevision = notes.revision;
      notes.addListener(_onNoteChanged);

      late final TurnPipeline p;
      toolEnv = ToolEnvironment(
        platform: platform,
        // File writes: inline diff card + countdown + backup; bash keeps the dialog.
        confirmations: ReviewingConfirmations(inner: confirmations, review: review, history: editHistory),
        delegate: delegate,
        settings: () => _settings,
        onScreenshot: (shot, note) => p.attachScreenshot(shot, note: note),
        terminalShell: TerminalShell(terminals),
        locator: _clickLocator(),
        userText: () => p.latestUserText,
        pointerDelegate: pointerDelegate.fromTool,
      );
      tools = ToolRegistry(interceptor: _toolAgents.dispatch)
        // send_keys supersedes key_combo (targets the user's app, not Woi).
        ..registerAll(builtinTools(toolEnv).where((t) => t.name != 'key_combo'))
        ..register(sendKeysTool(platform.input, phone: platform.isMobile))
        ..register(clipboardTool(platform.clipboard, platform.input, cancellationEpoch: () => _inputCancellationEpoch))
        ..registerAll([if (platform.showKeyboard != null) showKeyboardTool(platform.showKeyboard!)])
        ..register(
          pointerControlTool(
            enabled: () => _pointerAgent,
            control: (action, request, callId) =>
                pointerDelegate.control(action: action, request: request, callId: callId),
          ),
        )
        ..registerAll(noteTools(notes, review: review, history: editHistory))
        ..registerAll(appTools(actions))
        ..register(webSearchTool(enabled: () => _settings.webSearchActive, search: backgroundTasks.searchWeb))
        ..register(
          imageGenerationTool(
            generate: (prompt, size, action, sourceMessageId) =>
                generateImage(prompt, size: size, action: action, sourceMessageId: sourceMessageId),
          ),
        )
        ..registerAll(
          mediaTools(
            MediaToolsHost(
              setCamera: setCamera,
              cameraOn: () => cameraOn,
              cameraStatus: cameraStatus,
              setCameraFacing: camera.supportsFacingSelection ? (facing) => setCamera(true, facing: facing) : null,
              setScreenSharing: screenSharing != null ? setScreenSharing : null,
              screenSharingStatus: screenSharing != null ? screenSharingStatus : null,
              inspectMedia: inspectMedia,
            ),
          ),
        );

      p = TurnPipeline(
        backendFactory: _createBackend,
        audio: platform.audio,
        screen: platform.screen,
        screenClips: platform.screenClips,
        screenVideoKbps: () => _settings.screenVideoKbps,
        screenVideoHeight: () => _settings.screenVideoHeight,
        screenVideoFps: () => _settings.screenVideoFps,
        tools: tools,
        context: contextManager,
        store: history,
        conversation: conv,
        sessionConfig: _sessionConfig,
        options: _pipelineOptions,
        onScreenshotCaptured: (s) => toolEnv.lastScreenshot = s,
        onTurnStart: () {
          _inputCancellationEpoch++;
          pointerDelegate.beginTurn();
          unawaited(platform.input.rememberTargetWindow());
        },
        onToolInterrupt: _interruptTools,
        localCommand: _localCommand,
        toolModel: _toolModel,
        // Offline stop-word spotting (not under flutter test: native model).
        stopWordSpotter: Platform.environment.containsKey('FLUTTER_TEST')
            ? null
            : () => SherpaStopWordSpotter(
                dataDir: platform.paths.dataDir,
                // QA tuning only (`WOI_QA_KWS_MIC_THRESHOLD`); unset: default.
                micThreshold:
                    double.tryParse(Platform.environment['WOI_QA_KWS_MIC_THRESHOLD'] ?? '') ??
                    SherpaStopWordSpotter.defaultMicThreshold,
              ),
        // Woi kept hearing itself: pause hands-free (the setting, so the mic
        // control shows it); the pipeline posts the notice.
        onSelfTalk: () => unawaited(setMicMode(MicMode.muted)),
        imageCompactor: ImageCompactor(
          downscale: jpegDownscale(quality: () => _settings.screenshotJpegQuality),
          describe: responsesDescriber(responses, model: () => compactionChoice.model),
          save: history.saveImage,
        ),
      );
      p
        ..cameraImage = _cameraImage
        ..beforeTypedTurn = _beforeTypedTurn
        ..onUsageLimit = _onUsageLimit;
      pipeline = p;
      _ready = true;
      clipboardHistory.setActive(true);
      camera.changes.addListener(_onCameraChanged);
      camera.frames.addListener(_onCameraFrame);
      ResponsesClient.onQuotaHeaders = usage.updateFromHeaders;
      usage.addListener(_onUsageChanged);
      _syncUsagePolling();
      notifyListeners();
      // Without credentials the voice session cannot connect: wait for the
      // login screen.
      if (!_needsLogin) await _startPipeline();
      unawaited(refreshModels());
    } catch (e, st) {
      initError = e;
      debugPrint('init failed: $e\n$st');
      notifyListeners();
    }
  }

  bool _needsLogin = false;
  bool _pipelineStarted = false;

  /// No usable ChatGPT login and no API key: the UI shows the login screen.
  bool get needsLogin => _needsLogin;

  Future<bool> _checkNeedsLogin() async {
    // An injected backend (tests, demos) needs no credentials.
    if (_backendOverride != null) return false;
    final key = _settings.apiKey.trim().isNotEmpty || (Platform.environment['OPENAI_API_KEY'] ?? '').trim().isNotEmpty;
    if (key) return false;
    return !await hasValidCodexAuth(authManager.path);
  }

  Future<void> _startPipeline() async {
    if (_pipelineStarted) return;
    _pipelineStarted = true;
    await pipeline.start();
  }

  /// A login flow writing to the configured auth.json (never replacing a
  /// valid one).
  PkceLoginFlow createLoginFlow({PlatformUrlOpener? opener}) =>
      PkceLoginFlow(authPath: authManager.path, opener: opener ?? platform.urlOpener);

  /// Called by the login screen after "Sign in with ChatGPT" succeeded.
  Future<void> completeChatGptLogin() async {
    codexAuth = await CodexAuthInfo.load(path: authManager.path);
    _needsLogin = false;
    await _afterLogin(
      _settings.authMode == AuthMode.apiKey ? _settings.copyWith(backendMode: BackendMode.gptLive) : _settings,
    );
  }

  /// Called by the login screen's "Use OpenAI API key" option.
  Future<void> useApiKey(String key) async {
    _needsLogin = false;
    await _afterLogin(_settings.copyWith(backendMode: BackendMode.apiKey, apiKey: key.trim()));
  }

  Future<void> _afterLogin(AppSettings next) async {
    _syncUsagePolling();
    notifyListeners();
    if (!_pipelineStarted) {
      _settings = next;
      notifyListeners();
      await _settingsStore.save(next);
      await _startPipeline();
    } else {
      await updateSettings(next);
    }
  }

  late String _defaultWorkspace;

  /// The configured workspace dir if it exists, else the launch default.
  String get defaultWorkspace => _defaultWorkspace;

  void _applyWorkspace() {
    final want = _settings.workspaceDir.trim();
    var dir = _defaultWorkspace;
    if (want.isNotEmpty) {
      final full = platform.files.resolve(want);
      if (Directory(full).existsSync()) {
        dir = full;
      } else {
        debugPrint('workspace dir $full does not exist; using $dir');
      }
    }
    platform.files.workspaceDir = dir;
  }

  PipelineOptions _pipelineOptions() => PipelineOptions(
    autoScreenshot: _settings.autoScreenshot && platform.autoScreenshot(),
    // gpt-live 1.2 clicks from this picture, often within a second: it must
    // be there before the request ends.
    screenshotDelay: _settings.liveVideoModel ? Duration.zero : Duration(milliseconds: _settings.screenshotDelayMs),
    screenshotScale: _settings.screenshotScale,
    screenshotJpegQuality: _settings.screenshotJpegQuality,
    micMode: _settings.micMode,
    thinkingEarcon: _settings.thinkingEarcon,
    cameraReplacesScreenshot: _settings.cameraReplacesScreenshot,
    onsetMicWithManagedAudio: !platform.isMobile,
    bargeInFloor: platform.isMobile && _settings.echoCancellation ? 0.05 : 0.02,
    // Media now has a playback-reference software AEC. Keep full-duplex
    // speech/interruptions while it is enabled; gate only uncancelled media.
    halfDuplexWhileSpeaking:
        platform.audio is AudioRouted &&
        _settings.androidAudioRoute == AndroidAudioRoute.media &&
        !_settings.echoCancellation,
    stopWordDetection: _settings.stopWordDetection,
    stopWords: _settings.stopWords,
    idleStandby: Duration(seconds: _settings.idleStandbySeconds),
    recordingRate: recordingRate,
  );

  /// The recording qualities this device has, best first.
  List<int> get recordingRates {
    final most = switch (platform.audio) {
      final RecordingMicCapable a => a.maxRecordingRate,
      _ => kVoiceSampleRate,
    };
    return [
      for (final r in kRecordingRates)
        if (r <= most) r,
    ];
  }

  /// [AppSettings.recordingRate], as far as this device can.
  int get recordingRate => min(_settings.recordingRate, recordingRates.first);

  /// Instructions used by the next live session, without loading credentials.
  String get contextInstructions {
    final live = activeBackendMode.isLive;
    final seesVideo = live && liveModelSeesVideo(activeVoiceModel);
    final textModel = _settings.textModelEnabled;
    return [
      if (live && !textModel) ...[
        kPersonaInstructions,
        kLiveAloneInstructions,
      ] else if (live) ...[
        if (seesVideo) kLiveFastInstructions,
        kPersonaInstructions,
        kLiveInstructions,
        seesVideo ? kLiveVideoInstructions : kLiveCameraMediaInstructions,
      ] else ...[
        kAssistantInstructions,
        if (textModel) kDelegateTaskInstructions,
        if (_pointerAgent) kControlPointerInstructions,
        if (_settings.webSearchActive) kWebSearchInstructions,
        kImageInstructions,
        kCameraMediaInstructions,
      ],
      if (_settings.extraInstructions.trim().isNotEmpty)
        'Additional instructions from the user:\n${_settings.extraInstructions.trim()}',
      environmentNote(),
    ].map((e) => e.trim()).join('\n');
  }

  Future<SessionConfig> _sessionConfig(Conversation c) async {
    Credentials? creds;
    try {
      creds = await credentials();
    } on AuthException catch (e) {
      pipeline.notice(e.message);
    }
    final mode = activeBackendMode;
    String recent() => contextManager.recentTurns(
      // The context manager learns the new mode only once it is connected.
      maxChars: mode.isLive ? kLiveRecentTextChars : kRecentTextChars,
      includeRetainedAudio: mode != BackendMode.direct,
    );
    return SessionConfig(
      model: activeVoiceModel,
      voice: activeBackendMode.isLive ? _settings.liveVoice : _settings.voice,
      instructions: contextInstructions,
      tools: contextTools,
      credentials: creds,
      priorContext: c.summary,
      recentContext: recent(),
      currentContext: () => (summary: c.summary, recent: recent()),
      retainedUserAudio: () => retainedUserAudioSnapshot(c),
      environment: environmentNote(),
      phone: platform.isMobile,
      pinnedNote: notes.text,
    );
  }

  /// GPT-Live with the text model turned off: nobody can call tools.
  bool get _liveAlone => activeBackendMode.isLive && !_settings.textModelEnabled;

  /// The tool definitions that are part of the model's context.
  /// While the text model has the pointer, control_pointer is the only way to
  /// click: the voice model picks wrong points itself.
  List<ToolSpec> get contextTools => _liveAlone
      ? const []
      : [
          for (final t in tools.specs)
            if (!_pointerAgent || !const {'click_screen', 'move_pointer'}.contains(t.name)) t,
        ];

  /// The fixed prompt of the text model behind a live session, if any.
  String? get contextTextModelInstructions => activeBackendMode.isLive && !_liveAlone
      ? DelegationExecutor.basePrompt(directControl: liveModelSeesVideo(activeVoiceModel), pointerAgent: _pointerAgent)
      : null;

  /// Keeps the pinned note current in the context meter and the live session.
  /// Pinned-note sync: [pinnedNoteDebounce] after typing pauses, and at
  /// least every [pinnedNoteMaxWait] during long typing runs. Per keystroke
  /// it re-counted the note's tokens (the context meter then animated
  /// without pause: ~25 fps of full rasters on software GL) and sent the
  /// whole instructions in a session.update.
  static const pinnedNoteDebounce = Duration(milliseconds: 600);
  static const pinnedNoteMaxWait = Duration(seconds: 3);
  Timer? _pinnedTimer;
  DateTime? _pinnedPendingSince;

  void _onNoteChanged() {
    if (notes.revision == _pinnedRevision) return;
    final now = DateTime.now();
    final since = _pinnedPendingSince ??= now;
    if (now.difference(since) >= pinnedNoteMaxWait) return _syncPinnedNote();
    _pinnedTimer?.cancel();
    _pinnedTimer = Timer(pinnedNoteDebounce, _syncPinnedNote);
  }

  void _syncPinnedNote() {
    _pinnedTimer?.cancel();
    _pinnedTimer = null;
    _pinnedPendingSince = null;
    if (notes.revision == _pinnedRevision) return;
    _pinnedRevision = notes.revision;
    contextManager.pinnedTokens = pinnedNoteTokens(notes.text);
    final Object? b = pipeline.backend;
    if (b is PinnedNoteSync) b.setPinnedNote(notes.text);
  }

  /// A conversation that only has a note is saved too, so it is listed in
  /// the history (titled after the note).
  void _onNoteSaved(Note n) {
    if (!_ready) return;
    final conv = pipeline.conversation;
    if (n.conversationId != conv.id) return;
    if (usesNoteTitle) conv.title = noteTitle(n.markdown);
    conv.updatedAt = DateTime.now();
    history.saveSoon(conv);
  }

  Future<void> updateSettings(AppSettings next) async {
    final prev = _settings;
    if (prev.lunaPointerActive && !next.lunaPointerActive) _interruptPointerControl();
    _settings = next;
    if (platform.input case final PasteKeysInput p) p.pasteKeys = next.pasteKeys;
    contextManager
      ..threshold = next.compressionThreshold
      ..compressionModel = compactionChoice.model
      ..imageTokenCost = next.imageTokenCost;
    if (next.workspaceDir != prev.workspaceDir) _applyWorkspace();
    _syncUsagePolling();
    if (next.usageGuardPercent != prev.usageGuardPercent) _usageLowNoticed = false;
    notifyListeners();
    await _settingsStore.save(next);
    if (next.echoCancellation != prev.echoCancellation) {
      await _applyEchoCancellation(prev);
    } else if (next.androidAudioRoute != prev.androidAudioRoute) {
      await _applyAudioRoute(prev);
    }
    if (next.recordingRate != prev.recordingRate) await pipeline.reopenRecordingMic();
    if (next.micMode != prev.micMode) {
      await pipeline.setMicMode(next.micMode);
      if (_inBackground) _scheduleBackgroundSuspend();
    }
    if (prev.sessionDiffers(next)) {
      await pipeline.connect();
    } else if (next.fallbackToDirectOnLimit && !prev.fallbackToDirectOnLimit && pipeline.usageLimit != null) {
      // Turned on while gpt-live is at its limit: switch now.
      await pipeline.connect();
    }
    contextManager.onConversationChanged();
  }

  Future<void> setMicMode(MicMode mode) => updateSettings(_settings.copyWith(micMode: mode));

  /// Applies [AppSettings.echoCancellation]: the platform canceller takes it
  /// on the next mic open (reopened now); gpt-live's WebRTC mic needs a new
  /// call.
  Future<void> _applyEchoCancellation(AppSettings prev) async {
    if (platform.audio case final EchoCancellable ec) ec.echoCancellation = _settings.echoCancellation;
    if (platform.audio case final AudioRouted r) r.audioRoute = _settings.androidAudioRoute.name;
    if (pipeline.backendManagesAudio) {
      if (prev.sessionDiffers(_settings)) return; // reconnecting anyway
      await pipeline.connect();
    } else {
      // The platform mic stays open across a reconnect: reopen it now.
      await pipeline.reopenMic();
    }
  }

  /// Applies [AppSettings.androidAudioRoute] (Android): the mic reopens on
  /// the new route. WebRTC reconnects so the next playout track uses the route.
  Future<void> _applyAudioRoute(AppSettings prev) async {
    if (platform.audio case final AudioRouted r) r.audioRoute = _settings.androidAudioRoute.name;
    if (pipeline.backendManagesAudio) {
      if (prev.sessionDiffers(_settings)) return; // reconnecting anyway
      await pipeline.connect();
      return;
    }
    // The platform mic stays open across a reconnect: reopen it now.
    await pipeline.reopenMic();
  }

  Future<void> refreshCodexAuth() async {
    codexAuth = await CodexAuthInfo.load(path: authManager.path);
    _syncUsagePolling();
    notifyListeners();
    unawaited(refreshModels(force: true));
  }

  ModelCatalog _models = const ModelCatalog();

  /// Voice, realtime and text models offered in Settings.
  ModelCatalog get models => _models;
  Future<void>? _modelsCheck;
  bool _modelsCheckAgain = false;
  bool get checkingModels => _modelsCheck != null;

  /// Asks the account which models it has (launch, Codex refresh, Settings
  /// opened) and, with [AppSettings.useLatestModels], moves to newer versions.
  /// Unless [force]d, a check within the last minute is reused; a forced call
  /// during a check runs one more, as the login may have changed.
  Future<void> refreshModels({bool force = false}) {
    final at = _models.checkedAt;
    if (!force && at != null && DateTime.now().difference(at) < const Duration(minutes: 1)) return Future.value();
    if (_modelsCheck != null) {
      _modelsCheckAgain |= force;
      return _modelsCheck!;
    }
    final check = _checkModels().whenComplete(() {
      _modelsCheck = null;
      if (_modelsClosed) return;
      notifyListeners();
      if (_modelsCheckAgain) {
        _modelsCheckAgain = false;
        unawaited(refreshModels(force: true));
      }
    });
    _modelsCheck = check;
    notifyListeners();
    return check;
  }

  bool _modelsClosed = false;

  Future<void> _checkModels() async {
    final load = _modelCatalogLoader ?? (Platform.environment.containsKey('FLUTTER_TEST') ? null : fetchModelCatalog);
    if (load == null) return;
    final mode = _settings.authMode;
    Credentials? creds;
    try {
      creds = await credentials();
      final next = creds == null
          ? const ModelCatalog(notice: 'Sign in or add an API key to check your models.')
          : await load(creds);
      if (_modelsClosed) return;
      if (_settings.authMode != mode) {
        _modelsCheckAgain = true;
        return;
      }
      _models = next;
      registerListedReasoningEfforts(next.efforts);
      if (creds != null) await _applyLatestModels();
    } catch (e) {
      if (_modelsClosed) return;
      // Keep the last good list; only say that this check failed.
      _models = _models.copyWith(
        notice: 'Could not check models: ${redactSecrets('$e', [if (creds != null) creds.bearerToken])}',
      );
    }
  }

  Future<void> _applyLatestModels() async {
    final known = _settings.knownModels.isEmpty ? const ModelCatalog().all : _settings.knownModels;
    final seen = ({...known, ..._models.all}.toList())..sort();
    final next = (_settings.useLatestModels ? withLatestModels(_settings, _models, known: known) : _settings).copyWith(
      knownModels: seen,
    );
    if (jsonEncode(next.toJson()) != jsonEncode(_settings.toJson())) await updateSettings(next);
  }

  Future<List<ConversationSummary>> listConversations() => history.list();

  Future<void> newConversation() async {
    _interruptTools();
    if (pipeline.conversation.messages.isEmpty && notes.isEmpty) return;
    review.rejectAll();
    final c = Conversation();
    await notes.open(c.id);
    await pipeline.switchConversation(c);
    notifyListeners();
  }

  Future<void> openConversation(String id) async {
    _interruptTools();
    if (id == pipeline.conversation.id) return;
    final retained = backgroundTasks.retainedConversation(id);
    final c = retained ?? await history.load(id);
    if (c == null) return;
    if (retained == null && BackgroundChatTasks.recoverInterrupted(c)) await history.save(c);
    review.rejectAll();
    await notes.open(c.id);
    await pipeline.switchConversation(c);
    notifyListeners();
  }

  Future<void> deleteConversation(String id) async {
    if (id == pipeline.conversation.id) _interruptTools();
    backgroundTasks.discardConversation(id);
    await notes.deleteFor(id);
    if (id == pipeline.conversation.id) {
      review.rejectAll();
      final c = Conversation();
      await notes.open(c.id);
      await pipeline.switchConversation(c);
    }
    await history.delete(id);
    _conversationListRevision++;
    notifyListeners();
  }

  /// "apply" / "reject" while an edit preview is shown; typed "undo that"
  /// (spoken undo goes to the model, which may also be delegating it).
  bool _localCommand(String text, {required bool typed}) {
    // A complete typed capture request uses the same model tool dispatcher.
    // It needs no provider round trip, screenshot, or speculative voice action.
    final capture = typed && _ready ? mediaCaptureCommand(text) : null;
    if (capture != null && tools.names.contains(capture.tool)) {
      unawaited(_runTypedCapture(capture));
      return true;
    }
    final cmd = parseEditCommand(text, pending: review.hasPending);
    switch (cmd) {
      case EditVoiceCommand.apply:
        return review.apply();
      case EditVoiceCommand.reject:
        return review.reject();
      case EditVoiceCommand.undo:
        if (!typed || (!review.hasPending && editHistory.last == null)) return false;
        unawaited(
          actions.undoLastEdit().then(
            (r) => debugPrint('undo: $r'),
            onError: (Object e) => debugPrint('undo failed: $e'),
          ),
        );
        return true;
      case null:
        return false;
    }
  }

  Future<void> _runTypedCapture(MediaCaptureCommand capture) async {
    final outcome = await tools.dispatch(
      capture.tool,
      jsonEncode(capture.arguments),
      callId: 'capture_${DateTime.now().microsecondsSinceEpoch}',
    );
    final result = jsonDecode(outcome.json) as Map;
    final name = capture.tool == 'camera' ? 'Camera' : 'Screen sharing';
    final message =
        result['error'] ??
        result['message'] ??
        (result['pending'] == true
            ? 'Waiting for Android capture permission or the first frame.'
            : result['on'] == true
            ? '$name is active.'
            : '$name is off.');
    if (_ready) pipeline.notice('$message');
  }

  /// Renames a conversation (= its note tab).
  Future<void> renameConversation(String id, String title) async {
    final t = title.trim();
    if (t.isEmpty) return;
    final c = id == pipeline.conversation.id ? pipeline.conversation : await history.load(id);
    if (c == null) return;
    c
      ..title = t
      ..customTitle = true;
    await history.save(c);
    _conversationListRevision++;
    notifyListeners();
  }

  // ---------------------------------------------------------------- camera

  CameraService get camera => platform.camera;
  bool get cameraOn => camera.active.value;
  bool _cameraBusy = false;
  bool _attachCameraWhenReady = false;
  int _cameraOperation = 0;
  String _lastCameraState = 'inactive';
  bool get cameraBusy => _cameraBusy || camera.captureState.pending;

  ContextImage? _cameraImage() {
    final f = camera.latest();
    return f == null ? null : ContextImage.camera(f, when: 'when the user spoke');
  }

  Future<Map<String, Object?>> cameraStatus() async => (await camera.refreshCaptureState()).toToolResult();

  ScreenSharingControl? get screenSharing =>
      platform.screen is ScreenSharingControl ? platform.screen as ScreenSharingControl : null;
  Future<Map<String, Object?>> screenSharingStatus() async => (await screenSharing!.refreshSharing()).toToolResult();
  Future<Map<String, Object?>> setScreenSharing(bool on) async => (await screenSharing!.setSharing(on)).toToolResult();

  void _onCameraChanged() {
    final state = camera.captureState;
    if (_ready && !state.active) pipeline.clearContextImage(ContextImageKind.camera);
    if (_ready && state.state != _lastCameraState) {
      if (state.state == 'active' && _attachCameraWhenReady) pipeline.notice('Camera is active.');
      if (!state.ok) pipeline.notice('Camera: ${state.error ?? state.message ?? state.state}');
    }
    _lastCameraState = state.state;
    notifyListeners();
  }

  void _onCameraFrame() {
    final f = camera.latest();
    if (!_attachCameraWhenReady || f == null) return;
    _attachCameraWhenReady = false;
    // Offline camera controls prepare local preview only. Do not persist or
    // queue a frame for a future provider session that the user has not begun.
    if (_ready && pipeline.status == SessionStatus.connected && !pipeline.standby) {
      pipeline.attachContextImage(ContextImage.camera(f, when: 'just after the camera opened'));
    }
  }

  Future<Map<String, Object?>> setCamera(bool on, {String? facing}) async {
    if (on &&
        cameraOn &&
        !_cameraBusy &&
        !camera.captureState.pending &&
        (facing == null || facing == camera.captureState.facing)) {
      return cameraStatus();
    }
    final operation = ++_cameraOperation;
    _cameraBusy = true;
    _attachCameraWhenReady = on;
    notifyListeners();
    try {
      if (on) {
        if (facing != null) await camera.selectFacing(facing);
        await camera.open();
        if (operation != _cameraOperation) return camera.captureState.toToolResult();
        final state = camera.captureState;
        if (state.pending || !state.ok) return state.toToolResult();
        final frame = await camera.nextFrame();
        if (operation != _cameraOperation) return camera.captureState.toToolResult();
        if (!cameraOn || frame == null) {
          await camera.close();
          _attachCameraWhenReady = false;
          return {
            'ok': false,
            'on': false,
            'state': 'error',
            'pending': false,
            'error': 'Camera did not produce a usable frame and has been stopped.',
          };
        }
        _onCameraFrame();
        return {
          ...camera.captureState.toToolResult(),
          'frame': '${frame.width}x${frame.height} available for the current AI session',
        };
      }
      await camera.close();
      if (_ready) pipeline.clearContextImage(ContextImageKind.camera);
      return camera.captureState.toToolResult();
    } on CameraException catch (error) {
      if (_ready) pipeline.notice('Camera: ${error.message}');
      return {...camera.captureState.toToolResult(), 'ok': false, 'error': error.message};
    } finally {
      if (operation == _cameraOperation) _cameraBusy = false;
      notifyListeners();
    }
  }

  Future<void> toggleCamera() async => setCamera(!(cameraOn || camera.captureState.pending));

  // ---------------------------------------------------------- media context

  /// What is open in the viewer (refreshed whenever the media is inspected).
  final ValueNotifier<ViewerState?> openMedia = ValueNotifier(null);

  late final MediaContextService media = MediaContextService(
    viewer: platform.viewer,
    grabber: platform.mediaGrab,
    describeAudio: realtimeAudioDescriber(credentials: credentials, model: () => _settings.realtimeModel),
  );

  /// The viewer's current item, also kept in [openMedia].
  Future<ViewerState?> refreshOpenMedia() async {
    final s = await media.current();
    openMedia.value = s;
    return s;
  }

  /// `inspect_media`: attaches the open item's content to the conversation.
  Future<Map<String, Object?>> inspectMedia(String? question) async {
    final s = await refreshOpenMedia();
    if (s == null) return {'ok': false, 'error': 'nothing is open in the viewer'};
    final ctx = await media.grab(state: s, question: question);
    if (ctx == null) return {'ok': false, 'error': 'nothing is open in the viewer'};
    final img = ctx.image;
    if (img != null && _ready) pipeline.attachContextImage(img);
    if (img == null && _ready) pipeline.notice(ctx.summary);
    return ctx.toToolResult();
  }

  /// Typed "what's in this image": the media goes out with the turn.
  Future<String?>? _beforeTypedTurn(String text) {
    // gpt-live: the delegation runs inspect_media itself before answering.
    if (activeBackendMode.isLive || !isMediaQuestion(text)) return null;
    return () async {
      final s = await refreshOpenMedia();
      if (s == null) return null;
      final r = await inspectMedia(text);
      if (r['ok'] != true) return null;
      final content = r['content'];
      return [
        text,
        '',
        '[Woi attached the media open in the viewer for this question (${r['summary']}); do not call inspect_media.]',
        if (content is String && content.isNotEmpty) 'Media content: $content',
      ].join('\n');
    }();
  }

  // ------------------------------------------------------------- lifecycle

  bool _inBackground = false;

  /// Desktop window hidden/minimized (only pauses the usage polling).
  bool _windowHidden = false;
  Timer? _backgroundTimer;

  /// How long a phone app may sit in the background, muted or offline,
  /// before the voice session is suspended (no WebRTC audio threads, no
  /// sockets, no timers). Quick app switches keep the session.
  Duration backgroundSuspendDelay = const Duration(seconds: 15);

  /// App lifecycle (phones). Paused: the camera closes (Android denies it in
  /// the background anyway) and a muted or offline session is suspended
  /// after [backgroundSuspendDelay]. A hands-free session keeps listening
  /// (the foreground service). Resumed: a suspended session reconnects.
  void onLifecycle(AppLifecycleState state) {
    if (!_ready) return;
    final clipboard = platform.clipboard;
    final backgroundClipboard =
        !platform.isMobile &&
        clipboard is ClipboardChangeEvents &&
        (clipboard as ClipboardChangeEvents).supportsBackgroundCapture;
    clipboardHistory.setActive(
      state == AppLifecycleState.resumed || (backgroundClipboard && state != AppLifecycleState.detached),
    );
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden || state == AppLifecycleState.detached) {
      if (_heldAudio?.recording ?? false) unawaited(_heldAudio!.cancel());
    }
    if (!platform.isMobile) {
      // Desktop: only the usage polling pauses while the window is hidden.
      _windowHidden = state == AppLifecycleState.hidden || state == AppLifecycleState.paused;
      _syncUsagePolling();
      return;
    }
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        if (_inBackground) return;
        _inBackground = true;
        _syncUsagePolling();
        if ((cameraOn || camera.captureState.pending) && !camera.supportsBackgroundCapture) unawaited(setCamera(false));
        _scheduleBackgroundSuspend();
      case AppLifecycleState.resumed:
        _inBackground = false;
        _assistantTimer?.cancel();
        _assistantTimer = null;
        _syncUsagePolling();
        _backgroundTimer?.cancel();
        _backgroundTimer = null;
        if (pipeline.suspended && !_needsLogin) {
          unawaited(pipeline.resume());
        } else if (pipeline.idleWarm) {
          unawaited(pipeline.leaveIdleWarm());
        }
      case AppLifecycleState.inactive:
        break;
    }
  }

  /// How long a dismissed assistant panel keeps the voice session when the
  /// keep-alive ([AppSettings.assistantKeepAliveSeconds]) is off.
  Duration assistantIdleDelay = const Duration(seconds: 3);
  Timer? _assistantTimer;

  /// Replaces the [AppSettings.assistantKeepAliveSeconds] (tests).
  @visibleForTesting
  Duration? assistantKeepAliveOverride;

  /// How long a dismissed assistant panel keeps the (idle, mic-less) voice
  /// session connected: the next activation within it skips the handshake.
  Duration get assistantKeepAlive {
    final o = assistantKeepAliveOverride;
    if (o != null) return o;
    final s = _settings.assistantKeepAliveSeconds;
    return s <= 0 ? assistantIdleDelay : Duration(seconds: s);
  }

  /// The floating panel handed its existing session to the full app.
  /// Do not run dismissal: it interrupts the current reply and drops pending
  /// input. A shared engine may not emit another resumed event on transfer.
  void assistantOpenedApp() => onLifecycle(AppLifecycleState.resumed);

  /// The floating assistant panel (Android) was dismissed: stop talking and
  /// close the mic now, keep the session warm (connected, idle: no audio, no
  /// timers) for [assistantKeepAlive], then drop it (no network: idle CPU
  /// back to ~0) unless the panel or the app comes back first. The mic mode
  /// setting is unchanged; the next invocation reopens the mic (or
  /// reconnects).
  void assistantDismissed() {
    if (!_ready) return;
    final ph = pipeline.phase;
    if (ph == AssistantPhase.speaking || ph == AssistantPhase.thinking) pipeline.interrupt();
    _assistantTimer?.cancel();
    if (_inBackground) unawaited(pipeline.enterIdleWarm());
    _assistantTimer = Timer(assistantKeepAlive, () {
      _assistantTimer = null;
      if (_inBackground && _ready) unawaited(pipeline.suspend());
    });
  }

  /// The floating assistant panel (Android) opened: the user is about to
  /// speak. Reconnects now (not on the lifecycle event, which an engine that
  /// never paused doesn't get) with the mic on, so capture starts at once and
  /// is buffered while connecting. A muted mic is turned on first, as the
  /// assist event did (that one waits for the screenshot, up to 2 s).
  Future<void> assistantShown() async {
    if (!_ready || _needsLogin) return;
    _assistantTimer?.cancel();
    _assistantTimer = null;
    if (_settings.micMode == MicMode.muted) await setMicMode(MicMode.handsFree);
    if (pipeline.suspended) {
      debugPrint('voice: resume on assist');
      await pipeline.resume();
    } else if (pipeline.idleWarm) {
      debugPrint('voice: warm session on assist');
      await pipeline.leaveIdleWarm();
    }
  }

  void _scheduleBackgroundSuspend() {
    _backgroundTimer?.cancel();
    _backgroundTimer = Timer(backgroundSuspendDelay, () {
      _backgroundTimer = null;
      if (!_inBackground || !_ready) return;
      // Idle standby keeps its mic: speech wakes it in the background too.
      final idle =
          _settings.micMode == MicMode.muted || (pipeline.status != SessionStatus.connected && !pipeline.standby);
      if (idle) unawaited(pipeline.suspend());
    });
  }

  /// Manual compaction from the UI.
  void compactNow() => contextManager.maybeCompress(force: true);

  Future<void> shutdown() async {
    _modelsClosed = true;
    _interruptTools();
    await _toolAgents.shutdown();
    await _modelClickLab?.close();
    pointerDelegate.close();
    if (_ready) await backgroundTasks.shutdown();
    _pinnedTimer?.cancel();
    _pinnedTimer = null;
    _screenSizeTimer?.cancel();
    _screenSizeTimer = null;
    _backgroundTimer?.cancel();
    _assistantTimer?.cancel();
    usage.setActive(false);
    clipboardHistory.setActive(false);
    await clipboardHistory.flush();
    clipboardHistory.dispose();
    if (ResponsesClient.onQuotaHeaders == usage.updateFromHeaders) ResponsesClient.onQuotaHeaders = null;
    await _heldAudio?.cancel();
    _heldAudio?.dispose();
    camera.changes.removeListener(_onCameraChanged);
    camera.frames.removeListener(_onCameraFrame);
    await camera.dispose();
    if (screenSharing != null) await screenSharing!.setSharing(false);
    await notes.flush();
    if (_ready) await pipeline.shutdown();
    if (platform.audio case final EchoCancellable ec) await ec.disposeEchoCancellation();
    terminals.dispose();
    await agents.flush();
    agents.dispose();
  }
}
