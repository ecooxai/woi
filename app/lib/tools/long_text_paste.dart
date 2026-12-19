import 'dart:async';

import '../platform/clipboard_access.dart';
import '../platform/input_control.dart';

/// Enters long text with one paste instead of key by key (12 ms a character
/// with xdotool), then puts the user's clipboard back.
class LongTextPaste {
  LongTextPaste(this._clipboard, this._input, {this.restoreAfter = const Duration(milliseconds: 1500)});

  /// Longer text than this is pasted.
  static const threshold = 200;

  final ClipboardAccess _clipboard;
  final InputControl _input;

  /// The target fetches the clipboard some time after the key arrives.
  final Duration restoreAfter;

  Timer? _timer;
  ClipboardContent? _original;

  Future<TextInputReceipt> paste(String text) async {
    if (_timer != null) {
      // The clipboard still holds the previous long text, not the user's own.
      _timer!.cancel();
      _timer = null;
    } else {
      try {
        _original = await _clipboard.readContent();
      } catch (_) {
        _original = null;
      }
    }
    try {
      await _clipboard.writeText(text);
    } catch (_) {
      // Nothing was entered yet, so typing cannot repeat anything.
      await _input.typeText(text);
      return const TextInputReceipt(delivery: 'dispatched', backend: 'platform_input');
    }
    try {
      await _input.sendKeys(action: KeyAction.paste);
    } finally {
      _timer = Timer(restoreAfter, () => unawaited(_restore(text)));
    }
    return const TextInputReceipt(delivery: 'dispatched', backend: 'clipboard_paste');
  }

  Future<void> _restore(String pasted) async {
    _timer = null;
    final original = _original;
    _original = null;
    if (original == null) return;
    try {
      // Something copied in the meantime stays.
      if (await _clipboard.readText() == pasted) await _clipboard.writeContent(original);
    } catch (_) {
      // The text was entered; only the old clipboard is lost.
    }
  }
}
