part of 'model_click_lab_backend.dart';

/// GPT-Live models with documented video input. They are listed in this lab
/// only; Woi's own voice model selection is not changed by this list.
const kClickLabLiveModels = ['gpt-live-1.2'];

const _liveVideoNote =
    'GPT-Live sight test: the screenshot is offered as an image first. If that '
    'is rejected, the same pixels are sent as a still video. No other model is used.';
const _liveInstructions =
    'You are a visual coordinate locator in a controlled button test. Speak English. '
    'You receive one still screenshot, as an image or as a video that never changes. '
    'Use only what you actually see in it. Never delegate, never guess and never ask back. '
    'For a request to click, say only: click x NUMBER, y NUMBER. For a request to move '
    'the pointer without clicking, say only: move x NUMBER, y NUMBER. Say the numbers as '
    'digits. They are absolute screenshot pixels, origin top-left, for the center of the '
    'requested button. If you receive no picture or video, say only: no picture.';
final _liveModel = RegExp(r'^gpt-live-(\d+)\.(\d+)$');
final _liveId = RegExp(r'^[A-Za-z0-9_-]{1,200}$');
final _livePoint = RegExp(
  r'\b(click|move)\b[^0-9-]{0,30}?\bx\b\s*[:=]?\s*(-?\d[\d,]*)[^0-9-]{0,12}?\by\b\s*[:=]?\s*(-?\d[\d,]*)',
  caseSensitive: false,
);
final _liveBlind = RegExp(
  r"\bno (picture|video|image|screenshot)\b|\b(can't|cannot|can’t|don't|do not|don’t|not) (currently )?(see|seeing|receive|receiving|have)\b",
  caseSensitive: false,
);

bool _liveSeesVideo(String id) {
  final version = _liveModel.firstMatch(id);
  if (version == null) return false;
  final major = int.parse(version[1]!), minor = int.parse(version[2]!);
  return major > 1 || major == 1 && minor >= 2;
}

class _LabLive {
  _LabLive(this.id, this.model, this.mode, this.revision);
  final String id, model;
  final AuthMode mode;
  final int revision;
  final started = Completer<void>();
  final ended = Completer<void>();
  final changes = StreamController<void>.broadcast();
  final errors = <String>[];
  final turns = <String>[];
  final fragments = StringBuffer();
  HttpClient? client;
  WebSocket? socket;
  Timer? expiry;
  Object? usage;
  String? imageResult, imageError;
  int acknowledged = 0, received = 0, delegations = 0;
  bool inUse = false;

  bool get codex => mode == AuthMode.codex;
  String get transcript => [...turns, fragments.toString()].join(' ').trim();

  void send(Map<String, Object?> event) => socket!.add(jsonEncode(event));

  /// The Codex login and the public API name the same actions differently.
  Map<String, Object?> say(String text) => codex
      ? {
          'type': 'session.context.append',
          'content': [
            {'type': 'input_text', 'text': text},
          ],
        }
      : {
          'type': 'session.instructions.append',
          'delegation_id': null,
          'content': text,
        };

  Map<String, Object?> picture(Object? screenshot) {
    final content = [
      {'type': 'input_image', 'image_url': screenshot},
    ];
    return codex
        ? {'type': 'session.context.append', 'content': content}
        : {
            'type': 'session.thinking.append',
            'delegation_id': null,
            'content': content,
          };
  }

  void fail(String message) {
    if (!ended.isCompleted) {
      errors.add(message);
      ended.complete();
    }
    if (!changes.isClosed) changes.add(null);
  }

  /// Waits until [test] holds; false when [limit] passes or the call ends.
  Future<bool> until(bool Function() test, Duration limit) async {
    final watch = Stopwatch()..start();
    while (!test()) {
      final left = limit - watch.elapsed;
      if (ended.isCompleted || left <= Duration.zero) return false;
      await Future.any([changes.stream.first, ended.future])
          .timeout(left, onTimeout: () {})
          .catchError((Object _) {});
    }
    return true;
  }
}

extension _LiveClickLab on AppModelClickLabBackend {
  ModelClickLabException _liveError(
    String code,
    String message, [
    int? status,
  ]) => ModelClickLabException(code, message, status: status ?? 502);

