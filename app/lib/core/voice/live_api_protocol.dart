import 'dart:async';
import 'dart:convert';

import '../net/realtime_socket.dart';
import '../notes/pinned_note.dart';
import '../util/image_mime.dart';
import 'delegation_executor.dart';

/// Sideband of a `live/sessions` call (the public GPT-Live API protocol, which
/// the Codex login accepts too), spoken in the event names the older
/// `realtime/calls` route uses, so [LiveWebRtcBackend] handles both.
///
/// Differences it hides: appends are named by role (instructions, thinking),
/// transcripts are bare deltas without turns, and delegations are answered by
/// a Responses model inside the session ([LiveSessionDelegation]).
class LiveApiSocket implements RealtimeSocket {
  LiveApiSocket(
    this._socket, {
    this.userQuiet = const Duration(seconds: 2),
    this.userQuietAnswered = const Duration(milliseconds: 800),
    this.assistantQuiet = const Duration(milliseconds: 1200),
  }) {
    _sub = _socket.messages.listen(
      _receive,
      onError: _out.addError,
      onDone: () {
        _stopTimers();
        _out.close();
      },
    );
  }

  final RealtimeSocket _socket;

  /// Silence after the last recognized word that ends a user turn; shorter
  /// once GPT-Live has answered or delegated.
  final Duration userQuiet, userQuietAnswered;
  final Duration assistantQuiet;

  // Synchronous: the real socket already delivers asynchronously.
  final _out = StreamController<String>.broadcast(sync: true);
  late final StreamSubscription<String> _sub;
  final _delegations = <String, LiveSessionDelegation>{};
  final _seen = <DelegationImage>[];
  String? _note;
  late final _user = _Turn('user', _emit);
  late final _assistant = _Turn('assistant', _emit);
  int _items = 0;

  // ------------------------------------------------- size of the session history

  /// The service refuses more than 128 items or 4194304 bytes of input history
  /// per session, and nothing can be removed. From these sizes on
  /// [onHistoryLarge] asks for a new session, which leaves room to finish.
  static const renewItems = 100, renewBytes = 3000000;
  static const _pictureItems = 120, _pictureBytes = 4000000;

  int historyItems = 0;
  int historyBytes = 0;

  /// The service refused an item: this session can do no more tool work.
  bool historyFull = false;
  bool get historyLarge => historyFull || historyItems >= renewItems || historyBytes >= renewBytes;
  void Function()? onHistoryLarge;

  void _grow(Object? item) {
    historyItems++;
    historyBytes += utf8.encode(jsonEncode(item)).length;
    if (historyLarge) onHistoryLarge?.call();
  }

  bool _fits(DelegationImage image) =>
      !historyFull && historyItems < _pictureItems && historyBytes + image.png.length * 4 / 3 < _pictureBytes;

  void _refused() {
    historyFull = true;
    for (final d in _delegations.values) {
      d._fail('The live session was full. It is being renewed; ask again in a moment.');
    }
    onHistoryLarge?.call();
  }

  LiveSessionDelegation? delegation(String id) => _delegations[id];

  /// The user's latest words, and the number of the turn they belong to.
  String get userText => _user.text;
  int get userTurn => _user._seq;

  /// Ends GPT-Live's open turn now, so what it says next is a new one.
  void endAssistantTurn() => _assistant.end();

  /// A session response is running or waits for tool results.
  bool get delegating => _delegations.values.any((d) => !d.finished);

  // ------------------------------------------------- context for the screen model

  bool hasSeen(DelegationImage image) => _seen.any((i) => identical(i, image));

  /// The item that shows [image]; marks it as seen by this session.
  Map<String, Object?> pictureItem(DelegationImage image, String text) {
    if (!hasSeen(image)) _seen.add(image);
    if (_seen.length > 12) _seen.removeAt(0);
    return _message([
      {'type': 'input_text', 'text': image.note == null ? text : '$text\n(${image.note})'},
      {'type': 'input_image', 'image_url': 'data:${imageMimeOf(image.png)};base64,${base64Encode(image.png)}'},
    ]);
  }

  /// Queues [image] for the next delegation.
  void offerPicture(DelegationImage image, String text) {
    if (!hasSeen(image) && _fits(image)) sendItem(pictureItem(image, text));
  }

  /// The note the session started with; [offerNote] sends later versions.
  set startNote(String? note) => _note = note;

  void offerNote(String? note) {
    if (note == null || note == _note) return;
    _note = note;
    sendItem(
      _message([
        {'type': 'input_text', 'text': 'The conversation note changed. It is now:\n${pinnedNoteBlock(note)}'},
      ]),
    );
  }

  static Map<String, Object?> _message(List<Map<String, Object?>> content) => {
    'type': 'message',
    'role': 'user',
    'content': content,
  };

  void sendItem(Map<String, Object?> item) {
    if (historyFull) return;
    _socket.send(jsonEncode({'type': 'response.item.create', 'event_id': 'woi_item_${++_items}', 'item': item}));
    _grow(item);
  }

