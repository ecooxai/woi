import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/notes/note_controller.dart';
import '../../core/notes/note_copy.dart';
import '../../core/notes/note_ops.dart';
import '../../platform/clipboard_access.dart';
import '../theme.dart';
import '../widgets/throttled_builder.dart';
import '../widgets/contextual_find.dart';
import 'markdown_syntax.dart';
import 'markdown_view.dart';
import 'note_image_preview.dart';

/// Highlighted source (the default; checklists and links work there too)
/// or the rendered preview (Format menu or Ctrl+Shift+P; Esc goes back).
enum NoteViewMode { edit, preview }

/// Editor heights below which the footer / the toolbar are left out.
const kNoteFooterMinHeight = 200.0;
const kNoteToolbarMinHeight = 130.0;

class _UndoIntent extends Intent {
  const _UndoIntent();
}

class _RedoIntent extends Intent {
  const _RedoIntent();
}

class _NewlineIntent extends Intent {
  const _NewlineIntent();
}

class _IndentIntent extends Intent {
  const _IndentIntent(this.outdent);
  final bool outdent;
}

class _ToggleCheckIntent extends Intent {
  const _ToggleCheckIntent();
}

class _RunIntent extends Intent {
  const _RunIntent();
}

class _FormatIntent extends Intent {
  const _FormatIntent(this.op);
  final NoteFormat op;
}

class _CopyIntent extends Intent {
  const _CopyIntent(this.scope);
  final NoteCopyScope scope;
}

class _SelectionCopyIntent extends Intent {
  const _SelectionCopyIntent({this.cut = false});
  final bool cut;
}

class _PasteIntent extends Intent {
  const _PasteIntent();
}

class _PreviewIntent extends Intent {
  const _PreviewIntent();
}

/// The Format menu's entries, in menu order.
enum NoteFormat {
  h1('Heading 1', Icons.title_rounded, SingleActivator(LogicalKeyboardKey.digit1, control: true, alt: true)),
  h2('Heading 2', Icons.title_rounded, SingleActivator(LogicalKeyboardKey.digit2, control: true, alt: true)),
  h3('Heading 3', Icons.title_rounded, SingleActivator(LogicalKeyboardKey.digit3, control: true, alt: true)),
  bold('Bold', Icons.format_bold_rounded, SingleActivator(LogicalKeyboardKey.keyB, control: true)),
  italic('Italic', Icons.format_italic_rounded, SingleActivator(LogicalKeyboardKey.keyI, control: true)),
  strike(
    'Strikethrough',
    Icons.format_strikethrough_rounded,
    SingleActivator(LogicalKeyboardKey.keyS, control: true, shift: true),
  ),
  bullet(
    'Bulleted list',
    Icons.format_list_bulleted_rounded,
    SingleActivator(LogicalKeyboardKey.keyL, control: true, shift: true),
  ),
  number(
    'Numbered list',
    Icons.format_list_numbered_rounded,
    SingleActivator(LogicalKeyboardKey.keyO, control: true, shift: true),
  ),
  check('Checklist', Icons.checklist_rounded, SingleActivator(LogicalKeyboardKey.keyX, control: true, shift: true)),
  quote('Quote', Icons.format_quote_rounded, SingleActivator(LogicalKeyboardKey.keyQ, control: true, shift: true)),
  code('Inline code', Icons.code_rounded, SingleActivator(LogicalKeyboardKey.keyE, control: true)),
  codeBlock(
    'Code block',
    Icons.data_object_rounded,
    SingleActivator(LogicalKeyboardKey.keyE, control: true, shift: true),
  ),
  link('Link', Icons.link_rounded, SingleActivator(LogicalKeyboardKey.keyH, control: true, shift: true));

  const NoteFormat(this.label, this.icon, this.shortcut);
  final String label;
  final IconData icon;
  final SingleActivator shortcut;

  /// Menu groups (a divider between them).
  static const groups = [
    [h1, h2, h3],
    [bold, italic, strike, code],
    [bullet, number, check, quote],
    [codeBlock, link],
  ];
}

const _copyNoteKey = SingleActivator(LogicalKeyboardKey.keyC, control: true, shift: true);
const _previewKey = SingleActivator(LogicalKeyboardKey.keyP, control: true, shift: true);

/// The text "Run" sends: the selection, or else the line at the cursor
/// (trimmed). Empty when there is nothing to send.
String runTextFor(TextEditingValue v) {
  final t = v.text;
  final sel = v.selection;
  if (!sel.isValid) return '';
  if (!sel.isCollapsed) return sel.textInside(t).trim();
  final at = sel.baseOffset.clamp(0, t.length);
  final s = at <= 0 ? 0 : t.lastIndexOf('\n', at - 1) + 1;
  var e = t.indexOf('\n', at);
  if (e < 0) e = t.length;
  return t.substring(s, e).trim();
}

/// Action that only claims the key when [enabled] says so (otherwise the
/// key falls through to the text field, e.g. Enter outside a list).
class _FnAction<T extends Intent> extends Action<T> {
  _FnAction(this.fn, {this.enabled});
  final void Function(T intent) fn;
  final bool Function()? enabled;

  @override
  bool isEnabled(T intent) => enabled?.call() ?? true;

  @override
  Object? invoke(T intent) {
    fn(intent);
    return null;
  }
}

final _listLine = RegExp(r'^(\s*)([-*+]|\d{1,9}[.)])(\s+)(\[[ xX]\]\s+)?');

/// The note editor: highlighted Markdown source, live preview (toggle or
/// split), toolbar, clickable checklists, autosave state, undo/redo, word
/// count and the "AI edited" highlight with its Undo chip.
class NoteEditor extends StatefulWidget {
  const NoteEditor({
    super.key,
    required this.notes,
    this.find,
    this.compact = false,
    this.onOpenLink,
    this.initialMode,
    this.onRun,
    this.onCopy,
    this.copied,
    this.clipboard,
    this.onPasteImage,
  });

  final NoteController notes;
  final ClipboardAccess? clipboard;
  final Future<String> Function(ClipboardImage image)? onPasteImage;
  final ContextualFindController? find;

  /// Copies the note or the line / paragraph / H1 section at the cursor and
  /// returns the confirmation label (AppActions.copyNote, shared with voice).
  /// Null: the editor copies to the clipboard itself.
  final Future<String> Function(NoteCopyScope scope)? onCopy;

  /// Copies made elsewhere (voice): the editor shows the same confirmation.
  final ValueListenable<({String label, int seq})?>? copied;

  /// "Run": sends the cursor line or the selection to the assistant as a
  /// user turn. Null disables the button (e.g. while offline).
  final ValueChanged<String>? onRun;

  /// Phone layout: touch-size toolbar, icon-only Format / Copy.
  final bool compact;

  /// Called for clicked links / file paths in the preview.
  final void Function(String target)? onOpenLink;
  final NoteViewMode? initialMode;

  @override
  State<NoteEditor> createState() => NoteEditorState();
}

