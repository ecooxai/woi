import 'package:flutter_test/flutter_test.dart';
import 'package:woi/platform/clipboard_access.dart';
import 'package:woi/tools/long_text_paste.dart';

import 'fakes/fakes.dart';

class _Clipboard implements ClipboardAccess {
  String? value = 'mine';
  bool failWrite = false;
  @override
  Future<String?> readText() async => value;
  @override
  Future<void> writeText(String text) async {
    if (failWrite) throw StateError('clipboard unavailable');
    value = text;
  }
}

void main() {
  late _Clipboard clipboard;
  late FakeInput input;
  late LongTextPaste paste;
  setUp(() {
    clipboard = _Clipboard();
    input = FakeInput();
    paste = LongTextPaste(clipboard, input, restoreAfter: const Duration(milliseconds: 40));
  });
  Future<void> restored() => Future<void>.delayed(const Duration(milliseconds: 90));

  test('pastes once and puts the clipboard back', () async {
    final receipt = await paste.paste('long text');
    expect(receipt.backend, 'clipboard_paste');
    expect(input.log, ['keys ctrl+v']);
    expect(clipboard.value, 'long text');
    await restored();
    expect(clipboard.value, 'mine');
  });

  test('two pastes in a row still restore the first clipboard', () async {
    await paste.paste('one');
    await paste.paste('two');
    await restored();
    expect(clipboard.value, 'mine');
  });

  test('something copied meanwhile stays', () async {
    await paste.paste('long text');
    clipboard.value = 'copied later';
    await restored();
    expect(clipboard.value, 'copied later');
  });

  test('types when the clipboard cannot be written', () async {
    clipboard.failWrite = true;
    await paste.paste('long text');
    expect(input.log, ['type long text']);
  });
}
