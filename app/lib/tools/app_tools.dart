import '../core/app_actions.dart';
import '../core/notes/note_copy.dart';
import '../core/models/message.dart';
import '../core/voice/voice_backend.dart';
import '../platform/media_viewer.dart';
import 'tool_registry.dart';

/// `note_control` and `app_control`: voice control of every app function,
/// through [AppActions] (the same code the UI buttons run).
List<ToolDefinition> appTools(AppActions actions) => [noteControlTool(actions), appControlTool(actions)];

Future<Map<String, Object?>> _guard(Future<Map<String, Object?>> Function() f) async {
  try {
    return await f();
  } on AppActionError catch (e) {
    if (e.message.startsWith('the user')) throw ToolDenied(e.message);
    throw ToolFailure(e.message);
  }
}

String _need(Map<String, Object?> a, String k, String action) {
  final v = a.strOrNull(k)?.trim();
  if (v == null || v.isEmpty) throw ToolFailure('$action needs "$k"');
  return v;
}

ToolDefinition noteControlTool(AppActions actions) => ToolDefinition(
  spec: const ToolSpec(
    name: 'note_control',
    description:
        'Edit and manage the notes, one per conversation. append: text at the end. insert: text after the line '
        'containing "after" or before the one containing "before", else at the top. replace: find by text. '
        'delete_text: find. undo, redo. new: title. list. switch: name. rename: title, and name for another note. '
        'delete: name, or this note. copy: what, at the cursor. name is title words, "previous" or a number.',
    parameters: {
      'type': 'object',
      'properties': {
        'action': {
          'type': 'string',
          'enum': ['append', 'insert', 'replace', 'delete_text', 'undo', 'redo', 'new', 'list', 'switch', 'rename', 'delete', 'copy'],
        },
        'text': {'type': 'string'},
        'find': {'type': 'string'},
        'after': {'type': 'string'},
        'before': {'type': 'string'},
        'name': {'type': 'string'},
        'title': {'type': 'string'},
        'what': {
          'type': 'string',
          'enum': ['note', 'line', 'paragraph', 'section'],
        },
      },
      'required': ['action'],
    },
  ),
  handler: (args, call) => _guard(() async {
    final action = args.str('action');
    switch (action) {
      case 'append':
        return {'ok': true, 'done': await actions.appendToNote(_need(args, 'text', action))};
      case 'insert':
        return {
          'ok': true,
          'done': await actions.insertInNote(
            _need(args, 'text', action),
            after: args.strOrNull('after'),
            before: args.strOrNull('before'),
          ),
        };
      case 'replace':
        return {'ok': true, 'done': await actions.replaceInNote(_need(args, 'find', action), args.str('text'))};
      case 'delete_text':
        return {'ok': true, 'done': await actions.deleteFromNote(_need(args, 'find', action))};
      case 'undo':
        if (!actions.c.notes.canUndo) throw ToolFailure('nothing to undo in the note');
        actions.noteUndo();
        return {'ok': true};
      case 'redo':
        if (!actions.c.notes.canRedo) throw ToolFailure('nothing to redo in the note');
        actions.noteRedo();
        return {'ok': true};
      case 'new':
        final t = await actions.newNote(title: args.strOrNull('title'));
        actions.showView(HomeView.note);
        return {'ok': true, 'done': t == 'new note' ? 'created a new note' : 'created note "$t"'};
      case 'list':
        final all = await actions.listNotes();
        final cur = actions.c.pipeline.conversation.id;
        return {
          'ok': true,
          'notes': [
            for (final (i, s) in all.take(30).indexed) {'n': i + 1, 'title': s.title, if (s.id == cur) 'current': true},
          ],
        };
      case 'switch':
        final t = await actions.switchNote(_need(args, 'name', action));
        actions.showView(HomeView.note);
        return {'ok': true, 'note': t};
      case 'rename':
        return {'ok': true, 'renamed_to': await actions.renameNote(_need(args, 'title', action), which: args.strOrNull('name'))};
      case 'delete':
        call.onStatus?.call(ToolStatus.awaitingApproval);
        final deleted = await actions.deleteNote(which: args.strOrNull('name'));
        call.onStatus?.call(ToolStatus.running);
        return {'ok': true, 'deleted': deleted};
      case 'copy':
        final what = args.strOrNull('what');
        final scope = NoteCopyScope.parse(what);
        if (scope == null) throw ToolFailure('copy "what" must be note, line, paragraph or section');
        return {'ok': true, 'done': await actions.copyNote(scope)};
      default:
        throw ToolFailure('unknown action "$action"');
    }
  }),
);

