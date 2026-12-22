import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/models/message.dart';
import 'package:woi/core/storage/history_store.dart';
import 'package:woi/platform/app_paths.dart';

Conversation _chat({required int messages, String title = 'chat'}) => Conversation()
  ..title = title
  ..messages.addAll([
    for (var i = 0; i < messages; i++)
      Message(
        kind: i.isEven ? MessageKind.user : MessageKind.assistant,
        text: 'message $i "quoted" 안녕 \n${'x' * 300}',
        meta: {
          'list': <Object?>[i],
          'map': <String, Object?>{'deep': i},
        },
      ),
  ]);

void main() {
  late Directory root;
  late AppPaths paths;
  late HistoryStore store;
  File file(Conversation c) => File('${paths.conversationsDir}/${c.id}.json');

  setUp(() async {
    root = await Directory.systemTemp.createTemp('woi-store-');
    paths = AppPaths(dataDir: root.path, homeDir: root.path);
    store = HistoryStore(paths);
    await store.init();
  });
  tearDown(() => root.delete(recursive: true));

  // 20: encoded in place; 600: in an isolate.
  for (final n in [20, 600]) {
    test('a save of $n messages holds the conversation as it was when saved', () async {
      final c = _chat(messages: n);
      final expected = jsonEncode(c.toJson());
      expect(expected.length > HistoryStore.offloadChars, n == 600);
      final saved = store.save(c);
      c.messages.first.text = 'later';
      (c.messages[1].meta['map']! as Map)['deep'] = 'later';
      (c.messages[1].meta['list']! as List).add('later');
      c.messages.removeLast();
      await saved;
      expect(await file(c).readAsString(), expected);
      expect((await store.load(c.id))!.messages, hasLength(n));
      expect(await File('${file(c).path}.tmp').exists(), isFalse);
    });

    test('overlapping saves of $n messages end with the last state', () async {
      final c = _chat(messages: n);
      final saves = <Future<void>>[];
      for (var i = 0; i < 4; i++) {
        c.messages.last.text = 'state $i';
        saves.add(store.save(c));
      }
      // Smaller than before: an encode that finishes first must still wait.
      c.messages.removeRange(1, c.messages.length);
      saves.add(store.save(c));
      await Future.wait(saves);
      expect(jsonDecode(await file(c).readAsString()), jsonDecode(jsonEncode(c.toJson())));
    });

    test('a delete during a save of $n messages leaves no file', () async {
      final c = _chat(messages: n);
      final saved = store.save(c);
      await store.delete(c.id);
      await saved;
      expect(await file(c).exists(), isFalse);
    });

    test('a failed save of $n messages reports its error and the next one works', () async {
      final c = _chat(messages: n);
      c.messages.first.meta['bad'] = double.nan;
      await expectLater(Future.sync(() => store.save(c)), throwsA(isA<JsonUnsupportedObjectError>()));
      c.messages.first.meta.remove('bad');
      await store.save(c);
      expect((await store.load(c.id))!.messages, hasLength(n));
    });
  }

  test('listing parses only new and changed files', () async {
    final a = _chat(messages: 600, title: 'a'), b = _chat(messages: 4, title: 'b');
    await store.save(a);
    await store.save(b);
    await File('${paths.conversationsDir}/broken.json').writeAsString('{');
    Future<Map<String, int>> list() async => {for (final s in await store.list()) s.title: s.messageCount};
    expect(await list(), {'a': 600, 'b': 4});
    store.summariesRead = 0;
    expect(await list(), {'a': 600, 'b': 4});
    // An unreadable file is tried again.
    expect(store.summariesRead, 1);
    // The same length and possibly the same clock tick: still seen.
    b.title = 'c';
    await store.save(b);
    expect(await list(), {'a': 600, 'c': 4});
    await store.delete(a.id);
    expect(await list(), {'c': 4});
    // Written by someone else.
    final other = _chat(messages: 2, title: 'other');
    await file(other).writeAsString(jsonEncode(other.toJson()));
    expect(await list(), {'c': 4, 'other': 2});
  });
}