  void createResponse() => _socket.send(jsonEncode({'type': 'response.create', 'event_id': 'woi_run_${++_items}'}));

  // ------------------------------------------------------------------ socket

  /// Answers to delegations on their way, by event ID.
  final _delegationAppends = <String, String>{};

  @override
  Stream<String> get messages => _out.stream;

  @override
  void send(String text) {
    final event = (jsonDecode(text) as Map).cast<String, Object?>();
    final delegationId = event['delegation_item_id'];
    if (event['type'] != 'session.context.append' && delegationId == null) return _socket.send(text);
    final content = (event['content']! as List).map((c) => (c as Map)['text']).join();
    final id = event['event_id'];
    if (delegationId is String && id is String) _delegationAppends[id] = delegationId;
    _socket.send(
      jsonEncode({
        // Thinking is read silently; instructions are answered aloud, and
        // commentary is the app's word on work that was handed to it.
        'type': delegationId != null
            ? 'session.commentary.append'
            : event['channel'] == 'developer'
            ? 'session.thinking.append'
            : 'session.instructions.append',
        'event_id': ?event['event_id'],
        'delegation_id': delegationId,
        'content': content,
      }),
    );
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    _stopTimers();
    await _sub.cancel();
    await _socket.close(code, reason);
    if (!_out.isClosed) await _out.close();
  }

  @override
  int? get closeCode => _socket.closeCode;
  @override
  String? get closeReason => _socket.closeReason;

  void _stopTimers() {
    _user.timer?.cancel();
    _assistant.timer?.cancel();
  }

  void _emit(Map<String, Object?> event) {
    if (!_out.isClosed) _out.add(jsonEncode(event));
  }

  /// What the user said last; changes with every new word.
  String get heard => '${_user._seq} ${_user.text}';

  static Map<String, Object?> _map(Object? o) => o is Map ? o.cast<String, Object?>() : const {};

  void _receive(String raw) {
    final Map<String, Object?> event;
    try {
      event = (jsonDecode(raw) as Map).cast<String, Object?>();
    } catch (_) {
      return;
    }
    switch (event['type']) {
      case 'session.input_transcript.delta':
        _user.add(event, userQuiet);
      case 'session.output_transcript.delta':
        if (_user.open) _user.endAfter(userQuietAnswered);
        _assistant.add(event, assistantQuiet);
      case 'session.instructions.appended' || 'session.thinking.appended' || 'session.commentary.appended':
        final id = event['client_event_id'];
        final delegation = _delegationAppends.remove(id);
        _emit({
          'type': delegation == null ? 'session.context.appended' : 'delegation.context.appended',
          'event_id': id,
          'delegation_item_id': ?delegation,
        });
      case 'session.delegation.created':
        final delegation = _map(event['delegation']);
        final id = delegation['id'];
        if (id is! String || _delegations.containsKey(id)) return;
        // With the target 'client' no model works on it: the app answers.
        if (delegation['target'] == 'responses') {
          _delegations.removeWhere((_, d) => d.finished);
          _delegations[id] = LiveSessionDelegation(id, this);
          _grow(_user.text);
        }
        if (_user.open) _user.endAfter(userQuietAnswered);
        _emit({
          'type': 'delegation.created',
          'item': {
            'id': id,
            'type': 'delegation',
            'content': [
              {'type': 'input_text', 'text': _user.text},
            ],
          },
        });
      case 'response.event':
        final inner = _map(event['event']);
        // What the model writes becomes input of its next response.
        if (inner['type'] == 'response.output_item.done') _grow(inner['item']);
        _delegations[event['delegation_id']]?._onEvent(inner);
      case 'error':
        final error = _map(event['error']);
        if ('${error['message']}'.contains('input history is limited')) return _refused();
        _emit({
          'type': 'error',
          'error': {...error, 'event_id': error['client_event_id'] ?? error['event_id']},
        });
      default:
        if (!_out.isClosed) _out.add(raw);
    }
  }
}

/// Rebuilds one speaker's turns from transcript deltas.
class _Turn {
  _Turn(this.role, this.emit);
  final String role;
  final void Function(Map<String, Object?>) emit;
  final _text = StringBuffer();
  Timer? timer;
  bool open = false;
  int _seq = 0;
  Object? _start, _end;

  /// Words of the open turn, or of the last one.
  String get text => _text.toString().trim();

  void add(Map<String, Object?> event, Duration quiet) {
    final delta = event['delta'];
    if (delta is! String || delta.isEmpty) return;
    _end = event['end_ms'];
    if (!open) {
      open = true;
      _seq++;
      _text.clear();
      _start = event['start_ms'];
      emit(_event('turn.created'));
    }
    final first = _text.isEmpty;
    _text.write(delta);
    emit({
      'type': role == 'user' ? 'input_transcript.added' : 'output_transcript.added',
      'item': {'text': first ? delta.trimLeft() : delta},
      'start_ms': event['start_ms'],
      'end_ms': _end,
    });
    endAfter(quiet);
  }

