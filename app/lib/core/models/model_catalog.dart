import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../auth/auth.dart';
import '../net/realtime_socket.dart';
import '../responses/reasoning.dart';
import '../settings/settings.dart';

/// Text models offered before (or without) an account model list.
const kTextModels = ['gpt-6-luna', 'gpt-6.1-sol'];

/// The models Woi offers, newest version first within each kind.
class ModelCatalog {
  const ModelCatalog({
    this.text = kTextModels,
    this.realtime = kRealtimeModels,
    this.live = kVoiceModels,
    this.efforts = const {},
    this.textListed = false,
    this.realtimeListed = false,
    this.liveListed = false,
    this.notice,
    this.checkedAt,
  });

  final List<String> text, realtime, live;

  /// Reasoning levels the account lists per text model.
  final Map<String, List<String>> efforts;

  /// Whether the account itself listed models of that kind; otherwise they are
  /// the choices built into Woi.
  final bool textListed, realtimeListed, liveListed;
  final String? notice;
  final DateTime? checkedAt;

  Iterable<String> get all => [...text, ...realtime, ...live];

  ModelCatalog copyWith({List<String>? realtime, bool? realtimeListed, String? notice}) => ModelCatalog(
    text: text,
    realtime: realtime ?? this.realtime,
    live: live,
    efforts: efforts,
    textListed: textListed,
    realtimeListed: realtimeListed ?? this.realtimeListed,
    liveListed: liveListed,
    notice: notice ?? this.notice,
    checkedAt: checkedAt,
  );

  static ModelCatalog parse(Object? body, {DateTime? now}) {
    final values = body is Map ? body['models'] ?? body['data'] : null;
    if (values is! List) {
      throw const FormatException('The model list has an unexpected format');
    }
    final text = <String>{}, realtime = <String>{}, live = <String>{};
    final efforts = <String, List<String>>{};
    for (final raw in values) {
      if (raw is! Map || raw['visibility'] == 'hide') continue;
      final id = raw['slug'] ?? raw['id'];
      if (id is! String) continue;
      final v = ModelVersion.parse(id);
      if (v == null) continue;
      if (v.family.startsWith('gpt-live')) {
        live.add(id);
      } else if (v.family.startsWith('gpt-realtime')) {
        // Transcription/translation/TTS variants are not conversation models.
        if (v.suffix.isEmpty || v.suffix == '-mini') realtime.add(id);
      } else if (_textSuffix.hasMatch(v.suffix) && v.version.first >= 5) {
        text.add(id);
        final levels = raw['supported_reasoning_levels'];
        if (levels is List) {
          efforts[id] = [
            for (final l in levels)
              if (l is Map && kTextReasoningEffortChoices.contains(l['effort'])) l['effort'] as String,
          ];
        }
      }
    }
    return ModelCatalog(
      text: text.isEmpty ? kTextModels : sortNewestFirst(text),
      realtime: realtime.isEmpty ? kRealtimeModels : sortNewestFirst(realtime),
      live: live.isEmpty ? kVoiceModels : sortNewestFirst(live),
      efforts: efforts,
      textListed: text.isNotEmpty,
      realtimeListed: realtime.isNotEmpty,
      liveListed: live.isNotEmpty,
      checkedAt: now ?? DateTime.now(),
    );
  }

  /// GPT tiers (sol, luna, ...) and plain sizes; not image, audio, search, etc.
  static final _textSuffix = RegExp(r'^(-(astra|sol|terra|luna|mini|nano))?$');
}

/// `gpt-6.1-sol` = family `gpt-*-sol`, version 6.1. Dated snapshots and other
/// unversioned ids do not parse, so they are never moved to another model.
class ModelVersion {
  const ModelVersion(this.family, this.version, this.suffix);
  final String family, suffix;
  final List<int> version;

  static final _pattern = RegExp(r'^(gpt(?:-live|-realtime)?)(?:-(\d{1,2}(?:\.\d{1,3})*))?((?:-[a-z]+)*)$');

  static ModelVersion? parse(String id) {
    final m = _pattern.firstMatch(id.trim());
    if (m == null) return null;
    final number = m[2];
    // `gpt-realtime` is the unnumbered first version; a bare `gpt-foo` is not.
    if (number == null && m[1] != 'gpt-realtime') return null;
    return ModelVersion('${m[1]}-*${m[3]}', (number ?? '0').split('.').map(int.parse).toList(), m[3]!);
  }

  int compareTo(ModelVersion o) {
    for (var i = 0; i < version.length || i < o.version.length; i++) {
      final d = (i < version.length ? version[i] : 0) - (i < o.version.length ? o.version[i] : 0);
      if (d != 0) return d;
    }
    return 0;
  }
}

List<String> sortNewestFirst(Iterable<String> ids) => ids.toList()
  ..sort((a, b) {
    final va = ModelVersion.parse(a), vb = ModelVersion.parse(b);
    final d = va == null || vb == null ? 0 : vb.compareTo(va);
    return d != 0 ? d : a.compareTo(b);
  });

/// The highest version of [model]'s own family in [ids] (or [model] itself).
/// The tier is kept: luna never becomes sol, mini never becomes full size.
String newestVersionOf(String model, Iterable<String> ids) {
  var best = model;
  var version = ModelVersion.parse(model);
  if (version == null) return model;
  for (final id in ids) {
    final v = ModelVersion.parse(id);
    if (v != null && v.family == version!.family && v.compareTo(version) > 0) {
      best = id;
      version = v;
    }
  }
  return best;
}

