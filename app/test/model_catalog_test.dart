import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/auth/auth.dart';
import 'package:woi/core/models/model_catalog.dart';
import 'package:woi/core/net/realtime_socket.dart';
import 'package:woi/core/responses/reasoning.dart';
import 'package:woi/core/settings/settings.dart';

class _Socket implements RealtimeSocket {
  _Socket(this.reply);
  final Map<String, Object?> reply;
  bool closed = false;
  @override
  Stream<String> get messages => Stream.value(jsonEncode(reply));
  @override
  Future<void> close([int? code, String? reason]) async => closed = true;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  tearDown(() => registerListedReasoningEfforts(const {}));

  test('reads the Codex list, newest first, without hidden or unrelated models', () {
    final c = ModelCatalog.parse({
      'models': [
        {'slug': 'gpt-6-luna', 'visibility': 'list'},
        {
          'slug': 'gpt-6.10-sol',
          'visibility': 'list',
          'supported_reasoning_levels': [
            {'effort': 'low'},
            {'effort': 'ultra'},
          ],
        },
        {'slug': 'gpt-6.2-sol', 'visibility': 'list'},
        {'slug': 'gpt-9-sol', 'visibility': 'hide'},
        {'slug': 'gpt-image-2'},
        {'slug': 'gpt-4o-transcribe'},
      ],
    });
    expect(c.text, ['gpt-6.10-sol', 'gpt-6.2-sol', 'gpt-6-luna']);
    expect(c.efforts['gpt-6.10-sol'], ['low']);
    expect(c.realtimeListed, isFalse);
    expect(c.realtime, kRealtimeModels);
  });

  test('reads audio models from an API list', () {
    final c = ModelCatalog.parse({
      'data': [
        for (final id in [
          'gpt-realtime-2.1',
          'gpt-realtime-2.2',
          'gpt-realtime-2.2-transcribe',
          'gpt-live-2',
          'whisper-1',
        ])
          {'id': id},
      ],
    });
    expect(c.realtime, ['gpt-realtime-2.2', 'gpt-realtime-2.1']);
    expect(c.live, ['gpt-live-2']);
    expect(c.text, kTextModels);
  });

  test('newest version keeps the family', () {
    const ids = ['gpt-6.3-astra', 'gpt-6.2-sol', 'gpt-6-luna', 'gpt-realtime-2.2', 'gpt-realtime-2.1-mini'];
    expect(newestVersionOf('gpt-6.1-sol', ids), 'gpt-6.2-sol');
    expect(newestVersionOf('gpt-6-luna', ids), 'gpt-6-luna');
    expect(newestVersionOf('gpt-realtime-mini', ids), 'gpt-realtime-2.1-mini');
    expect(newestVersionOf('my-model-2026-01-01', ids), 'my-model-2026-01-01');
  });

  test('a deliberately older selection stays until all are moved', () {
    const catalog = ModelCatalog(
      text: ['gpt-6.2-sol', 'gpt-6-luna'],
      realtime: ['gpt-realtime-2.2', 'gpt-realtime-2.1'],
    );
    final known = const ModelCatalog().all;
    final s = const AppSettings().copyWith(delegateModel: 'gpt-6.1-sol', realtimeModel: 'gpt-realtime-1.5');
    final kept = withLatestModels(s, catalog, known: known);
    expect(kept.delegateModel, 'gpt-6.2-sol');
    expect(kept.realtimeModel, 'gpt-realtime-1.5');
    expect(withLatestModels(s, catalog).realtimeModel, 'gpt-realtime-2.2');
  });

  test('settings round-trip the new fields', () {
    final s = AppSettings.fromJson(
      const AppSettings().copyWith(useLatestModels: false, knownModels: ['gpt-6-luna']).toJson(),
    );
    expect(s.useLatestModels, isFalse);
    expect(s.knownModels, ['gpt-6-luna']);
    expect(AppSettings.fromJson(const {}).useLatestModels, isTrue);
  });

  test('realtime check adds confirmed versions and drops only refused ones', () async {
    final sockets = <_Socket>[];
    final found = await probeRealtimeModels(
      const Credentials(mode: AuthMode.codex, bearerToken: 'token'),
      connect: (uri, headers) async {
        final id = uri.queryParameters['model']!;
        if (id == 'gpt-realtime-2') throw StateError('network');
        final ok = id == 'gpt-realtime-2.2' || kRealtimeModels.contains(id) && id != 'gpt-realtime-1.5';
        final s = _Socket(
          ok
              ? {
                  'type': 'session.created',
                  'session': {'model': id},
                }
              : {
                  'type': 'error',
                  'error': {'code': 'model_not_found'},
                },
        );
        sockets.add(s);
        return s;
      },
    );
    expect(found!.first, 'gpt-realtime-2.2');
    expect(found, contains('gpt-realtime-2'));
    expect(found, isNot(contains('gpt-realtime-1.5')));
    expect(found, isNot(contains('gpt-realtime-3')));
    expect(sockets.every((s) => s.closed), isTrue);
  });

  test('realtime check without any answer reports nothing', () async {
    expect(
      await probeRealtimeModels(
        const Credentials(mode: AuthMode.codex, bearerToken: 'token'),
        connect: (_, _) async => throw StateError('offline'),
      ),
      isNull,
    );
  });
}