  Future<Map<String, Object?>> _startLive(Map<String, Object?> input) async {
    final model = input['model'], sdp = input['sdp'];
    final revision = input['connection_revision'];
    if (input.keys.any(
          (k) => !{'step', 'model', 'sdp', 'connection_revision'}.contains(k),
        ) ||
        model is! String ||
        !_liveSeesVideo(model) ||
        sdp is! String ||
        !sdp.startsWith('v=0') ||
        sdp.length > 64 * 1024 ||
        revision != null && revision is! int) {
      throw _liveError(
        'invalid_live_request',
        'Choose a GPT-Live model with video input and send a WebRTC offer.',
        400,
      );
    }
    if (_lives.length >= 3) {
      throw _liveError(
        'lab_busy',
        'Three GPT-Live tests are already open.',
        429,
      );
    }
    final lease = await _lease(revision as int?);
    final random = Random.secure();
    final live = _LabLive(
      List.generate(
        16,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join(),
      model,
      lease.mode,
      lease.revision,
    );
    _lives[live.id] = live;
    try {
      final credentials = lease.credentials;
      if (credentials == null) {
        throw _liveError(
          'authentication_error',
          'No credentials are configured for the selected connection.',
          401,
        );
      }
      final client = live.client = _client();
      final headers = credentials.headers(live: true);
      final session = {
        'model': model,
        'instructions': _liveInstructions,
        if (live.codex)
          'audio': {
            'output': {'voice': _settings().liveVoice},
          },
        'delegation': {'type': 'client'},
      };
      final (answer, sideband) = await _bounded(
        () async {
          final request = await client.postUrl(
            live.codex ? _codexLive : _apiLive,
          );
          request.followRedirects = false;
          headers.forEach(request.headers.set);
          request.headers.contentType = ContentType.json;
          request.add(
            utf8.encode(
              jsonEncode(
                live.codex
                    ? {'sdp': sdp, 'session': session}
                    : {
                        'session': session,
                        'transport': {'type': 'webrtc', 'sdp': sdp},
                      },
              ),
            ),
          );
          final response = await request.close();
          final text = utf8.decode(
            await _collect(response, 256 * 1024),
            allowMalformed: true,
          );
          if (response.statusCode < 200 || response.statusCode >= 300) {
            throw _apiError(response.statusCode, text);
          }
          Object? answer, id;
          if (live.codex) {
            answer = text;
            id = Uri.tryParse(
              response.headers.value(HttpHeaders.locationHeader) ?? '',
            )?.pathSegments.where((s) => s.isNotEmpty).lastOrNull;
          } else {
            final body = _object(jsonDecode(text));
            answer = _maybeObject(body['transport'])['sdp'];
            id = _maybeObject(body['session'])['id'];
          }
          if (answer is! String ||
              !answer.trimLeft().startsWith('v=') ||
              id is! String ||
              !_liveId.hasMatch(id)) {
            throw _liveError(
              'invalid_output',
              'GPT-Live did not return a usable connection answer.',
            );
          }
          final base = live.codex
              ? _codexLiveSideband
              : _apiLive.replace(
                  scheme: _apiLive.scheme == 'http' ? 'ws' : 'wss',
                );
          return (
            answer,
            base.replace(
              pathSegments: [
                ...base.pathSegments,
                id,
                if (!live.codex) 'attach',
              ],
            ),
          );
        }(),
        const Duration(seconds: 25),
        () => client.close(force: true),
      );
      // A page that disappears must not leave a billed session running.
      live.expiry = Timer(trialTimeout, () => _endLive(live));
      // Media can only connect once the page has this answer, so the event
      // connection continues in the background.
      unawaited(_attachLive(live, sideband, headers));
      return {
        'live_id': live.id,
        'sdp': answer,
        'video_accepted': RegExp(r'm=video [1-9][^\0]*?a=(recvonly|sendrecv)')
            .hasMatch(answer),
      };
    } catch (error) {
      _endLive(live);
      if (error is ModelClickLabException) {
        throw _liveError(error.code, _safe(error), error.status);
      }
      throw _liveError('transport_error', _safe(error));
    } finally {
      _release();
    }
  }

  Future<void> _attachLive(
    _LabLive live,
    Uri endpoint,
    Map<String, String> headers,
  ) async {
    try {
      final socket = await WebSocket.connect(
        endpoint.toString(),
        headers: headers,
        customClient: live.client,
      ).timeout(const Duration(seconds: 20));
      if (_closed || !_lives.containsKey(live.id)) {
        unawaited(socket.close());
        return;
      }
      live.socket = socket;
      _sockets.add(socket);
      socket.listen(
        (frame) {
          try {
            _observeLive(live, frame);
          } catch (error) {
            live.fail(_safe(error));
          }
        },
        onError: (Object error) => live.fail(_safe(error)),
        onDone: () => live.fail('GPT-Live closed the connection.'),
      );
    } catch (error) {
      live.fail(_safe(error));
    }
  }

  void _observeLive(_LabLive live, Object? frame) {
    final text = frame is String
        ? frame
        : utf8.decode((frame as List).cast<int>());
    live.received += text.length;
    // The event connection also carries audio, so allow more than a text reply.
    if (live.received > 8 * _maxProviderBytes) {
      throw _liveError(
        'provider_response_limit',
        'GPT-Live sent too much data.',
      );
    }
    final event = _object(jsonDecode(text));
    switch (event['type']) {
      case 'session.started':
        if (!live.started.isCompleted) live.started.complete();
      case 'error':
        final error = _maybeObject(event['error']);
        live.errors.add(_safe(error['message'] ?? error));
      case 'session.context.appended' || 'session.thinking.appended':
        live.acknowledged++;
      case 'session.usage.updated' || 'session.closed':
        live.usage = event['usage'] ?? live.usage;
        if (event['type'] == 'session.closed') {
          live.fail('GPT-Live ended the session.');
        }
      case 'turn.done':
        final turn = _maybeObject(event['turn']);
        final said = turn['transcript'];
        if (turn['role'] == 'assistant' && said is String) live.turns.add(said);
      case 'session.output_transcript.delta':
        live.fragments.write(event['delta'] ?? '');
      case 'delegation.created' || 'session.delegation.created':
        // Nobody else may answer: hand the question back to the model itself.
        final id =
            _maybeObject(event['item'])['id'] ??
            _maybeObject(event['delegation'])['id'];
        if (id is! String || ++live.delegations > 3) break;
        const reply =
            'No helper can see the screenshot. Answer now from your own view: '
            'click or move, then x and y in digits, or say: no picture.';
        live.send(
          live.codex
              ? {
                  'type': 'delegation.context.append',
                  'delegation_item_id': id,
                  'content': [
                    {'type': 'input_text', 'text': reply},
                  ],
                }
              : {
                  'type': 'session.instructions.append',
                  'delegation_id': id,
                  'content': reply,
                },
        );
      default:
        return;
    }
    if (!live.changes.isClosed) live.changes.add(null);
  }

  _LabLive _findLive(Map<String, Object?> trial) {
    final live = _lives[trial['live_id']];
    if (live == null || live.model != trial['model'] || live.inUse) {
      throw _liveError(
        'live_session_missing',
        'This GPT-Live test has ended. Start a new trial.',
        409,
      );
    }
    if (live.revision != _revision) {
      throw _liveError(
        'connection_changed',
        'The connection changed. Start a new trial.',
        409,
      );
    }
    return live;
  }

  Future<void> _liveReady(_LabLive live) async {
    if (!await live.until(
      () => live.started.isCompleted && live.socket != null,
      const Duration(seconds: 20),
    )) {
      throw _liveError(
        'live_not_started',
        live.errors.lastOrNull ?? 'GPT-Live did not start in time.',
      );
    }
  }

  /// Offers the PNG itself and reports whether the model route accepts it.
  Future<Map<String, Object?>> _offerLiveImage(
    Map<String, Object?> input,
  ) async {
    final trial = _validate({...input}..remove('step'));
    final live = _findLive(trial);
    live.inUse = true;
    try {
      await _liveReady(live);
      final errors = live.errors.length, accepted = live.acknowledged;
      live.send(live.picture(trial['screenshot']));
      await live.until(
        () => live.errors.length > errors || live.acknowledged > accepted,
        const Duration(seconds: 5),
      );
      if (live.ended.isCompleted) {
        throw _liveError('live_closed', live.errors.last);
      }
      final rejected = live.errors.length > errors;
      live.imageError = rejected ? live.errors.last : null;
      live.imageResult = rejected
          ? 'rejected'
          : live.acknowledged > accepted
          ? 'accepted'
          : 'unanswered';
      return {
        'live_id': live.id,
        'image': live.imageResult,
        'image_error': live.imageError,
      };
    } catch (_) {
      _endLive(live);
      rethrow;
    } finally {
      live.inUse = false;
    }
  }

  Future<Map<String, Object?>> _liveTrial(
    Map<String, Object?> trial,
    _ProviderTiming timing,
    Duration timeout,
    Map<String, Object?> output,
  ) async {
    final live = _findLive(trial);
    live.inUse = true;
    live.expiry?.cancel();
    final video = _maybeObject(trial['live_video']);
    final asImage = live.imageResult == 'accepted';
    output.addAll({
      'input_mode': asImage ? 'image' : 'still_video',
      'image_input': live.imageResult ?? 'not_tried',
      'image_input_error': live.imageError,
      'video': asImage ? null : video,
    });
    final question = jsonEncode(
      live.say(
        'The ${asImage ? 'image' : 'video'} now shows the screenshot, '
        '${trial['width']} x ${trial['height']} pixels. '
        'User instruction: ${trial['instruction']}\n'
        'Answer now with the action, x and y in digits.',
      ),
    );
    timing.start(
      utf8.encode(question).length,
      'dart_io.websocket_add_enqueued',
      'Offsets start when the question is sent to an already running GPT-Live session. Connection setup, '
          'the image attempt and sending the still video happen before this and are not included. '
          'request_payload_bytes is the question only.',
    );
    try {
      if (!asImage && (video['frames_sent'] as num? ?? 0) < 1) {
        throw _liveError(
          'video_not_sent',
          'The browser did not send the still video, so GPT-Live was not asked.',
        );
      }
      return await _bounded(
        () async {
          await _liveReady(live);
          live.turns.clear();
          live.fragments.clear();
          final errors = live.errors.length;
          live.socket!.add(question);
          timing.enqueued();
          bool answered() =>
              _livePoint.hasMatch(live.transcript) ||
              _liveBlind.hasMatch(live.transcript);
          await live.until(() {
            if (live.transcript.isNotEmpty) {
              timing.firstOutput ??= timing.elapsed;
              timing.firstOutputSource ??= 'transcript';
            }
            return answered() || live.errors.length > errors;
          }, const Duration(seconds: 30));
          // Public API transcripts have no end marker: wait until they stop
          // growing, or the last digits of a coordinate could be missing.
          var seen = '';
          while (answered() && seen != live.transcript) {
            seen = live.transcript;
            if (live.fragments.isEmpty) break;
            await Future<void>.delayed(const Duration(milliseconds: 900));
          }
          final said = _clip(_safe(live.transcript), 600);
          output['raw_output'] = {'text': said};
          final points = _livePoint.allMatches(live.transcript).toList();
          if (points.isEmpty) {
            if (_liveBlind.hasMatch(live.transcript)) {
              throw _liveError(
                'video_not_visible',
                'GPT-Live answered, but says it sees no picture: "$said".'
                    '${live.codex ? ' The Codex login has not been seen passing video to the model; try an API key.' : ''}',
                422,
              );
            }
            if (live.errors.length > errors) {
              throw _liveError('provider_error', live.errors.last);
            }
            throw said.isEmpty
                ? _liveError(
                    'no_answer',
                    'GPT-Live did not answer in time.',
                    504,
                  )
                : _liveError(
                    'invalid_output',
                    'GPT-Live did not say one position: "$said".',
                    422,
                  );
          }
          final point = points.last;
          int digits(int group) => int.parse(point[group]!.replaceAll(',', ''));
          timing.finish('completed');
          return <String, Object?>{
            'calls': [
              {
                'name': 'screen_action',
                'arguments': {
                  'action': point[1]!.toLowerCase(),
                  'x': digits(2),
                  'y': digits(3),
                },
              },
            ],
            'text': said,
            'usage': live.usage,
            'resolved_model': null,
            'provider_status': 'completed',
          };
        }(),
        timeout,
        () => _endLive(live),
      );
    } finally {
      _endLive(live);
    }
  }

  void _endLive(_LabLive live) {
    if (_lives.remove(live.id) == null) return;
    live.expiry?.cancel();
    final socket = live.socket, client = live.client;
    if (socket != null) {
      try {
        live.send({'type': 'session.close'});
      } catch (_) {
        /* already closed by the provider */
      }
      _sockets.remove(socket);
      unawaited(socket.close());
    }
    if (!live.ended.isCompleted) live.ended.complete();
    unawaited(live.changes.close());
    if (client != null) {
      _clients.remove(client);
      // Not forced: the close request above still has to leave.
      client.close();
    }
  }
}