class NoteEditorState extends State<NoteEditor> {
  static NoteViewMode _lastMode = NoteViewMode.edit;

  late final _ctrl = _FindMarkdownController(text: widget.notes.text)
    ..selection = TextSelection(
      baseOffset: (widget.notes.selectionStart < 0 ? widget.notes.cursorOrEnd : widget.notes.selectionStart).clamp(
        0,
        widget.notes.text.length,
      ),
      extentOffset: (widget.notes.selectionEnd < 0 ? widget.notes.cursorOrEnd : widget.notes.selectionEnd).clamp(
        0,
        widget.notes.text.length,
      ),
    );
  ClipboardAccess get _clipboard => widget.clipboard ?? const SystemClipboardAccess();
  List<TextRange> _findMatches = const [];
  String? _findText;
  bool _findSelection = false;
  NoteViewMode? _modeBeforeFind;
  final _focus = FocusNode(debugLabel: 'note-editor');
  final _previewFocus = FocusNode(debugLabel: 'note-preview');
  final _editScroll = ScrollController();
  final _previewScroll = ScrollController();
  late NoteViewMode _mode = widget.initialMode ?? _lastMode;
  final _formatMenu = MenuController();
  final _copyMenu = MenuController();
  final _copyFirstItem = FocusNode(debugLabel: 'copy-menu-first');
  bool _copyMenuRefocus = false;
  static const _copyMenuWidth = 204.0;

  /// "Copied …" confirmation, cleared by [_copyTimer].
  String? _copyLabel;
  Timer? _copyTimer;
  bool _syncing = false;
  int _aiSeq = -1;

  NoteController get notes => widget.notes;
  NoteViewMode get mode => _effectiveMode;
  MarkdownEditingController get textController => _ctrl;

  NoteViewMode get _effectiveMode => _mode;

