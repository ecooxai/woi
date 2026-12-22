import 'package:flutter_test/flutter_test.dart';
import 'package:woi/core/settings/settings.dart';
import 'package:woi/platform/key_chords.dart' show PasteKeys;
import 'package:woi/core/auth/auth.dart';

import 'package:woi/core/voice/backend_factory.dart';
import 'package:woi/core/voice/realtime_ws_backend.dart';

void main() {
  test('text thinking defaults to medium, persists, and never reconnects voice', () {
    const defaults = AppSettings();
    expect(defaults.textReasoningEffort, 'medium');
    expect(AppSettings.fromJson(const {}).textReasoningEffort, 'medium');
    for (final effort in AppSettings.textReasoningEffortChoices) {
      final changed = defaults.copyWith(textReasoningEffort: effort);
      expect(AppSettings.fromJson(changed.toJson()).textReasoningEffort, effort);
      expect(changed.sessionDiffers(defaults), isFalse);
    }
    expect(AppSettings.fromJson(const {'textReasoningEffort': 'bad'}).textReasoningEffort, 'medium');
    expect(defaults.copyWith(textReasoningEffort: 'bad').textReasoningEffort, 'medium');
    expect(AppSettings.textReasoningEffortChoicesFor('gpt-6-luna'), contains('none'));
    expect(AppSettings.textReasoningEffortChoicesFor('gpt-6.1-sol'), isNot(contains('none')));
    expect(AppSettings.textReasoningEffortChoicesFor('gpt-4.1'), isEmpty);
    expect(AppSettings.fromJson(defaults.copyWith(idleStandbySeconds: 30).toJson()).idleStandbySeconds, 30);
  });

  test('image output choices persist and pointer routing refreshes session tools', () {
    final d = AppSettings.fromJson(const {});
    expect(d.textModelEnabled, isTrue);
    final alone = AppSettings.fromJson(d.copyWith(textModelEnabled: false, useLunaPointer: true).toJson());
    expect((alone.textModelEnabled, alone.delegateModel), (false, d.delegateModel));
    expect((alone.webSearchEnabled, alone.webSearchActive, alone.lunaPointerActive), (true, false, false));
    // The pointer switch: on for realtime, off for GPT-Live, each kept apart.
    final realtime = d.copyWith(backendMode: BackendMode.direct);
    expect((realtime.lunaPointerActive, d.copyWith(backendMode: BackendMode.gptLive).lunaPointerActive), (true, false));
    final live = AppSettings.fromJson(
      realtime.copyWith(backendMode: BackendMode.apiKeyLive).withPointerAgent(true).toJson(),
    );
    expect((live.lunaPointerActive, live.withPointerAgent(false).useLunaPointer), (true, true));
    expect(
      (d.screenshotJpegQuality, AppSettings.fromJson({'screenshotJpegQuality': 1}).screenshotJpegQuality),
      (50, 5),
    );
    expect(d.sessionDiffers(d.copyWith(textModelEnabled: false)), isTrue);
    expect(d.imageModel, 'gpt-image-2.6-flare');
    expect(d.imageQuality, 'low');
    expect(d.imageSize, '1024x1024');
    expect(d.imageFormat, 'jpeg');
    expect(d.webSearchEnabled, isTrue);
    expect(d.useLunaPointer, isTrue);
    final changed = d.copyWith(
      imageModel: 'tenant-image-model',
      imageQuality: 'high',
      imageSize: '1536x1024',
      imageFormat: 'png',
      useLunaPointer: false,
    );
    final restored = AppSettings.fromJson(changed.toJson());
    expect(restored.imageModel, 'tenant-image-model');
    expect(restored.imageQuality, 'high');
    expect(restored.imageSize, '1536x1024');
    expect(restored.imageFormat, 'png');
    expect(restored.useLunaPointer, isFalse);
    expect(
      changed.withPointerAgent(d.pointerAgentOn).copyWith(useLunaPointer: true).sessionDiffers(d),
      isFalse,
      reason: 'Image output choices apply to subsequent generation calls',
    );
    expect(
      d.withPointerAgent(!d.pointerAgentOn).sessionDiffers(d),
      isTrue,
      reason: 'Changing the pointer agent refreshes control_pointer schema availability',
    );
    final searchOff = d.copyWith(webSearchEnabled: false);
    expect(AppSettings.fromJson(searchOff.toJson()).webSearchEnabled, isFalse);
    expect(searchOff.sessionDiffers(d), isTrue, reason: 'Search tool availability refreshes the session');
    for (final quality in ['low', 'medium', 'high', 'xhigh', 'max', 'auto']) {
      expect(AppSettings.fromJson(d.copyWith(imageQuality: quality).toJson()).imageQuality, quality);
    }
    for (final size in AppSettings.imageSizeChoices) {
      expect(AppSettings.fromJson(d.copyWith(imageSize: size).toJson()).imageSize, size);
    }
    for (final format in AppSettings.imageFormatChoices) {
      expect(AppSettings.fromJson(d.copyWith(imageFormat: format).toJson()).imageFormat, format);
    }
    final invalid = AppSettings.fromJson(const {
      'imageQuality': 'invalid',
      'imageSize': 'invalid',
      'imageFormat': 'invalid',
    });
    expect(invalid.imageQuality, 'low');
    expect(invalid.imageSize, '1024x1024');
    expect(invalid.imageFormat, 'jpeg');
    expect(AppSettings.fromJson(const {'imageFormat': 'JPG'}).imageFormat, 'jpeg');
  });

  test('previous image default migrates without resetting unrelated saved preferences', () {
    final previous =
        const AppSettings(
            imageModel: 'gpt-image-flare-2.1',
            imageQuality: 'high',
            delegateModel: 'private-reasoner',
            backendMode: BackendMode.apiKey,
            apiKey: 'qa-only-key',
            webSearchEnabled: false,
            theme: AppTheme.dark,
            micMode: MicMode.muted,
            screenshotScale: 0.5,
          ).toJson()
          ..remove('imageSize')
          ..remove('imageFormat')
          ..remove('useLunaPointer');
    expect(AppSettings.fromJson(previous).toJson(), {
      ...previous,
      'imageModel': 'gpt-image-2.6-flare',
      'imageSize': '1024x1024',
      'imageFormat': 'jpeg',
      'useLunaPointer': true,
    });
    for (final custom in ['tenant-image-model', 'gpt-image-flare-2.1-custom']) {
      expect(AppSettings.fromJson({...previous, 'imageModel': custom}).imageModel, custom);
    }
  });

  test('reply delay defaults to 0, is clamped, and sets the Direct server VAD silence', () async {
    const d = AppSettings(backendMode: BackendMode.direct);
    expect(d.replyDelayMs, 0);
    expect(AppSettings.fromJson(const {}).replyDelayMs, 0);
    expect(AppSettings.fromJson(const {'replyDelayMs': -50}).replyDelayMs, kMinReplyDelayMs);
    expect(AppSettings.fromJson(const {'replyDelayMs': 2000}).replyDelayMs, 0, reason: 'the old default moves once');
    expect(AppSettings.fromJson(const {'replyDelayMs': 1500}).replyDelayMs, 1500, reason: 'a chosen value stays');
    final chosen = AppSettings.fromJson(d.copyWith(replyDelayMs: 2000).toJson());
    expect(chosen.replyDelayMs, 2000, reason: 'chosen after the change');
    expect(AppSettings.fromJson(const {'replyDelayMs': 99999}).replyDelayMs, kMaxReplyDelayMs);
    final longer = d.copyWith(replyDelayMs: 3000);
    expect(AppSettings.fromJson(longer.toJson()).replyDelayMs, 3000);
    expect(longer.sessionDiffers(d), isTrue, reason: 'Direct reconnects with the new turn detection');
    const live = AppSettings(backendMode: BackendMode.gptLive, voiceModel: 'gpt-live-1.2');
    expect(live.liveEagerness, 'high');
    expect(live.copyWith(replyDelayMs: 1000).liveEagerness, 'medium');
    expect(live.copyWith(replyDelayMs: 3000).liveEagerness, 'low');
    expect(live.copyWith(replyDelayMs: 3000).sessionDiffers(live), isTrue, reason: '1.2 takes it at session start');
    expect(live.copyWith(replyDelayMs: 1000).sessionDiffers(live.copyWith(replyDelayMs: 1400)), isFalse);
    expect(live.copyWith(delegateModel: 'gpt-6-sol').sessionDiffers(live), isTrue, reason: 'it runs in the session');
    expect(live.liveUsesApiKey, isFalse, reason: 'no key saved');
    final supported = screenVideoSupported;
    addTearDown(() => screenVideoSupported = supported);
    screenVideoSupported = true;
    final keyed = live.copyWith(apiKey: 'synthetic-key');
    expect(keyed.liveUsesApiKey, isTrue);
    expect((keyed.activeVoice, keyed.voiceChoices), ('marin', kVoices), reason: 'a key may not use the login voices');
    final echo = keyed.withActiveVoice('echo');
    expect((echo.voice, echo.liveVoice), ('echo', live.liveVoice));
    expect(() => keyed.withActiveVoice('cove'), throwsArgumentError);
    screenVideoSupported = false;
    expect((keyed.liveUsesApiKey, keyed.activeVoice), (false, 'cove'), reason: 'Android and Wayland keep the login');
    screenVideoSupported = true;
    expect(keyed.sessionDiffers(live), isTrue);
    expect(keyed.copyWith(apiKey: 'synthetic-key-2').sessionDiffers(keyed), isTrue);
    final noVideo = keyed.copyWith(liveScreenVideo: false);
    expect(noVideo.liveUsesApiKey, isFalse);
    expect(keyed.copyWith(autoScreenshot: false).liveUsesApiKey, isFalse);
    expect(AppSettings.fromJson(const {}).liveScreenVideo, isTrue);
    expect(AppSettings.fromJson(const {}).screenVideoKbps, 1000);
    expect(AppSettings.fromJson(const {}).livePointerControl, LivePointerControl.both);
    expect((keyed.livePointerActive, noVideo.livePointerActive, live.livePointerActive), (true, false, false));
    final alone = keyed.copyWith(livePointerControl: LivePointerControl.liveOnly);
    expect(AppSettings.fromJson(alone.toJson()).livePointerControl, LivePointerControl.liveOnly);
    expect(alone.sessionDiffers(keyed), isTrue);
    expect(keyed.copyWith(livePointerControl: LivePointerControl.textModel).livePointerActive, isFalse);
    final sharper = keyed.copyWith(screenVideoKbps: 2000);
    expect(sharper.sessionDiffers(keyed), isTrue, reason: 'it is fixed when the call opens');
    expect(noVideo.copyWith(screenVideoKbps: 2000).sessionDiffers(noVideo), isFalse);
    expect(AppSettings.fromJson(sharper.toJson()).screenVideoKbps, 2000);
    expect(AppSettings.fromJson(const {'screenVideoKbps': 9}).screenVideoKbps, 250);
    expect(AppSettings.fromJson(const {}).screenVideoHeight, 0, reason: 'old settings files send the native size');
    expect(const AppSettings().screenVideoHeight, kDefaultScreenVideoHeight);
    final fewerLines = keyed.copyWith(screenVideoHeight: 720);
    expect(fewerLines.sessionDiffers(keyed), isTrue, reason: 'the size is fixed when the call opens');
    expect(noVideo.copyWith(screenVideoHeight: 720).sessionDiffers(noVideo), isFalse);
    for (final lines in kScreenVideoHeights) {
      expect(AppSettings.fromJson(keyed.copyWith(screenVideoHeight: lines).toJson()).screenVideoHeight, lines);
    }
    for (final bad in [999, -1, '1080', null, 1080.5]) {
      expect(AppSettings.fromJson({'screenVideoHeight': bad}).screenVideoHeight, 0, reason: '$bad');
    }
    expect(const AppSettings().screenVideoFps, 10);
    expect(AppSettings.fromJson(const {}).screenVideoFps, 10, reason: 'old settings files send 10 fps');
    final smoother = keyed.copyWith(screenVideoFps: 20);
    expect(smoother.sessionDiffers(keyed), isTrue, reason: 'the frame rate is fixed when the call opens');
    expect(noVideo.copyWith(screenVideoFps: 20).sessionDiffers(noVideo), isFalse);
    expect(AppSettings.fromJson(smoother.toJson()).screenVideoFps, 20);
    expect(AppSettings.fromJson(const {'screenVideoFps': 0}).screenVideoFps, 1);
    expect(AppSettings.fromJson(const {'screenVideoFps': 120}).screenVideoFps, 30);
    expect(
      [for (final l in kScreenVideoHeights) screenVideoHeightLabel(l)],
      ['Native (screen size)', 'Half (half the screen size)', '1440p', '1080p', '720p', '540p'],
    );
    expect(
      [
        for (final k in [250, 1000, 1250, 1500]) bitrateLabel(k),
      ],
      ['250 kbit/s', '1 Mbit/s', '1.25 Mbit/s', '1.5 Mbit/s'],
    );
    expect(AppSettings.fromJson(noVideo.toJson()).liveScreenVideo, isFalse);
    expect(AppSettings.fromJson(const {}).recordingRate, 48000);
    final smaller = keyed.copyWith(recordingRate: 16000);
    expect(AppSettings.fromJson(smaller.toJson()).recordingRate, 16000);
    expect(AppSettings.fromJson(const {'recordingRate': 11025}).recordingRate, 48000);
    expect((keyed.liveMicKbps, smaller.liveMicKbps), (64, null));
    expect(smaller.sessionDiffers(keyed), isTrue, reason: "the call's audio bitrate is fixed when it opens");
    expect(smaller.sessionDiffers(keyed.copyWith(recordingRate: 24000)), isFalse);
    final older = live.copyWith(voiceModel: 'gpt-live-1.1');
    expect(older.copyWith(replyDelayMs: 3000).sessionDiffers(older), isFalse, reason: '1.1 does not use it');
    final sel = createVoiceBackend(BackendContext(settings: longer, credentials: () async => null));
    final b = sel.backend as RealtimeWsBackend;
    expect(b.vadSilenceMs, 3000);
    await b.close();
  });

  test('paste keys default to Ctrl+Shift+V and persist', () {
    expect(AppSettings.fromJson(const {}).pasteKeys, PasteKeys.ctrlShiftV);
    final byWindow = const AppSettings().copyWith(pasteKeys: PasteKeys.byWindow);
    expect(AppSettings.fromJson(byWindow.toJson()).pasteKeys, PasteKeys.byWindow);
    expect(AppSettings.fromJson(const {'pasteKeys': 'nonsense'}).pasteKeys, PasteKeys.ctrlShiftV);
  });

  test('idle standby defaults to 60 s, 0 is off, and is clamped', () {
    expect(const AppSettings().idleStandbySeconds, 60);
    expect(AppSettings.fromJson(const {}).idleStandbySeconds, 60);
    expect(AppSettings.fromJson(const {'idleStandbySeconds': 0}).idleStandbySeconds, 0);
    expect(AppSettings.fromJson(const {'idleStandbySeconds': 99999}).idleStandbySeconds, kMaxIdleStandbySeconds);
    expect(AppSettings.fromJson(const AppSettings(idleStandbySeconds: 90).toJson()).idleStandbySeconds, 90);
  });

  test('thinking earcon is off by default and round-trips through JSON', () {
    const d = AppSettings();
    expect(d.thinkingEarcon, isFalse);
    expect(AppSettings.fromJson(const {}).thinkingEarcon, isFalse);
    final on = d.copyWith(thinkingEarcon: true);
    expect(AppSettings.fromJson(on.toJson()).thinkingEarcon, isTrue);
    expect(on.sessionDiffers(d), isFalse, reason: 'toggling it never reconnects');
  });

  test('the last seen screen size round-trips and never reconnects', () {
    const d = AppSettings();
    expect(d.screenSize, '');
    final seen = d.copyWith(screenSize: '800x600');
    expect(AppSettings.fromJson(seen.toJson()).screenSize, '800x600');
    expect(AppSettings.fromJson(const {'screenSize': 3}).screenSize, '');
    expect(seen.sessionDiffers(d), isFalse);
  });

  test('extra instructions round-trip and reconnect only when the text changes', () {
    const d = AppSettings();
    expect(d.extraInstructions, '');
    final extra = d.copyWith(extraInstructions: 'Answer in German.');
    expect(AppSettings.fromJson(extra.toJson()).extraInstructions, 'Answer in German.');
    expect(AppSettings.fromJson(const {'extraInstructions': 3}).extraInstructions, '');
    expect(extra.sessionDiffers(d), isTrue);
    expect(extra.sessionDiffers(d.copyWith(extraInstructions: ' Answer in German.\n')), isFalse);
  });

  test('the Android audio route defaults to phone and round-trips through JSON', () {
    const d = AppSettings();
    expect(d.androidAudioRoute, AndroidAudioRoute.phone);
    expect(AppSettings.fromJson(const {'androidAudioRoute': 'bogus'}).androidAudioRoute, AndroidAudioRoute.phone);
    final media = d.copyWith(androidAudioRoute: AndroidAudioRoute.media);
    expect(AppSettings.fromJson(media.toJson()).androidAudioRoute, AndroidAudioRoute.media);
    expect(media.sessionDiffers(d), isFalse);
  });

  test('echo cancellation is on by default and round-trips through JSON', () {
    const d = AppSettings();
    expect(d.echoCancellation, isTrue);
    expect(AppSettings.fromJson(const {}).echoCancellation, isTrue);
    final off = d.copyWith(echoCancellation: false);
    expect(AppSettings.fromJson(off.toJson()).echoCancellation, isFalse);
    expect(off.sessionDiffers(d), isFalse);
  });

  test('voice is per mode: gpt-live voices vs realtime voices', () {
    const d = AppSettings();
    expect(d.activeVoice, 'cove');
    expect(d.voiceChoices, kLiveVoices);
    final direct = d.copyWith(backendMode: BackendMode.direct);
    expect(direct.activeVoice, 'marin');
    expect(direct.voiceChoices, kVoices);
    final changed = d.copyWith(liveVoice: 'juniper');
    expect(changed.sessionDiffers(d), isTrue);
    expect(AppSettings.fromJson(changed.toJson()).activeVoice, 'juniper');
  });

  test('workspace dir and image tiers round-trip with defaults 3/5/5', () {
    const d = AppSettings();
    expect((d.imageFullCount, d.imageScaledCount, d.imageScaleDivisor, d.workspaceDir), (3, 5, 5, ''));
    final x = d.copyWith(imageFullCount: 2, imageScaledCount: 4, imageScaleDivisor: 3, workspaceDir: '~/w');
    final y = AppSettings.fromJson(x.toJson());
    expect((y.imageFullCount, y.imageScaledCount, y.imageScaleDivisor, y.workspaceDir), (2, 4, 3, '~/w'));
  });

  group('independent login, audio model and voice choices', () {
    const saved = AppSettings(
      backendMode: BackendMode.gptLive,
      apiKey: 'saved-api-key',
      voiceModel: 'saved-custom-live',
      realtimeModel: 'saved-custom-realtime',
      voice: 'echo',
      liveVoice: 'juniper',
      delegateModel: 'saved-text-model',
      compressionModel: 'saved-compaction-model',
    );

    test('existing JSON fields retain family and saved custom choices', () {
      for (final mode in BackendMode.values) {
        final original = saved.copyWith(backendMode: mode);
        final restored = AppSettings.fromJson(original.toJson());
        expect(restored.toJson(), original.toJson());
        expect(restored.audioModelFamily, mode.isLive ? AudioModelFamily.live : AudioModelFamily.realtime);
        expect(restored.audioModel, mode.isLive ? 'saved-custom-live' : 'saved-custom-realtime');
        expect(restored.toJson(), isNot(contains('audioModel')));
        expect(restored.toJson(), isNot(contains('audioModelFamily')));
      }
      final legacy = AppSettings.fromJson(const {
        'authMode': 'apiKey',
        'realtimeModel': 'legacy-custom-realtime',
        'voice': 'echo',
      });
      expect(legacy.authMode, AuthMode.apiKey);
      expect(legacy.audioModelFamily, AudioModelFamily.realtime);
      expect(legacy.audioModel, 'legacy-custom-realtime');
      expect(legacy.activeVoice, 'echo');
    });

    test('API then Codex preserves realtime instead of silently returning to live', () {
      expect(identical(saved.withAuthMode(AuthMode.codex), saved), isTrue);
      final api = saved.withAuthMode(AuthMode.apiKey);
      expect(api.toJson(), {...saved.toJson(), 'backendMode': 'apiKey'});
      expect(api.audioModel, 'saved-custom-realtime');
      expect(api.activeVoice, 'echo');
      final codex = api.withAuthMode(AuthMode.codex);
      expect(codex.toJson(), {...saved.toJson(), 'backendMode': 'direct'});
      expect(codex.authMode, AuthMode.codex);
      expect(codex.audioModelFamily, AudioModelFamily.realtime);
      expect(codex.audioModel, api.audioModel);
      expect(codex.activeVoice, api.activeVoice);
    });

    test('model selections preserve authentication and both saved voices', () {
      final realtime = saved.withAudioModel('gpt-realtime-2.1', family: AudioModelFamily.realtime);
      expect(realtime.toJson(), {...saved.toJson(), 'backendMode': 'direct', 'realtimeModel': 'gpt-realtime-2.1'});
      expect(realtime.authMode, AuthMode.codex);
      final live = realtime.withAudioModel('gpt-live-1.1', family: AudioModelFamily.live);
      expect(live.toJson(), {...realtime.toJson(), 'backendMode': 'gptLive', 'voiceModel': 'gpt-live-1.1'});
      expect(live.authMode, AuthMode.codex);
      final api = saved.withAuthMode(AuthMode.apiKey);
      final apiModel = api.withAudioModel('gpt-realtime-2.1-mini', family: AudioModelFamily.realtime);
      expect(apiModel.toJson(), {...api.toJson(), 'realtimeModel': 'gpt-realtime-2.1-mini'});
      expect(apiModel.authMode, AuthMode.apiKey);
    });

    test('custom IDs use explicit family, without guessing from their name', () {
      final realtime = saved.withAudioModel('gpt-live-custom-id', family: AudioModelFamily.realtime);
      expect(realtime.audioModelFamily, AudioModelFamily.realtime);
      expect(realtime.audioModel, 'gpt-live-custom-id');
      final live = realtime.withAudioModel('tenant-audio-id', family: AudioModelFamily.live);
      expect(live.audioModelFamily, AudioModelFamily.live);
      expect(live.audioModel, 'tenant-audio-id');
      expect(live.realtimeModel, 'gpt-live-custom-id');
      expect(AppSettings.fromJson(live.toJson()).audioModel, 'tenant-audio-id');
    });

    test('API and unavailable builds explain and reject live selections', () {
      final api = saved.withAuthMode(AuthMode.apiKey);
      for (final old in ['gpt-live-1.1', 'gpt-live-1', 'saved-custom-live']) {
        expect(api.audioModelUnavailableReason(AudioModelFamily.live, old), contains('Codex login'), reason: old);
      }
      expect(() => api.withAudioModel('gpt-live-1.1', family: AudioModelFamily.live), throwsArgumentError);
      expect(
        saved.audioModelUnavailableReason(AudioModelFamily.live, 'gpt-live-1.2', liveAvailable: false),
        contains('not available'),
      );
      expect(
        () => saved.withAudioModel('saved-custom-live', family: AudioModelFamily.live, liveAvailable: false),
        throwsArgumentError,
      );
      expect(
        api.audioModelUnavailableReason(AudioModelFamily.realtime, 'gpt-realtime-2.1', liveAvailable: false),
        isNull,
      );
      expect(saved.audioModelUnavailableReason(AudioModelFamily.live, 'saved-custom-live'), isNull);
    });

    test('an API key opens GPT-Live 1.2 and keeps the login, model and voices', () {
      final supported = screenVideoSupported;
      addTearDown(() => screenVideoSupported = supported);
      screenVideoSupported = false;
      final api = saved.withAuthMode(AuthMode.apiKey).copyWith(apiKey: 'synthetic-key');
      expect(api.audioModelUnavailableReason(AudioModelFamily.live, 'gpt-live-1.2'), isNull);
      final live = api.withAudioModel('gpt-live-1.2', family: AudioModelFamily.live);
      expect(live.toJson(), {...api.toJson(), 'backendMode': 'apiKeyLive', 'voiceModel': 'gpt-live-1.2'});
      expect(
        (live.authMode, live.audioModelFamily, live.audioModel),
        (AuthMode.apiKey, AudioModelFamily.live, 'gpt-live-1.2'),
      );
      expect((live.voiceChoices, live.activeVoice), (kVoices, 'echo'), reason: 'a key may not use the login voices');
      expect((live.liveUsesApiKey, live.liveSeesScreenVideo), (true, false), reason: 'also on Android, without video');
      expect(live.sessionDiffers(api), isTrue);
      expect(() => live.withAudioModel('gpt-live-1.1', family: AudioModelFamily.live), throwsArgumentError);
      screenVideoSupported = true;
      expect(live.liveSeesScreenVideo, isTrue);
      expect(live.copyWith(apiKey: '').liveSeesScreenVideo, isTrue, reason: 'OPENAI_API_KEY counts');
      final noVideo = live.copyWith(liveScreenVideo: false);
      expect((noVideo.liveUsesApiKey, noVideo.liveSeesScreenVideo), (true, false));
      expect(noVideo.sessionDiffers(live), isTrue);
      // Changing only the login keeps GPT-Live 1.2 in both directions.
      final login = live.withAuthMode(AuthMode.codex);
      expect(login.backendMode, BackendMode.gptLive);
      expect(login.withAuthMode(AuthMode.apiKey).toJson(), live.toJson());
      expect(
        live.withAudioModel('gpt-realtime-2.1', family: AudioModelFamily.realtime).backendMode,
        BackendMode.apiKey,
      );
    });

    test('empty models and known models paired with the wrong family are rejected', () {
      expect(() => saved.withAudioModel('  ', family: AudioModelFamily.live), throwsArgumentError);
      expect(() => saved.withAudioModel('', family: AudioModelFamily.realtime), throwsArgumentError);
      expect(() => saved.withAudioModel('gpt-realtime-2.1', family: AudioModelFamily.live), throwsArgumentError);
      expect(() => saved.withAudioModel('gpt-live-1.1', family: AudioModelFamily.realtime), throwsArgumentError);
    });

    test('voice choices change only the active voice and preserve model/login', () {
      final live = saved.withActiveVoice('cove');
      expect(live.toJson(), {...saved.toJson(), 'liveVoice': 'cove'});
      expect(live.audioModel, saved.audioModel);
      expect(live.authMode, saved.authMode);
      for (final mode in [BackendMode.direct, BackendMode.apiKey]) {
        final original = saved.copyWith(backendMode: mode);
        final changed = original.withActiveVoice('marin');
        expect(changed.toJson(), {...original.toJson(), 'voice': 'marin'});
        expect(changed.audioModel, original.audioModel);
        expect(changed.authMode, original.authMode);
      }
    });

    test('incompatible voices never switch family or silently replace a saved value', () {
      expect(() => saved.withActiveVoice('marin'), throwsArgumentError);
      expect(() => saved.withActiveVoice('echo'), throwsArgumentError);
      expect(() => saved.withAuthMode(AuthMode.apiKey).withActiveVoice('cove'), throwsArgumentError);
      expect(() => saved.withActiveVoice(''), throwsArgumentError);
      final legacy = AppSettings.fromJson(const {'backendMode': 'gptLive', 'liveVoice': 'legacy-voice-id'});
      expect(legacy.liveVoice, 'legacy-voice-id');
      expect(legacy.activeVoice, 'legacy-voice-id');
      expect(legacy.toJson()['liveVoice'], 'legacy-voice-id');
      expect(() => legacy.withActiveVoice('legacy-voice-id'), throwsArgumentError);
    });

    test('editing an inactive API key never reconnects either Codex backend', () {
      for (final mode in BackendMode.values) {
        final before = saved.copyWith(backendMode: mode);
        final edited = before.copyWith(apiKey: 'edited-api-key');
        expect(before.sessionDiffers(edited), mode.authMode == AuthMode.apiKey, reason: mode.name);
        expect(edited.sessionDiffers(before), mode.authMode == AuthMode.apiKey, reason: mode.name);
        expect(edited.apiKey, 'edited-api-key');
      }
      expect(saved.sessionDiffers(saved.withAuthMode(AuthMode.apiKey)), isTrue);
      expect(saved.sessionDiffers(saved.withAudioModel('gpt-realtime-2.1', family: AudioModelFamily.realtime)), isTrue);
      expect(saved.sessionDiffers(saved.withActiveVoice('cove')), isTrue);
      expect(saved.sessionDiffers(saved.withActiveVoice('juniper')), isFalse);
    });
  });
}