ToolDefinition appControlTool(AppActions actions) => ToolDefinition(
  spec: const ToolSpec(
    name: 'app_control',
    description:
        'Control Woi itself. show_view: view = note, chat, terminal, clipboard, agents, settings, split or '
        'single. set_setting: key and value. On/off keys: run_in_terminal, echo_cancellation, '
        'stop_word_detection, auto_screenshot, live_screen_video, camera_replaces_screenshot, thinking_chime, '
        'confirm_commands, fallback_to_direct, web_search, text_model_pointer. In seconds: edit_apply_delay (0, 3, '
        '5, 10 or approval), screenshot_delay, reply_delay, idle_standby (0 = off). Others: theme (light, dark, '
        'system), mic_mode (hands_free, push_to_talk, muted), voice, voice_model, backend (gpt_live, '
        'gpt_live_api_key, direct, api_key), delegate_model (a model name or off), compression_model, '
        'compaction_threshold (tokens), audio_route (phone, media), recording_quality (high, standard, small), stop_words, usage_guard (percent), '
        'live_pointer_control (who clicks and types with GPT-Live: text_model, both, live_only), screen_video_bitrate (kbit/s), screen_video_size (native, half, 1440, 1080, 720 or 540 lines), screen_video_fps (1-30), screenshot_quality (5-100 percent), image_model, image_quality, chat_pane (percent), workspace (folder). '
        'terminal_run: command, and tab (number, title or "new"). terminal_close, terminal_switch: tab. '
        'terminal_rename: tab, title. viewer_open: path. viewer_seek: seconds, relative or with to=true absolute. '
        'apply_edit, reject_edit: the edit preview on screen. undo_edit: "undo that", your last note or file '
        'edit. usage: how much of the ChatGPT plan is left. disconnect, reconnect, clear_chat, compact.',
    parameters: {
      'type': 'object',
      'properties': {
        'action': {
          'type': 'string',
          'enum': [
            'show_view',
            'set_setting',
            'terminal_new',
            'terminal_run',
            'terminal_close',
            'viewer_open',
            'viewer_close',
            'viewer_pause',
            'viewer_play',
            'viewer_seek',
            'apply_edit',
            'reject_edit',
            'undo_edit',
            'usage',
            'disconnect',
            'reconnect',
            'clear_chat',
            'compact',
            'terminal_switch',
            'terminal_rename',
          ],
        },
        'view': {'type': 'string'},
        'key': {'type': 'string'},
        'value': {'type': 'string'},
        'command': {'type': 'string'},
        'tab': {'type': 'string'},
        'path': {'type': 'string'},
        'seconds': {'type': 'number'},
        'to': {'type': 'boolean'},
        'title': {'type': 'string'},
      },
      'required': ['action'],
    },
  ),
  handler: (args, call) => _guard(() async {
    final action = args.str('action');
    switch (action) {
      case 'show_view':
        return {'ok': true, 'view': actions.showViewNamed(_need(args, 'view', action))};
      case 'set_setting':
        return {'ok': true, 'done': await actions.setSetting(_need(args, 'key', action), _need(args, 'value', action))};
      case 'terminal_new':
        return {'ok': true, 'tab': actions.newTerminalTab().title};
      case 'terminal_run':
        if (actions.c.settings.confirmBeforeBash) call.onStatus?.call(ToolStatus.awaitingApproval);
        final tab = await actions.runInTerminalTab(_need(args, 'command', action), tab: args.strOrNull('tab'));
        call.onStatus?.call(ToolStatus.running);
        return {'ok': true, 'tab': tab, 'note': 'typed into the tab; output is visible there'};
      case 'terminal_close':
        final s = actions.findTab(args.strOrNull('tab'));
        actions.closeTerminalTab(s);
        return {'ok': true, 'closed': s.title};
      case 'viewer_open':
        return {'ok': true, 'shown': await actions.openInViewer(_need(args, 'path', action))};
      case 'viewer_close':
        await actions.viewerCommand(ViewerCommand.close);
        return {'ok': true};
      case 'viewer_pause':
        await actions.viewerCommand(ViewerCommand.pause);
        return {'ok': true};
      case 'viewer_play':
        await actions.viewerCommand(ViewerCommand.play);
        return {'ok': true};
      case 'viewer_seek':
        final secs = (args['seconds'] as num?)?.toDouble();
        if (secs == null) throw ToolFailure('viewer_seek needs "seconds"');
        await actions.viewerCommand(args.boolean('to') ? ViewerCommand.seekTo : ViewerCommand.seekBy, seconds: secs);
        return {'ok': true};
      case 'apply_edit':
        if (!actions.applyPendingEdit()) throw ToolFailure('no edit is waiting');
        return {'ok': true};
      case 'reject_edit':
        if (!actions.rejectPendingEdit()) throw ToolFailure('no edit is waiting');
        return {'ok': true};
      case 'undo_edit':
        return {'ok': true, 'done': await actions.undoLastEdit()};
      case 'usage':
        return {'ok': true, ...await actions.usageStatus()};
      case 'disconnect':
        return {
          'ok': true,
          'done': actions.disconnect(),
          'say': 'Confirm briefly, then tell the user to click Retry on the status chip to reconnect.',
        };
      case 'reconnect':
        return {'ok': true, 'done': actions.reconnect()};
      case 'clear_chat':
        call.onStatus?.call(ToolStatus.awaitingApproval);
        final r = await actions.clearChat();
        call.onStatus?.call(ToolStatus.running);
        return {'ok': true, 'done': r};
      case 'compact':
        return {'ok': true, 'done': actions.compactContext()};
      case 'terminal_switch':
        return {'ok': true, 'tab': actions.switchTerminalTab(args.strOrNull('tab'))};
      case 'terminal_rename':
        final s = actions.findTab(args.strOrNull('tab'));
        final t = _need(args, 'title', action);
        actions.renameTerminalTab(s, t);
        return {'ok': true, 'renamed_to': t};
      default:
        throw ToolFailure('unknown action "$action"');
    }
  }),
);