  /// Narrow pane (phone, or the note half of the side-by-side view):
  /// icon-only Format / Copy buttons, shorter footer.
  bool _dense = false;

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(_onText);
    notes.addListener(_onNotes);
    widget.copied?.addListener(_onCopied);
    _syncAi();
    _chromeSig = _chromeSignature();
    _attachFind();
  }

  @override
  void didUpdateWidget(NoteEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.find != widget.find) {
      oldWidget.find?.detach(this);
      _attachFind();
    }
    if (oldWidget.notes != widget.notes) {
      oldWidget.notes.removeListener(_onNotes);
      widget.notes.addListener(_onNotes);
      _onNotes();
    }
    if (oldWidget.copied != widget.copied) {
      oldWidget.copied?.removeListener(_onCopied);
      widget.copied?.addListener(_onCopied);
    }
  }

  @override
  void dispose() {
    notes.removeListener(_onNotes);
    widget.find?.detach(this);
    widget.copied?.removeListener(_onCopied);
    _copyTimer?.cancel();
    _ctrl.removeListener(_onText);
    _ctrl.dispose();
    _focus.dispose();
    _copyFirstItem.dispose();
    _previewFocus.dispose();
    _editScroll.dispose();
    _previewScroll.dispose();
    super.dispose();
  }

  void setMode(NoteViewMode m) {
    setState(() {
      _mode = _lastMode = m;
      _chromeSig = _chromeSignature();
    });
    if (m == NoteViewMode.preview) {
      // After the menu closes (it restores focus to where it was).
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _mode == NoteViewMode.preview) _previewFocus.requestFocus();
      });
    } else {
      _focus.requestFocus();
    }
  }

  void _attachFind() {
    widget.find?.attach(this, onQuery: _refreshFind, onNavigate: _revealFind);
    if (widget.find == null) _refreshFind(reveal: false);
  }

  void _refreshFind({bool reveal = true}) {
    final find = widget.find;
    _findText = _ctrl.text;
    _findMatches = findTextRanges(_ctrl.text, find?.query ?? '');
    find?.setMatches(_findMatches.length, reveal: reveal);
    final current = find?.currentMatch ?? -1;
    _ctrl.findRange = current < 0 ? null : _findMatches[current];
    if (_findMatches.isEmpty && _findSelection) {
      _findSelection = false;
      final selection = _ctrl.selection;
      if (selection.isValid && !selection.isCollapsed) {
        _ctrl.selection = TextSelection.collapsed(offset: selection.extentOffset);
      }
    }
    if (find?.query.trim().isEmpty ?? true) {
      final mode = _modeBeforeFind;
      if (mode != null) {
        _modeBeforeFind = null;
        setState(() => _mode = mode);
      }
    }
  }

  void _revealFind(int index) {
    if (index < 0 || index >= _findMatches.length) return;
    final range = _findMatches[index];
    if (_mode == NoteViewMode.preview) {
      _modeBeforeFind ??= _mode;
      // Reveal the exact source match without requesting editor focus or
      // changing the user's saved editing/preview preference.
      setState(() => _mode = NoteViewMode.edit);
    }
    _findSelection = true;
    _ctrl.findRange = range;
    _ctrl.selection = TextSelection(baseOffset: range.start, extentOffset: range.end);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _ctrl.findRange != range) return;
      EditableTextState? editable;
      void visit(Element element) {
        if (element is StatefulElement &&
            element.state is EditableTextState &&
            (element.state as EditableTextState).widget.controller == _ctrl) {
          editable = element.state as EditableTextState;
        } else {
          element.visitChildren(visit);
        }
      }

      context.visitChildElements(visit);
      editable?.bringIntoView(TextPosition(offset: range.start));
    });
  }

  // ------------------------------------------------------------------ sync

  void _onText() {
    // The cursor for "copy this paragraph" (voice reads it later).
    final sel = _ctrl.selection;
    if (sel.isValid) notes.rememberSelection(sel.baseOffset, sel.extentOffset);
    if (_syncing) return;
    if (_ctrl.text != notes.text) notes.setText(_ctrl.text);
    if (_findText != _ctrl.text) _refreshFind(reveal: false);
  }

  void _onNotes() {
    final next = notes.text;
    if (next != _ctrl.text) {
      final old = _ctrl.text;
      var pre = 0;
      final maxPre = math.min(old.length, next.length);
      while (pre < maxPre && old.codeUnitAt(pre) == next.codeUnitAt(pre)) {
        pre++;
      }
      var suf = 0;
      while (suf < old.length - pre &&
          suf < next.length - pre &&
          old.codeUnitAt(old.length - 1 - suf) == next.codeUnitAt(next.length - 1 - suf)) {
        suf++;
      }
      final sel = _ctrl.selection;
      TextSelection nextSel;
      if (!sel.isValid) {
        nextSel = sel;
      } else if (sel.end <= pre) {
        nextSel = sel; // change after the cursor
      } else if (sel.start >= old.length - suf) {
        final d = next.length - old.length;
        nextSel = TextSelection(baseOffset: sel.baseOffset + d, extentOffset: sel.extentOffset + d);
      } else {
        nextSel = TextSelection.collapsed(offset: next.length - suf);
      }
      _syncing = true;
      _ctrl.value = TextEditingValue(
        text: next,
        selection: nextSel.isValid
            ? TextSelection(
                baseOffset: nextSel.baseOffset.clamp(0, next.length),
                extentOffset: nextSel.extentOffset.clamp(0, next.length),
              )
            : nextSel,
      );
      _syncing = false;
    }
    _syncAi();
    if (_findText != _ctrl.text) _refreshFind(reveal: false);
    // Typing notifies on every key; only rebuild the editor's chrome (toolbar,
    // AI chip, preview) when something it shows changed. The text field
    // follows its own controller, the footer has its own throttled listener.
    final sig = _chromeSignature();
    if (sig != _chromeSig && mounted) setState(() => _chromeSig = sig);
  }

  /// What [build] reads from [notes] besides the text: undo / redo state,
  /// the AI edit, and the whole note while the preview shows it.
  Object _chromeSignature() => (
    notes.canUndo,
    notes.canRedo,
    notes.lastAiEdit?.seq,
    notes.conversationId,
    _mode == NoteViewMode.preview ? notes.revision : -1,
  );
  late Object _chromeSig;

  void _syncAi() {
    final ai = notes.lastAiEdit;
    if (ai == null) {
      _ctrl.aiRange = null;
      return;
    }
    _ctrl.aiRange = TextRange(start: ai.start, end: ai.end);
    if (ai.seq != _aiSeq) {
      _aiSeq = ai.seq;
    }
  }

  // --------------------------------------------------------------- editing

  /// Replaces the editor value as one undo step.
  void _apply(TextEditingValue v) {
    notes.breakUndoGroup();
    _ctrl.value = v;
    notes.breakUndoGroup();
  }

  void _wrap(String marker, [String? close]) {
    close ??= marker;
    final v = _ctrl.value;
    final sel = v.selection.isValid ? v.selection : TextSelection.collapsed(offset: v.text.length);
    final t = v.text;
    final inner = sel.textInside(t);
    final before = t.substring(0, sel.start), after = t.substring(sel.end);
    if (before.endsWith(marker) && after.startsWith(close)) {
      // Toggle off.
      final nt = before.substring(0, before.length - marker.length) + inner + after.substring(close.length);
      _apply(
        TextEditingValue(
          text: nt,
          selection: TextSelection(baseOffset: sel.start - marker.length, extentOffset: sel.end - marker.length),
        ),
      );
      return;
    }
    final nt = '$before$marker$inner$close$after';
    _apply(
      TextEditingValue(
        text: nt,
        selection: inner.isEmpty
            ? TextSelection.collapsed(offset: sel.start + marker.length)
            : TextSelection(baseOffset: sel.start + marker.length, extentOffset: sel.end + marker.length),
      ),
    );
    _focus.requestFocus();
  }

  void _link() {
    final v = _ctrl.value;
    final sel = v.selection.isValid ? v.selection : TextSelection.collapsed(offset: v.text.length);
    final inner = sel.textInside(v.text);
    final label = inner.isEmpty ? 'link' : inner;
    final ins = '[$label](https://)';
    final nt = v.text.replaceRange(sel.start, sel.end, ins);
    final urlStart = sel.start + label.length + 3;
    _apply(
      TextEditingValue(
        text: nt,
        selection: TextSelection(baseOffset: urlStart, extentOffset: urlStart + 'https://'.length),
      ),
    );
    _focus.requestFocus();
  }

  (int, int) _lineBounds(String t, int from, int to) {
    final s = from <= 0 ? 0 : t.lastIndexOf('\n', from - 1) + 1;
    var e = t.indexOf('\n', to);
    if (e < 0) e = t.length;
    return (s, e);
  }

  /// Applies [edit] to every line touched by the selection.
  void _editLines(String Function(String line, int index) edit) {
    final v = _ctrl.value;
    final sel = v.selection.isValid ? v.selection : TextSelection.collapsed(offset: v.text.length);
    final (s, e) = _lineBounds(v.text, sel.start, sel.end);
    final lines = v.text.substring(s, e).split('\n');
    final out = [for (var i = 0; i < lines.length; i++) edit(lines[i], i)].join('\n');
    final nt = v.text.replaceRange(s, e, out);
    final delta = out.length - (e - s);
    _apply(
      TextEditingValue(
        text: nt,
        selection: sel.isCollapsed
            ? TextSelection.collapsed(offset: (sel.start + (lines.length == 1 ? delta : 0)).clamp(s, s + out.length))
            : TextSelection(baseOffset: s, extentOffset: s + out.length),
      ),
    );
    _focus.requestFocus();
  }

  /// Makes the touched lines headings of [level]; the same level again
  /// turns them back into plain text.
  void _heading(int level) => _editLines((l, _) {
    final m = RegExp(r'^(#{1,6})\s+').firstMatch(l);
    final rest = m == null ? l : l.substring(m.end);
    return m != null && m.group(1)!.length == level ? rest : '${'#' * level} $rest';
  });

  /// Runs a Format menu entry (also its keyboard shortcut).
  void format(NoteFormat op) {
    if (_mode == NoteViewMode.preview) setMode(NoteViewMode.edit);
    switch (op) {
      case NoteFormat.h1:
        _heading(1);
      case NoteFormat.h2:
        _heading(2);
      case NoteFormat.h3:
        _heading(3);
      case NoteFormat.bold:
        _wrap('**');
      case NoteFormat.italic:
        _wrap('*');
      case NoteFormat.strike:
        _wrap('~~');
      case NoteFormat.code:
        _wrap('`');
      case NoteFormat.bullet:
        _linePrefix('bullet');
      case NoteFormat.number:
        _linePrefix('number');
      case NoteFormat.check:
        _linePrefix('check');
      case NoteFormat.quote:
        _linePrefix('quote');
      case NoteFormat.codeBlock:
        _codeBlock();
      case NoteFormat.link:
        _link();
    }
  }

  void togglePreview() => setMode(_mode == NoteViewMode.preview ? NoteViewMode.edit : NoteViewMode.preview);

  // ------------------------------------------------------------------ copy

  /// Copies [scope] at the cursor and shows "Copied …".
  Future<void> copy(NoteCopyScope scope) async {
    final sel = _ctrl.selection;
    notes.cursor = sel.isValid ? sel.extentOffset : -1;
    final onCopy = widget.onCopy;
    try {
      if (onCopy != null) {
        // The shared action notifies [NoteEditor.copied], which shows it.
        final label = await onCopy(scope);
        if (widget.copied == null) _showCopied(label);
      } else {
        final text = noteCopyText(notes.text, notes.cursorOrEnd, scope);
        if (text.trim().isEmpty) throw StateError('nothing');
        await _clipboard.writeText(text);
        _showCopied(noteCopyLabel(scope, text));
      }
    } catch (error) {
      final empty = noteCopyText(notes.text, notes.cursorOrEnd, scope).trim().isEmpty;
      _showCopied(
        empty ? (scope == NoteCopyScope.note ? 'Nothing to copy' : 'No ${scope.label} here') : 'Copy failed: $error',
        failed: true,
      );
    }
  }

  Future<void> copySelection({bool cut = false}) async {
    final before = _ctrl.value;
    final selection = before.selection;
    if (!selection.isValid || selection.isCollapsed) return;
    try {
      await _clipboard.writeText(selection.textInside(before.text));
      if (!mounted) return;
      if (cut && _ctrl.value == before) {
        notes.breakUndoGroup();
        _ctrl.value = TextEditingValue(
          text: before.text.replaceRange(selection.start, selection.end, ''),
          selection: TextSelection.collapsed(offset: selection.start),
        );
        notes.breakUndoGroup();
      }
      _showCopied(cut ? 'Cut selection' : 'Copied selection');
    } catch (error) {
      _showCopied('Copy failed: $error', failed: true);
    }
  }

  Future<void> paste() async {
    final before = _ctrl.value;
    final conversation = notes.conversationId;
    final revision = notes.revision;
    try {
      final content = await _clipboard.readContent();
      if (content != null && mounted) await _insertClipboardContent(content, before, conversation, revision);
    } catch (error) {
      if (mounted) _showCopied('Paste failed: $error', failed: true);
    }
  }

  /// Public for history actions; the selection at invocation is replaced exactly.
  Future<void> pasteContent(ClipboardContent content) =>
      _insertClipboardContent(content, _ctrl.value, notes.conversationId, notes.revision);

  Future<void> _insertClipboardContent(
    ClipboardContent content,
    TextEditingValue before,
    String conversation,
    int revision,
  ) async {
    var insertion = content.text ?? '';
    if (content.image case final image?) {
      final save = widget.onPasteImage;
      if (save == null) throw UnsupportedError('Image paste is unavailable in this editor');
      final link = await save(image);
      insertion = insertion.isEmpty ? link : '$insertion\n$link';
    }
    if (!mounted || insertion.isEmpty) return;
    final current = _ctrl.value;
    if (conversation != notes.conversationId || revision != notes.revision || current.text != before.text) {
      throw StateError('The note changed before the clipboard could be pasted. Try Paste again.');
    }
    final selection = before.selection;
    final start = (selection.isValid ? selection.start : current.text.length).clamp(0, current.text.length);
    final end = (selection.isValid ? selection.end : start).clamp(start, current.text.length);
    notes.breakUndoGroup();
    _ctrl.value = TextEditingValue(
      text: current.text.replaceRange(start, end, insertion),
      selection: TextSelection.collapsed(offset: start + insertion.length),
    );
    notes.breakUndoGroup();
    _focus.requestFocus();
  }

  Widget _selectionMenu(BuildContext context, EditableTextState editable) {
    final selection = _ctrl.selection;
    final selected = selection.isValid && !selection.isCollapsed;
    void perform(Future<void> Function() action) {
      editable.hideToolbar();
      unawaited(action());
    }

    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: editable.contextMenuAnchors,
      buttonItems: [
        if (selected)
          ContextMenuButtonItem(
            type: ContextMenuButtonType.cut,
            onPressed: () => perform(() => copySelection(cut: true)),
          ),
        if (selected) ContextMenuButtonItem(type: ContextMenuButtonType.copy, onPressed: () => perform(copySelection)),
        ContextMenuButtonItem(type: ContextMenuButtonType.paste, onPressed: () => perform(paste)),
        if (_ctrl.text.isNotEmpty)
          ContextMenuButtonItem(
            type: ContextMenuButtonType.selectAll,
            onPressed: () => editable.selectAll(SelectionChangedCause.toolbar),
          ),
      ],
    );
  }

  bool _copyFailed = false;

  void _onCopied() {
    final c = widget.copied?.value;
    if (c != null) _showCopied(c.label);
  }

  void _showCopied(String label, {bool failed = false}) {
    if (!mounted) return;
    _copyTimer?.cancel();
    setState(() {
      _copyLabel = label;
      _copyFailed = failed;
    });
    _copyTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copyLabel = null);
    });
  }

  @visibleForTesting
  String? get copyLabel => _copyLabel;

  void _linePrefix(String kind) => _editLines((l, i) {
    final m = _listLine.firstMatch(l);
    final indent = m?.group(1) ?? RegExp(r'^\s*').firstMatch(l)!.group(0)!;
    final content = m == null ? l.substring(indent.length) : l.substring(m.end);
    final isCheck = m?.group(4) != null;
    final isNum = m != null && RegExp(r'^\d').hasMatch(m.group(2)!);
    final isBullet = m != null && !isCheck && !isNum;
    switch (kind) {
      case 'check':
        return isCheck ? '$indent$content' : '$indent- [ ] $content';
      case 'number':
        return isNum ? '$indent$content' : '$indent${i + 1}. $content';
      case 'quote':
        return l.startsWith('> ') ? l.substring(2) : '> $l';
      default:
        return isBullet ? '$indent$content' : '$indent- $content';
    }
  });

  void _codeBlock() {
    final v = _ctrl.value;
    final sel = v.selection.isValid ? v.selection : TextSelection.collapsed(offset: v.text.length);
    final inner = sel.textInside(v.text);
    if (!inner.contains('\n') && inner.isNotEmpty) return _wrap('`');
    final before = v.text.substring(0, sel.start);
    final lead = before.isEmpty || before.endsWith('\n') ? '' : '\n';
    final ins = '$lead```\n$inner\n```\n';
    _apply(
      TextEditingValue(
        text: v.text.replaceRange(sel.start, sel.end, ins),
        selection: TextSelection.collapsed(offset: sel.start + lead.length + 4 + inner.length),
      ),
    );
    _focus.requestFocus();
  }

  /// Enter on a list line continues the list (an empty item ends it).
  bool _listAtCursor() {
    final sel = _ctrl.selection;
    if (!sel.isValid || !sel.isCollapsed) return false;
    final (s, e) = _lineBounds(_ctrl.text, sel.start, sel.start);
    return _listLine.hasMatch(_ctrl.text.substring(s, e)) &&
        sel.start >= s + _listLine.firstMatch(_ctrl.text.substring(s, e))!.end;
  }

  void _newline() {
    final v = _ctrl.value;
    final at = v.selection.start;
    final (s, e) = _lineBounds(v.text, at, at);
    final line = v.text.substring(s, e);
    final m = _listLine.firstMatch(line)!;
    if (line.substring(m.end).trim().isEmpty && at == e) {
      // Empty item: end the list.
      _apply(
        TextEditingValue(
          text: v.text.replaceRange(s, e, ''),
          selection: TextSelection.collapsed(offset: s),
        ),
      );
      return;
    }
    var marker = m.group(2)!;
    final n = int.tryParse(marker.substring(0, marker.length - 1));
    if (RegExp(r'^\d').hasMatch(marker) && n != null) marker = '${n + 1}${marker[marker.length - 1]}';
    final cont = '\n${m.group(1)}$marker${m.group(3)}${m.group(4) != null ? '[ ] ' : ''}';
    _ctrl.value = TextEditingValue(
      text: v.text.replaceRange(at, v.selection.end, cont),
      selection: TextSelection.collapsed(offset: at + cont.length),
    );
  }

  bool _onListLine() {
    final sel = _ctrl.selection;
    if (!sel.isValid) return false;
    final (s, e) = _lineBounds(_ctrl.text, sel.start, sel.end);
    return _ctrl.text.substring(s, e).split('\n').any(_listLine.hasMatch);
  }

  void _indent(bool outdent) => _editLines((l, _) {
    if (!_listLine.hasMatch(l)) return l;
    if (!outdent) return '  $l';
    return l.startsWith('  ') ? l.substring(2) : l.trimLeft();
  });

  void toggleCheckAt(int line) {
    final next = toggleChecklistLine(notes.text, line);
    if (next == null) return;
    notes.breakUndoGroup();
    notes.setText(next);
    notes.breakUndoGroup();
  }

  void _toggleCheckAtCursor() {
    final sel = _ctrl.selection;
    if (!sel.isValid) return;
    final line = '\n'.allMatches(_ctrl.text.substring(0, sel.start)).length;
    toggleCheckAt(line);
  }

  /// Sends the selection or cursor line through [NoteEditor.onRun].
  void run() {
    final text = runTextFor(_ctrl.value);
    final onRun = widget.onRun;
    if (onRun == null) return;
    if (text.isEmpty) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(const SnackBar(content: Text('Put the cursor on a line or select text to run it.')));
      return;
    }
    onRun(text);
  }

  void _onTapEditor() {
    final sel = _ctrl.selection;
    if (!sel.isValid || !sel.isCollapsed) return;
    final line = checkboxLineAt(_ctrl.text, sel.baseOffset);
    if (line != null) toggleCheckAt(line);
  }

  // ------------------------------------------------------------------ view

  (int, int)? get _aiLines {
    final ai = notes.lastAiEdit;
    if (ai == null) return null;
    final t = notes.text;
    final a = '\n'.allMatches(t.substring(0, ai.start.clamp(0, t.length))).length;
    final b = '\n'.allMatches(t.substring(0, ai.end.clamp(0, t.length))).length;
    return (a, b);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      _dense = widget.compact || box.maxWidth < 720;
      return _build(box.maxHeight);
    },
  );

  /// Below [kNoteFooterMinHeight] the footer goes, below
  /// [kNoteToolbarMinHeight] the toolbar too, so the text keeps the room
  /// (a short freeform window with the keyboard up).
  // The image links of the last text: a caret move does not scan it again.
  String? _imageText;
  List<String> _imageTargets = const [];

  List<String> _imageTargetsOf(String text) {
    if (_imageText != text) {
      _imageTargets = noteImageTargets(text);
      _imageText = text;
    }
    return _imageTargets;
  }

  Widget _build(double height) {
    final footer = height >= kNoteFooterMinHeight;
    final toolbar = height >= kNoteToolbarMinHeight;
    final m = _effectiveMode;
    final content = m == NoteViewMode.preview
        ? _previewPane()
        : Column(
            children: [
              Expanded(child: _editorPane()),
              if (height > 330)
                ValueListenableBuilder<TextEditingValue>(
                  valueListenable: _ctrl,
                  builder: (context, value, _) {
                    final allTargets = _imageTargetsOf(value.text);
                    if (allTargets.isEmpty) return const SizedBox.shrink();
                    final at = value.selection.isValid ? value.selection.extentOffset.clamp(0, value.text.length) : 0;
                    final lineStart = at == 0 ? 0 : value.text.lastIndexOf('\n', at - 1) + 1;
                    final nextLine = value.text.indexOf('\n', at);
                    final currentTargets = noteImageTargets(
                      value.text.substring(lineStart, nextLine < 0 ? value.text.length : nextLine),
                    );
                    final targets = [
                      ...currentTargets,
                      ...allTargets.where((target) => !currentTargets.contains(target)),
                    ];
                    return Container(
                      key: const ValueKey('note-source-image-previews'),
                      height: 120 + MediaQuery.textScalerOf(context).scale(44),
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
                      decoration: BoxDecoration(
                        border: Border(top: BorderSide(color: WoiColors.stroke)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(bottom: 4),
                            child: Text(
                              currentTargets.isEmpty ? 'Image previews' : 'Image previews · current line first',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: body(11, color: WoiColors.textDim),
                            ),
                          ),
                          Expanded(
                            child: ListView.separated(
                              scrollDirection: Axis.horizontal,
                              itemCount: targets.length.clamp(0, 8),
                              separatorBuilder: (_, _) => const SizedBox(width: 8),
                              itemBuilder: (context, index) {
                                final target = targets[index];
                                final sourceOffset = currentTargets.contains(target)
                                    ? lineStart
                                    : value.text.indexOf(target);
                                final line =
                                    '\n'
                                        .allMatches(value.text.substring(0, sourceOffset < 0 ? 0 : sourceOffset))
                                        .length +
                                    1;
                                return Align(
                                  alignment: Alignment.topLeft,
                                  child: NoteImagePreview(target: target, showLink: true, lineNumber: line),
                                );
                              },
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
            ],
          );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (toolbar) ...[_toolbar(), Container(height: 1, color: WoiColors.stroke)],
        Expanded(
          child: Stack(
            children: [
              Positioned.fill(
                child: AnimatedSwitcher(
                  duration: WoiMotion.medium,
                  child: KeyedSubtree(key: ValueKey(m), child: content),
                ),
              ),
              Positioned(left: 0, right: 0, bottom: 12, child: Center(child: _aiChip())),
              Positioned(top: 8, right: widget.compact ? 8 : 14, child: _copiedToast()),
            ],
          ),
        ),
        if (footer)
          // Word / character count and save state: at most 4 updates a
          // second while typing, in its own layer.
          ThrottledBuilder(listenable: notes, builder: (_) => _footer()),
      ],
    );
  }

  Widget _editorPane() {
    return Shortcuts(
      shortcuts: <ShortcutActivator, Intent>{
        const SingleActivator(LogicalKeyboardKey.keyZ, control: true): const _UndoIntent(),
        const SingleActivator(LogicalKeyboardKey.keyZ, meta: true): const _UndoIntent(),
        const SingleActivator(LogicalKeyboardKey.keyZ, control: true, shift: true): const _RedoIntent(),
        const SingleActivator(LogicalKeyboardKey.keyY, control: true): const _RedoIntent(),
        for (final f in NoteFormat.values) f.shortcut: _FormatIntent(f),
        _copyNoteKey: const _CopyIntent(NoteCopyScope.note),
        const SingleActivator(LogicalKeyboardKey.keyC, control: true): const _SelectionCopyIntent(),
        const SingleActivator(LogicalKeyboardKey.keyC, meta: true): const _SelectionCopyIntent(),
        const SingleActivator(LogicalKeyboardKey.keyX, control: true): const _SelectionCopyIntent(cut: true),
        const SingleActivator(LogicalKeyboardKey.keyX, meta: true): const _SelectionCopyIntent(cut: true),
        const SingleActivator(LogicalKeyboardKey.keyV, control: true): const _PasteIntent(),
        const SingleActivator(LogicalKeyboardKey.keyV, meta: true): const _PasteIntent(),
        _previewKey: const _PreviewIntent(),
        const SingleActivator(LogicalKeyboardKey.enter): const _NewlineIntent(),
        const SingleActivator(LogicalKeyboardKey.numpadEnter): const _NewlineIntent(),
        const SingleActivator(LogicalKeyboardKey.tab): const _IndentIntent(false),
        const SingleActivator(LogicalKeyboardKey.tab, shift: true): const _IndentIntent(true),
        const SingleActivator(LogicalKeyboardKey.enter, control: true): const _ToggleCheckIntent(),
        const SingleActivator(LogicalKeyboardKey.keyR, control: true): const _RunIntent(),
      },
      child: Actions(
        actions: <Type, Action<Intent>>{
          _UndoIntent: _FnAction<_UndoIntent>((_) => notes.undo()),
          _RedoIntent: _FnAction<_RedoIntent>((_) => notes.redo()),
          _FormatIntent: _FnAction<_FormatIntent>((i) => format(i.op)),
          _CopyIntent: _FnAction<_CopyIntent>((i) => copy(i.scope)),
          _SelectionCopyIntent: _FnAction<_SelectionCopyIntent>((i) => unawaited(copySelection(cut: i.cut))),
          _PasteIntent: _FnAction<_PasteIntent>((_) => unawaited(paste())),
          _PreviewIntent: _FnAction<_PreviewIntent>((_) => togglePreview()),
          _NewlineIntent: _FnAction<_NewlineIntent>((_) => _newline(), enabled: _listAtCursor),
          _IndentIntent: _FnAction<_IndentIntent>((i) => _indent(i.outdent), enabled: _onListLine),
          _ToggleCheckIntent: _FnAction<_ToggleCheckIntent>((_) => _toggleCheckAtCursor()),
          _RunIntent: _FnAction<_RunIntent>((_) => run(), enabled: () => widget.onRun != null),
        },
        child: LayoutBuilder(
          builder: (context, box) {
            final hPad = widget.compact ? 18.0 : math.max(28.0, (box.maxWidth - 820) / 2);
            // Own layers: a keystroke repaints the text, not the window
            // around it (on the CPU rasterizer a full-window repaint per key
            // was ~20 ms), and the rest of the frame stays raster-cached.
            return RepaintBoundary(
              child: Scrollbar(
                controller: _editScroll,
                // Always shown: a fading thumb animated ~40 frames per
                // Enter while typing (fade in with the caret scroll, fade out
                // 600 ms later), each a full-window raster on software GL.
                thumbVisibility: true,
                child: RepaintBoundary(
                  child: TextField(
                    key: const ValueKey('note-editor-field'),
                    controller: _ctrl,
                    focusNode: _focus,
                    scrollController: _editScroll,
                    maxLines: null,
                    expands: true,
                    textAlignVertical: TextAlignVertical.top,
                    keyboardType: TextInputType.multiline,
                    cursorColor: WoiColors.cyan,
                    cursorWidth: 2,
                    cursorRadius: const Radius.circular(2),
                    style: MdEditorStyle.base(),
                    onTap: _onTapEditor,
                    contextMenuBuilder: _selectionMenu,
                    enableInteractiveSelection: true,
                    decoration: InputDecoration(
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      filled: false,
                      isCollapsed: true,
                      contentPadding: EdgeInsets.fromLTRB(
                        hPad,
                        widget.compact ? 16 : 24,
                        hPad,
                        widget.compact ? 12 : 16,
                      ),
                      hintText: '# Untitled note\n\nStart typing, or just talk.\nWoi records decisions, todos, facts and paths here as you go.',
                      hintMaxLines: 6,
                      hintStyle: body(15.5, height: 1.62, color: WoiColors.textFaint),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  /// The rendered note; Esc or Ctrl+Shift+P goes back to the source.
  Widget _previewPane() => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.escape): () => setMode(NoteViewMode.edit),
      _previewKey: () => setMode(NoteViewMode.edit),
    },
    child: Focus(focusNode: _previewFocus, autofocus: true, child: _previewBody()),
  );

  Widget _previewBody() => LayoutBuilder(
    builder: (context, box) {
      final hPad = widget.compact ? 18.0 : math.max(28.0, (box.maxWidth - 820) / 2);
      return MarkdownView(
        key: const ValueKey('note-preview'),
        markdown: notes.text,
        clipboard: _clipboard,
        scrollController: _previewScroll,
        onToggleLine: toggleCheckAt,
        onLink: widget.onOpenLink,
        highlightLines: _aiLines,
        padding: EdgeInsets.fromLTRB(hPad, widget.compact ? 16 : 24, hPad, 80),
        emptyHint: Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.sticky_note_2_outlined, size: 40, color: WoiColors.violet.withValues(alpha: 0.7)),
                const SizedBox(height: 12),
                Text('Nothing here yet', style: display(17)),
                const SizedBox(height: 6),
                Text(
                  'Talk to Woi: decisions, todos, facts and paths land in this note.',
                  textAlign: TextAlign.center,
                  style: body(13.5, color: WoiColors.textDim),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );

  Widget _toolbar() {
    final preview = _effectiveMode == NoteViewMode.preview;
    final phone = widget.compact;
    Widget btn(IconData icon, String tip, VoidCallback? onTap, {Key? key}) =>
        _ToolButton(key: key, icon: icon, tooltip: tip, onTap: onTap, compact: phone);
    final height = phone ? kTouchTarget : 32.0;
    final runBtn = Tooltip(
      message: widget.onRun == null ? 'Run (connect first)' : 'Run: send the current line or selection to Woi (Ctrl+R)',
      child: FilledButton.icon(
        key: const ValueKey('note-run'),
        onPressed: widget.onRun == null ? null : run,
        style: FilledButton.styleFrom(
          minimumSize: Size(0, height),
          padding: const EdgeInsets.only(left: 10, right: 14),
          textStyle: body(13, weight: FontWeight.w600),
          backgroundColor: WoiColors.cyan.withValues(alpha: 0.10),
          foregroundColor: WoiColors.cyan,
          elevation: 0,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(WoiRadii.sm + 2)),
          disabledBackgroundColor: WoiColors.glassStrong,
          disabledForegroundColor: WoiColors.textFaint,
        ),
        icon: const Icon(Icons.play_arrow_rounded, size: 18),
        label: const Text('Run'),
      ),
    );
    return Padding(
      padding: EdgeInsets.fromLTRB(phone ? 8 : 14, 8, phone ? 8 : 14, 8),
      child: Row(
        children: [
          _formatButton(height),
          const SizedBox(width: 4),
          btn(Icons.undo_rounded, 'Undo (Ctrl+Z)', notes.canUndo ? notes.undo : null, key: const ValueKey('tb-undo')),
          btn(
            Icons.redo_rounded,
            'Redo (Ctrl+Shift+Z)',
            notes.canRedo ? notes.redo : null,
            key: const ValueKey('tb-redo'),
          ),
          if (preview) ...[const SizedBox(width: 8), Flexible(child: _previewChip(height))],
          const Spacer(),
          _copyButton(height),
          const SizedBox(width: 8),
          runBtn,
        ],
      ),
    );
  }

  /// Quiet text button look shared by Format and Copy.
  ButtonStyle _quiet(double height) => TextButton.styleFrom(
    minimumSize: Size(height, height),
    padding: EdgeInsets.symmetric(horizontal: _dense ? 8 : 10),
    foregroundColor: WoiColors.textDim,
    textStyle: body(13, weight: FontWeight.w600),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(WoiRadii.sm + 2)),
  );

  /// One dropdown for every Markdown format, with its shortcut; the
  /// preview toggle sits at the bottom.
  Widget _formatButton(double height) {
    final preview = _effectiveMode == NoteViewMode.preview;
    final items = <Widget>[];
    for (final (gi, group) in NoteFormat.groups.indexed) {
      if (gi > 0) items.add(const Divider(height: 9));
      for (final f in group) {
        items.add(
          MenuItemButton(
            key: ValueKey('fmt-${f.name}'),
            leadingIcon: f.index <= NoteFormat.h3.index
                ? SizedBox(
                    width: 18,
                    child: Text(
                      'H${f.index + 1}',
                      textAlign: TextAlign.center,
                      style: body(12, weight: FontWeight.w700, color: WoiColors.textDim),
                    ),
                  )
                : Icon(f.icon, size: 18),
            shortcut: f.shortcut,
            onPressed: () => format(f),
            child: Text(f.label),
          ),
        );
      }
    }
    items
      ..add(const Divider(height: 9))
      ..add(
        MenuItemButton(
          key: const ValueKey('fmt-preview'),
          leadingIcon: Icon(preview ? Icons.edit_outlined : Icons.visibility_outlined, size: 18),
          shortcut: _previewKey,
          onPressed: togglePreview,
          child: Text(preview ? 'Back to editing' : 'Preview'),
        ),
      );
    return MenuAnchor(
      controller: _formatMenu,
      menuChildren: items,
      child: Tooltip(
        message: 'Format',
        child: TextButton(
          key: const ValueKey('note-format'),
          style: _quiet(height),
          onPressed: () => _formatMenu.isOpen ? _formatMenu.close() : _formatMenu.open(),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.text_format_rounded, size: 20),
              if (!_dense) ...[const SizedBox(width: 6), const Text('Format')],
              const SizedBox(width: 2),
              const Icon(Icons.arrow_drop_down_rounded, size: 18),
            ],
          ),
        ),
      ),
    );
  }

  Widget _previewChip(double height) => Tooltip(
    message: 'Back to editing (Esc, Ctrl+Shift+P)',
    child: InkWell(
      key: const ValueKey('note-preview-close'),
      onTap: () => setMode(NoteViewMode.edit),
      borderRadius: BorderRadius.circular(999),
      child: Container(
        height: _dense ? 32 : 28,
        padding: const EdgeInsets.only(left: 10, right: 6),
        decoration: BoxDecoration(
          color: WoiColors.violet.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                'Preview',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: body(12, weight: FontWeight.w600, color: WoiColors.violet),
              ),
            ),
            const SizedBox(width: 4),
            Icon(Icons.close_rounded, size: 15, color: WoiColors.violet),
          ],
        ),
      ),
    ),
  );

  /// Copy: a click copies the whole note; long-press / right-click (or the
  /// caret) offers the line, paragraph or H1 section at the cursor.
  Widget _copyButton(double height) {
    final done = _copyLabel != null && !_copyFailed;
    Widget item(NoteCopyScope s, IconData icon, String label, {SingleActivator? shortcut}) => MenuItemButton(
      key: ValueKey('copy-${s.name}'),
      focusNode: s == NoteCopyScope.note ? _copyFirstItem : null,
      leadingIcon: Icon(icon, size: 18),
      shortcut: shortcut,
      onPressed: () => copy(s),
      child: Text(label),
    );
    // Under the button, right-aligned with it (a right-click at the pointer
    // covered the toolbar and ran into the window edge). Focus moves into the
    // menu so Esc and the arrow keys work, and goes back to the editor after.
    void openMenu(BuildContext anchor) {
      final size = (anchor.findRenderObject() as RenderBox?)?.size ?? Size.zero;
      _copyMenuRefocus = _focus.hasFocus;
      _copyMenu.open(position: Offset(size.width - _copyMenuWidth, size.height + 4));
      WidgetsBinding.instance.addPostFrameCallback((_) => _copyFirstItem.requestFocus());
    }

    return MenuAnchor(
      controller: _copyMenu,
      style: const MenuStyle(minimumSize: WidgetStatePropertyAll(Size(_copyMenuWidth, 0))),
      onClose: () {
        if (_copyMenuRefocus && mounted) _focus.requestFocus();
        _copyMenuRefocus = false;
      },
      menuChildren: [
        item(NoteCopyScope.note, Icons.description_outlined, 'Copy note', shortcut: _copyNoteKey),
        const Divider(height: 9),
        item(NoteCopyScope.line, Icons.short_text_rounded, 'Copy line'),
        item(NoteCopyScope.paragraph, Icons.notes_rounded, 'Copy paragraph'),
        item(NoteCopyScope.section, Icons.title_rounded, 'Copy H1 section'),
      ],
      child: Builder(
        builder: (anchor) => GestureDetector(
          onSecondaryTapUp: (_) => openMenu(anchor),
          child: Tooltip(
            message: 'Copy note (Ctrl+Shift+C) · long-press or right-click: line, paragraph, section',
            child: TextButton(
              key: const ValueKey('note-copy'),
              style: _quiet(height)
                  .copyWith(foregroundColor: WidgetStatePropertyAll(done ? WoiColors.mint : WoiColors.textDim)),
              onPressed: () => copy(NoteCopyScope.note),
              onLongPress: () => openMenu(anchor),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(done ? Icons.check_rounded : Icons.content_copy_rounded, size: 17),
                  if (!_dense) ...[const SizedBox(width: 6), Text(done ? 'Copied' : 'Copy')],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Brief "Copied paragraph (3 lines)" under the toolbar's right end.
  Widget _copiedToast() {
    final l = _copyLabel;
    return IgnorePointer(
      child: AnimatedOpacity(
        opacity: l == null ? 0 : 1,
        duration: WoiMotion.fast,
        child: l == null
            ? const SizedBox.shrink()
            : Container(
                key: const ValueKey('note-copied'),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: WoiColors.bg1,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: (_copyFailed ? WoiColors.amber : WoiColors.mint).withValues(alpha: 0.5)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      _copyFailed ? Icons.info_outline_rounded : Icons.check_rounded,
                      size: 14,
                      color: _copyFailed ? WoiColors.amber : WoiColors.mint,
                    ),
                    const SizedBox(width: 6),
                    Text(l, style: body(12, weight: FontWeight.w600)),
                  ],
                ),
              ),
      ),
    );
  }

  Widget _footer() {
    final words = notes.wordCount;
    final saved = notes.dirty
        ? ('Saving', WoiColors.amber, Icons.sync_rounded)
        : notes.savedAt != null
        ? ('Saved', WoiColors.mint, Icons.cloud_done_outlined)
        : notes.isEmpty
        ? ('Empty', WoiColors.textFaint, Icons.edit_note_rounded)
        : ('Saved', WoiColors.mint, Icons.cloud_done_outlined);
    final chars = notes.text.length;
    return Container(
      padding: EdgeInsets.fromLTRB(widget.compact ? 16 : 20, 7, widget.compact ? 16 : 20, 9),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: WoiColors.stroke)),
      ),
      child: Row(
        children: [
          Icon(saved.$3, size: 14, color: saved.$2),
          const SizedBox(width: 6),
          Text(
            saved.$1,
            key: const ValueKey('note-saved'),
            style: body(12, weight: FontWeight.w600, color: saved.$2),
          ),
          const SizedBox(width: 14),
          Text(
            '$words ${words == 1 ? 'word' : 'words'}',
            key: const ValueKey('note-words'),
            style: body(12, color: WoiColors.textDim).copyWith(fontFeatures: kTabular),
          ),
          if (!_dense) ...[
            const SizedBox(width: 10),
            Text(
              '$chars chars',
              style: body(12, color: WoiColors.textFaint).copyWith(fontFeatures: kTabular),
            ),
          ],
          const SizedBox(width: 12),
          Expanded(
            child: _dense
                ? const SizedBox.shrink()
                : Text(
                    'Markdown  ·  Ctrl+Enter toggles a todo  ·  Ctrl+R runs a line  ·  Ctrl+Shift+P preview',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.right,
                    style: body(11.5, color: WoiColors.textFaint),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _aiChip() {
    final ai = notes.lastAiEdit;
    return AnimatedSwitcher(
      duration: WoiMotion.medium,
      switchInCurve: WoiMotion.emphasized,
      transitionBuilder: (c, a) => FadeTransition(
        opacity: a,
        child: SlideTransition(
          position: Tween(begin: const Offset(0, 0.5), end: Offset.zero).animate(a),
          child: c,
        ),
      ),
      child: ai == null
          ? const SizedBox.shrink()
          : Container(
              key: ValueKey('ai-chip-${ai.seq}'),
              constraints: BoxConstraints(maxWidth: widget.compact ? 360 : 560),
              padding: const EdgeInsets.fromLTRB(12, 5, 5, 5),
              decoration: BoxDecoration(
                color: WoiColors.bg1,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: WoiColors.violet.withValues(alpha: 0.45)),
                boxShadow: [BoxShadow(color: WoiColors.shadow, blurRadius: 12, offset: const Offset(0, 4))],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.auto_awesome, size: 16, color: WoiColors.violet),
                  const SizedBox(width: 8),
                  Text(
                    'AI edited',
                    style: body(12.5, weight: FontWeight.w700, color: WoiColors.violet),
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      ai.summary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: body(12.5, color: WoiColors.textDim),
                    ),
                  ),
                  const SizedBox(width: 8),
                  TextButton.icon(
                    key: const ValueKey('ai-undo'),
                    onPressed: notes.undoAiEdit,
                    style: TextButton.styleFrom(
                      foregroundColor: WoiColors.violet,
                      backgroundColor: WoiColors.violet.withValues(alpha: 0.10),
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      minimumSize: const Size(0, 32),
                      shape: const StadiumBorder(),
                    ),
                    icon: const Icon(Icons.undo_rounded, size: 16),
                    label: Text('Undo', style: body(12.5, weight: FontWeight.w600)),
                  ),
                  IconButton(
                    key: const ValueKey('ai-dismiss'),
                    tooltip: 'Keep',
                    onPressed: notes.dismissAiEdit,
                    iconSize: 16,
                    style: IconButton.styleFrom(minimumSize: const Size(32, 32), foregroundColor: WoiColors.textDim),
                    icon: const Icon(Icons.check_rounded),
                  ),
                ],
              ),
            ),
    );
  }
}

class _ToolButton extends StatelessWidget {
  const _ToolButton({super.key, required this.icon, required this.tooltip, this.onTap, this.compact = false});
  final IconData icon;
  final String tooltip;
  final VoidCallback? onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: tooltip,
    child: InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: SizedBox(
        width: compact ? 40 : 34,
        height: compact ? 40 : 34,
        child: Icon(
          icon,
          size: 19,
          color: onTap == null ? WoiColors.textFaint.withValues(alpha: 0.5) : WoiColors.textDim,
        ),
      ),
    ),
  );
}

/// Keep the current find result visible while keyboard focus stays in the
/// floating input. Existing Markdown, composing, and AI-edit styles survive.
class _FindMarkdownController extends MarkdownEditingController {
  _FindMarkdownController({super.text});

  TextRange? _findRange;
  TextRange? get findRange => _findRange;
  set findRange(TextRange? value) {
    if (_findRange == value) return;
    _findRange = value;
    notifyListeners();
  }

  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) {
    final source = super.buildTextSpan(context: context, style: style, withComposing: withComposing);
    final range = _findRange;
    if (range == null || range.end > text.length) return source;
    // The same source span and range give the same span object back, so a
    // caret move while finding does not lay the note out again.
    final color = WoiColors.cyan.withValues(alpha: 0.3);
    final cached = _highlighted;
    if (cached != null && identical(source, _highlightSource) && _highlightKey == (range, color)) return cached;
    var offset = 0;
    InlineSpan highlight(InlineSpan span) {
      if (span is TextSpan && span.children == null) {
        final end = offset + (span.text?.length ?? 0);
        if (end <= range.start || offset >= range.end) {
          offset = end;
          return span;
        }
      }
      if (span is! TextSpan) {
        offset += span.toPlainText().length;
        return span;
      }
      final children = <InlineSpan>[];
      final content = span.text;
      if (content != null) {
        final start = offset;
        offset += content.length;
        final from = (range.start - start).clamp(0, content.length);
        final to = (range.end - start).clamp(0, content.length);
        if (from >= to) {
          children.add(TextSpan(text: content));
        } else {
          if (from > 0) children.add(TextSpan(text: content.substring(0, from)));
          children.add(
            TextSpan(
              text: content.substring(from, to),
              style: TextStyle(backgroundColor: color),
            ),
          );
          if (to < content.length) children.add(TextSpan(text: content.substring(to)));
        }
      }
      for (final child in span.children ?? const <InlineSpan>[]) {
        children.add(highlight(child));
      }
      return TextSpan(style: span.style, children: children);
    }

    _highlightSource = source;
    _highlightKey = (range, color);
    return _highlighted = highlight(source) as TextSpan;
  }

  TextSpan? _highlightSource;
  Object? _highlightKey;
  TextSpan? _highlighted;
}