/// Moves selected models to newer versions of the same family.
///
/// Only a selection that was the newest version already [known] moves, so a
/// deliberately chosen older version stays. [known] null moves every selection.
/// The voice model moves only to one the account lists: a Codex login lists
/// none, and the built-in names are not proof that a newer one works there.
AppSettings withLatestModels(AppSettings s, ModelCatalog catalog, {Iterable<String>? known}) {
  String move(String model, List<String> ids) =>
      known != null && newestVersionOf(model, known) != model ? model : newestVersionOf(model, ids);
  final text = move(s.delegateModel, catalog.text);
  final efforts = reasoningEffortChoices(text);
  return s.copyWith(
    delegateModel: text,
    compressionModel: move(s.compressionModel, catalog.text),
    realtimeModel: move(s.realtimeModel, catalog.realtime),
    voiceModel: catalog.liveListed ? move(s.voiceModel, catalog.live) : s.voiceModel,
    textReasoningEffort: text == s.delegateModel || efforts.isEmpty || efforts.contains(s.textReasoningEffort)
        ? s.textReasoningEffort
        : efforts.contains('medium')
        ? 'medium'
        : efforts.first,
  );
}

/// Realtime ids worth asking for: the known ones and the next few versions.
List<String> realtimeCandidates([List<String> known = kRealtimeModels]) {
  final v = ModelVersion.parse(newestVersionOf('gpt-realtime', known))!.version;
  final major = v.first, minor = v.length > 1 ? v[1] : 0;
  return {
    ...known,
    for (final n in ['$major.${minor + 1}', '$major.${minor + 2}', '${major + 1}', '${major + 1}.1'])
      for (final size in ['', '-mini']) 'gpt-realtime-$n$size',
  }.toList();
}

/// Codex logins get no audio list, but the realtime endpoint names the model it
/// opened or answers `model_not_found`. No audio is sent. A known model is
/// dropped only on that explicit answer, never on a network error.
///
/// gpt-live cannot be checked this way: its endpoint starts a session for any
/// model name, including made-up ones.
Future<List<String>?> probeRealtimeModels(
  Credentials credentials, {
  RealtimeConnector connect = IoRealtimeSocket.connect,
  Duration timeout = const Duration(seconds: 8),
}) async {
  final queue = realtimeCandidates();
  final answers = <String, bool>{};
  Future<void> worker() async {
    while (queue.isNotEmpty) {
      final id = queue.removeAt(0);
      RealtimeSocket? socket;
      try {
        final opening = connect(
          Uri.parse('wss://api.openai.com/v1/realtime').replace(queryParameters: {'model': id}),
          credentials.headers(),
        );
        socket = await opening.timeout(
          timeout,
          onTimeout: () {
            // Close it if it still opens later.
            unawaited(opening.then((s) => s.close(), onError: (_) {}));
            throw TimeoutException('realtime check');
          },
        );
        await for (final raw in socket.messages.timeout(timeout)) {
          final e = jsonDecode(raw);
          if (e is! Map) continue;
          if (e['type'] == 'session.created') {
            final session = e['session'];
            answers[id] = session is Map && session['model'] == id;
            break;
          }
          if (e['type'] == 'error') {
            final error = e['error'];
            if (error is Map && error['code'] == 'model_not_found') {
              answers[id] = false;
            }
            break;
          }
        }
      } catch (_) {
        // No answer: leave this id undecided.
      } finally {
        try {
          await socket?.close();
        } catch (_) {}
      }
    }
  }

  await Future.wait([for (var i = 0; i < 5; i++) worker()]);
  if (!answers.containsValue(true)) return null;
  return sortNewestFirst({
    for (final id in kRealtimeModels)
      if (answers[id] != false) id,
    for (final e in answers.entries)
      if (e.value) e.key,
  });
}

typedef ModelCatalogLoader = Future<ModelCatalog> Function(Credentials credentials);

/// The signed-in account's models. The public API refuses to list models for a
/// Codex login, so that uses the Codex text list plus [probeRealtimeModels].
Future<ModelCatalog> fetchModelCatalog(Credentials credentials) async {
  if (credentials.mode != AuthMode.codex) return _listModels(credentials);
  final (listed, realtime) = await (_listModels(credentials), probeRealtimeModels(credentials)).wait;
  return listed.copyWith(
    realtime: realtime,
    realtimeListed: realtime != null,
    notice: realtime == null ? 'Realtime models could not be checked.' : null,
  );
}

Future<ModelCatalog> _listModels(Credentials credentials) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    return await (() async {
      final req = await client.getUrl(
        Uri.parse(
          credentials.mode == AuthMode.codex
              ? 'https://chatgpt.com/backend-api/codex/models?client_version=$kCodexVersion'
              : 'https://api.openai.com/v1/models',
        ),
      );
      req.followRedirects = false;
      credentials.headers().forEach(req.headers.set);
      req.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final res = await req.close();
      if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
      final bytes = <int>[];
      await for (final chunk in res) {
        bytes.addAll(chunk);
        if (bytes.length > 4 * 1024 * 1024) {
          throw const FormatException('The model list was too large');
        }
      }
      return ModelCatalog.parse(jsonDecode(utf8.decode(bytes)));
    })().timeout(const Duration(seconds: 20));
  } finally {
    client.close(force: true);
  }
}