  void endAfter(Duration quiet) {
    timer?.cancel();
    timer = Timer(quiet, end);
  }

  void end() {
    timer?.cancel();
    if (!open) return;
    open = false;
    emit(_event('turn.done'));
  }

  Map<String, Object?> _event(String type) => {
    'type': type,
    'turn': {'id': 'live_${role}_$_seq', 'role': role, 'start_ms': _start, 'end_ms': _end, 'transcript': text},
  };
}

class _ModelTurn {
  final watch = Stopwatch()..start();
  final calls = <DelegationToolCall>[];
  final text = StringBuffer();
  final done = Completer<void>();
  Duration? firstEvent;
  Map<String, Object?>? usage;
  Object? error;
  void Function(DelegationToolCall)? onCall;
}

/// One delegation that the session's own Responses model works on. The app
/// only runs its tool calls; GPT-Live speaks the final text by itself.
class LiveSessionDelegation implements SessionDelegation {
  LiveSessionDelegation(this.id, this._socket);

  @override
  final String id;
  final LiveApiSocket _socket;
  final _turns = <_ModelTurn>[_ModelTurn()];
  final _unanswered = <String>{};
  int _read = 0;
  bool _abandoned = false;
  int _declined = 0;

  @override
  String? model;

  /// The last response ended without open tool calls (or failed).
  bool finished = false;

  void _onEvent(Map<String, Object?> event) {
    if (finished) return;
    final turn = _turns.last;
    if (LiveApiSocket._map(event['response'])['model'] case final String name) model = name;
    switch (event['type']) {
      case 'response.output_item.done':
        turn.firstEvent ??= turn.watch.elapsed;
        final item = LiveApiSocket._map(event['item']);
        if (item['type'] == 'function_call') {
          final call = DelegationToolCall(
            callId: '${item['call_id'] ?? ''}',
            name: '${item['name'] ?? ''}',
            arguments: '${item['arguments'] ?? ''}',
          );
          turn.calls.add(call);
          _unanswered.add(call.callId);
          if (!_abandoned) turn.onCall?.call(call);
        } else if (item['type'] == 'message' && item['content'] is List) {
          turn.text.writeAll((item['content']! as List).whereType<Map>().map((c) => c['text'] ?? ''));
        }
      case 'response.completed':
        turn.usage = LiveApiSocket._map(LiveApiSocket._map(event['response'])['usage']);
        _end(turn);
      case 'response.failed' || 'response.incomplete' || 'response.cancelled':
        final response = LiveApiSocket._map(event['response']);
        turn.error = DelegationModelException(
          '${LiveApiSocket._map(response['error'])['message'] ?? '${event['type']}'.replaceFirst('.', ' ')}',
        );
        _end(turn);
    }
  }

  void _end(_ModelTurn turn) {
    finished = turn.error != null || turn.calls.isEmpty;
    if (!finished) _turns.add(_ModelTurn());
    turn.done.complete();
    if (_abandoned) _decline();
  }

  @override
  Future<DelegationModelTurn> nextTurn(void Function(DelegationToolCall call) onToolCall) async {
    final turn = _turns[_read++];
    turn.calls.toList().forEach(onToolCall);
    turn.onCall = onToolCall;
    await turn.done.future;
    if (turn.error != null) throw turn.error!;
    return DelegationModelTurn(
      text: turn.text.toString().trim(),
      calls: turn.calls,
      firstEvent: turn.firstEvent,
      usage: turn.usage,
    );
  }

  @override
  bool hasSeen(DelegationImage image) => _socket.hasSeen(image);

  @override
  void reply(Map<String, String> outputs, {List<(DelegationImage, String)> pictures = const []}) {
    if (finished) return;
    for (final MapEntry(:key, :value) in outputs.entries) {
      if (!_unanswered.remove(key)) continue;
      _socket.sendItem({'type': 'function_call_output', 'call_id': key, 'output': value});
    }
    for (final (image, text) in pictures) {
      if (!_socket._fits(image)) continue;
      _socket.sendItem(_socket.pictureItem(image, text));
    }
    if (_socket.historyFull) return _fail('The live session was full. It is being renewed; ask again in a moment.');
    _socket.createResponse();
  }

  void _fail(String why) {
    if (finished) return;
    final turn = _turns.last..error = DelegationModelException(why);
    _unanswered.clear();
    _end(turn);
  }

  /// Every call needs a result or the session cannot go on, so calls nobody
  /// will run are answered as cancelled.
  @override
  void abandon() {
    if (_abandoned || finished) return;
    _abandoned = true;
    _decline();
  }

  void _decline() {
    // Calls of a response that is still running are answered when it ends.
    if (finished || _unanswered.isEmpty || _turns.length < 2 || _turns.last.calls.isNotEmpty) return;
    if (++_declined > 3) {
      finished = true;
      return;
    }
    reply({
      for (final id in _unanswered.toList())
        id: '{"ok":false,"error":"Cancelled by the user. Call no more tools; say only that it was stopped."}',
    });
  }
}
