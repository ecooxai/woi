import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import '../../platform/audio_io.dart';
import '../../platform/android/android_bridge.dart';
import 'live_rtc_transport.dart';

/// [LiveRtcTransport] on flutter_webrtc (native libwebrtc on Linux desktop).
///
/// libwebrtc's audio device module captures the microphone and plays the
/// remote track itself (PulseAudio API, served by pipewire-pulse), with
/// WebRTC AEC/NS/AGC applied. Linux leases a separate system-monitor AEC
/// source so all speaker audio is cancelled; native AEC is then disabled
/// to avoid cascading filters. The transport still owns capture/playback.
class FlutterLiveRtcTransport implements LiveRtcTransport, LiveRtcEventSource, LiveRtcScreenVideo {
  FlutterLiveRtcTransport({this.options = const LiveRtcOptions(), this.captureDeviceProvider});

  // AudioSwitch and the ADM belong to the process, not an individual peer.
  // A cancelled initializer must finish yielding before another transport can
  // configure them, otherwise older awaited calls can overwrite a newer route.
  static Future<void> _androidAudioConfig = Future<void>.value();

  // Android transports between their first offer and their close.
  static int _androidOpen = 0;
  bool _countedOpen = false;

  final Future<EchoCaptureLease?> Function()? captureDeviceProvider;
  EchoCaptureLease? _captureLease;
  bool _closed = false;
  Future<void>? _closing;
  bool _captureSuspended = false;
  bool _mediaReady = false;

  final LiveRtcOptions options;

  RTCPeerConnection? _pc;
  MediaStream? _mic;
  RTCRtpSender? _micSender;
  MediaStreamTrack? _micTrack;
  // The track is detached from its sender while the mic stays off: with no
  // sending audio stream libwebrtc stops the audio device module's
  // recording (a disabled track still records and encodes silence: ~7% CPU
  // on a phone). Re-attached on unmute.
  bool _micAttached = false;
  Timer? _detachTimer;
  Future<void> _micOp = Future.value();
  RTCDataChannel? _dc;
  final _controlEvents = StreamController<String>.broadcast();
  Completer<void>? _controlReady;
  Future<void>? _controlClosing;
  bool _controlClosed = false;

  @override
  Stream<String> get controlEvents => _controlEvents.stream;

  @override
  Future<void> waitForControlReady() {
    if (_closed || _controlClosed) {
      return Future.error(StateError('Live event channel is closed'));
    }
    if (_dc?.state == RTCDataChannelState.RTCDataChannelOpen) {
      return Future.value();
    }
    return (_controlReady ??= Completer<void>()).future;
  }

  Future<void> _closeControlEvents() {
    _controlClosed = true;
    final ready = _controlReady;
    if (ready != null && !ready.isCompleted) {
      ready.completeError(StateError('Live event channel closed before ready'));
    }
    return _controlClosing ??= _controlEvents.close();
  }

  RTCRtpSender? _screenSender;
  MediaStream? _screen;
  Future<void> _screenOp = Future.value();

  @override
  bool get offersScreenVideo => _screenSender != null;

  @override
  ({int width, int height})? get screenFrameSize {
    final resized = _resized;
    if (resized != null) {
      return screenFrameSizeFor(resized.$1, resized.$2, options.screenVideoHeight, scale: _lineScale);
    }
    final displays = PlatformDispatcher.instance.displays;
    if (displays.isEmpty) return null;
    final size = displays.first.size;
    return screenFrameSizeFor(size.width, size.height, options.screenVideoHeight, scale: _lineScale);
  }

  /// Screen size told after the call started (the display may not report it).
  (double, double)? _resized;

  /// scaleResolutionDownBy of the video line; it stays for the whole call.
  double? _lineScale;

  @override
  Future<void> screenResized(int width, int height) async {
    _resized = (width.toDouble(), height.toDouble());
    if (_screen == null || _closed) return;
    // A new capture takes the new size.
    await shareScreen(false);
    await shareScreen(true);
  }

  /// The call goes on with voice only when the video line cannot be made.
  Future<void> _addScreenLine(RTCPeerConnection pc) async {
    try {
      final displays = PlatformDispatcher.instance.displays;
      final height = displays.isEmpty ? 0.0 : displays.first.size.height;
      final scale = _lineScale = screenVideoScale(height, options.screenVideoHeight);
      final line = await pc.addTransceiver(
        kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
        init: RTCRtpTransceiverInit(
          direction: TransceiverDirection.SendOnly,
          sendEncodings: [
            RTCRtpEncoding(
              maxBitrate: options.screenVideoKbps * 1000,
              maxFramerate: options.screenVideoFps,
              scaleResolutionDownBy: scale,
            ),
          ],
        ),
      );
      _screenSender = line.sender;
    } catch (error) {
      debugPrint('webrtc screen video: $error');
    }
  }

  /// On a slow line rather fewer pictures than small ones: small text must stay
  /// readable, and the model must find what it clicks.
  Future<void> _keepScreenSize() async {
    final sender = _screenSender;
    if (sender == null) return;
    try {
      // Only the change: the values read back from the sender are refused.
      final parameters = RTCRtpParameters(degradationPreference: RTCDegradationPreference.MAINTAIN_RESOLUTION);
      if (!await sender.setParameters(parameters)) debugPrint('webrtc screen video: size preference refused');
    } catch (error) {
      debugPrint('webrtc screen video: $error');
    }
  }

  @override
  Future<bool> shareScreen(bool on) {
    final done = _screenOp.then((_) async {
      final sender = _screenSender;
      if (!on) {
        await _releaseScreen();
        return false;
      }
      if (_closed || sender == null) return false;
      if (_screen != null) return true;
      try {
        final screen = _screen = await navigator.mediaDevices.getDisplayMedia({
          'video': {
            // Screen "0" is the first one; without it the plugin may pick a window.
            'deviceId': {'exact': '0'},
            'mandatory': {'frameRate': options.screenVideoFps.toDouble()},
            'cursor': 'always',
          },
          'audio': false,
        });
        if (!_closed) await sender.replaceTrack(screen.getVideoTracks().single);
        for (final seconds in const [2, 8, 40]) {
          Timer(Duration(seconds: seconds), () async {
            if (_closed || !identical(_screen, screen)) return;
            debugPrint('webrtc screen video after $seconds s: ${await screenVideoStats()}');
          });
        }
      } catch (error) {
        debugPrint('webrtc screen capture: $error');
        await _releaseScreen();
      }
      if (_closed) await _releaseScreen();
      return _screen != null;
    });
    _screenOp = done.then<void>((_) {}, onError: (Object _) {});
    return done;
  }

  Future<void> _releaseScreen() async {
    final screen = _screen;
    if (screen == null) return;
    _screen = null;
    try {
      await _screenSender?.replaceTrack(null);
    } catch (_) {}
    // Stopping the track ends the native capture.
    for (final track in screen.getTracks()) {
      try {
        await track.stop();
      } catch (_) {}
    }
    try {
      await screen.dispose();
    } catch (_) {}
  }

  @override
  Future<Map<String, Object?>> screenVideoStats() async => {
    for (final report in await _pc?.getStats() ?? const <StatsReport>[])
      if (report.type == 'outbound-rtp' && (report.values['kind'] ?? report.values['mediaType']) == 'video')
        for (final key in const [
          'frameWidth',
          'frameHeight',
          'framesPerSecond',
          'framesSent',
          'bytesSent',
          'encoderImplementation',
          'qualityLimitationReason',
        ])
          key: report.values[key],
  };

  final List<MediaStreamTrack> _remoteAudio = [];
  bool _speakerEnabled = true;
  bool _micEnabled = true;
  final _states = StreamController<String>.broadcast();
  String _description = 'flutter_webrtc';
  String? _outputId;

  @override
  Stream<String> get connectionStates => _states.stream;

  @override
  String get description => _description;

  Future<String?> _findDevice(String kind, String? match) async {
    if (match == null || match.isEmpty) return null;
    final devices = await navigator.mediaDevices.enumerateDevices();
    final m = match.toLowerCase();
    for (final d in devices) {
      if (d.kind == kind && d.label.toLowerCase().contains(m)) {
        return d.deviceId;
      }
    }
    throw StateError(
      'no $kind device matching "$match" (have: '
      '${devices.where((d) => d.kind == kind).map((d) => d.label).join(', ')})',
    );
  }

  @override
  Future<String> createOffer() async {
    if (_closed) throw StateError('WebRTC transport is closed');
    try {
      return await _createOffer();
    } catch (_) {
      await close();
      rethrow;
    }
  }

  Future<String?> _leasedInput() async {
    final lease = _captureLease;
    if (lease == null) {
      return _findDevice('audioinput', options.inputDeviceMatch);
    }
    // PipeWire publishes the native node before pipewire-pulse/libwebrtc's
    // device cache sees it. Retry enumeration instead of selecting raw input.
    for (var attempt = 0; attempt < 30; attempt++) {
      if (_closed) throw StateError('WebRTC transport is closed');
      if (_captureSuspended) return null;
      final devices = await navigator.mediaDevices.enumerateDevices();
      for (final d in devices) {
        if (d.kind == 'audioinput' && (d.deviceId == lease.deviceName || d.label == lease.deviceLabel)) {
          return d.deviceId;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    throw StateError('Echo-cancelled microphone ${lease.deviceLabel} is not available to WebRTC');
  }

  Future<void> _configureAndroidAudio() {
    final next = _androidAudioConfig.then((_) async {
      if (_closed) throw StateError('WebRTC transport is closed');
      final config = options.androidAudioRoute == 'media'
          ? AndroidAudioConfiguration.media
          : AndroidAudioConfiguration.communication;
      // Configure before enumerateDevices/createPeerConnection can implicitly
      // initialize the plugin with hardware AEC and the phone route.
      await WebRTC.initialize(
        options: {'androidUseHardwareAudioProcessing': false, 'androidAudioConfiguration': config.toMap()},
      );
      if (_closed) throw StateError('WebRTC transport is closed');
      // This block has already selected Android; invoke the same supported
      // plugin method directly so native channel tests exercise the real call.
      await WebRTC.invokeMethod<void, Object?>('setAndroidAudioConfiguration', {'configuration': config.toMap()});
      if (_closed) throw StateError('WebRTC transport is closed');
      // The ADM survives reconnects. AudioSwitch changes only routing/focus;
      // update its next AudioTrack attributes too, after the old peer closed.
      await AndroidBridge.instance.call<Object>('liveAudioConfigure', {'route': options.androidAudioRoute});
      if (_closed) throw StateError('WebRTC transport is closed');
    });
    // A cancellation/failure rejects this caller but cannot poison the queue
    // for the next transport. Observe it immediately to avoid unhandled errors.
    _androidAudioConfig = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  Future<String> _createOffer() async {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      if (!_countedOpen) {
        _countedOpen = true;
        _androidOpen++;
      }
      await _configureAndroidAudio();
    }
    final outputId = await _findDevice('audiooutput', options.outputDeviceMatch);
    debugPrint('webrtc output: $outputId');
    _outputId = outputId;
    if (outputId != null) await Helper.selectAudioOutput(outputId);

    // No STUN/TURN: the server is a public ICE endpoint and host candidates
    // suffice; any ICE server adds ~6 s of gathering (§3.1, §6.4).
    final pc = await createPeerConnection({'iceServers': <Object>[], 'sdpSemantics': 'unified-plan'});
    if (_closed) {
      await pc.close();
      await pc.dispose();
      throw StateError('WebRTC transport closed while creating the connection');
    }
    _pc = pc;
    pc.onConnectionState = (s) {
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          s == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
        unawaited(_closeControlEvents());
      }
      final out = _outputId;
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateConnected && out != null) {
        // libwebrtc's pulse ADM ignores the playout device until playout is
        // initialized (first remote audio); select it again now.
        unawaited(Helper.selectAudioOutput(out).catchError((Object e) => debugPrint('webrtc output: $e')));
      }
      if (!_states.isClosed) {
        _states.add(s.name.replaceFirst('RTCPeerConnectionState', '').toLowerCase());
      }
    };
    pc.onTrack = (e) {
      if (e.track.kind == 'audio') {
        _remoteAudio.add(e.track);
        e.track.enabled = _speakerEnabled;
        final out = _outputId;
        if (out != null) {
          // Playout may (re)initialize once remote audio flows; selecting
          // only at `connected` occasionally left the first reply on the
          // default sink.
          for (final ms in const [300, 1500]) {
            Timer(Duration(milliseconds: ms), () {
              if (_pc == null) return;
              Helper.selectAudioOutput(out).catchError((Object e) => debugPrint('webrtc output: $e'));
            });
          }
        }
      }
    };

    await _queueMic(() async {
      if (!_captureSuspended) await _openNativeCapture();
      if (_closed) throw StateError('WebRTC transport is closed');
      if (_micSender == null) {
        // Preserve an audio m-line while held capture owns the microphone.
        // Resuming replaces this sender's null track without renegotiation.
        final transceiver = await pc.addTransceiver(
          kind: RTCRtpMediaType.RTCRtpMediaTypeAudio,
          init: RTCRtpTransceiverInit(direction: TransceiverDirection.SendRecv),
        );
        _micSender = transceiver.sender;
        _micAttached = false;
      }
      _mediaReady = true;
    });
    _updateDescription();

    // Native calls deliver receipts, transcripts and turn events here. The
    // sideband supplies continuous audio; the backend owns one control source
    // per session so duplicate sideband receipts cannot advance its queue.
    _dc = await pc.createDataChannel('oai-events', RTCDataChannelInit());
    _dc!.onDataChannelState = (state) {
      if (state == RTCDataChannelState.RTCDataChannelOpen) {
        final ready = _controlReady;
        if (ready != null && !ready.isCompleted) ready.complete();
      } else if (state == RTCDataChannelState.RTCDataChannelClosed) {
        unawaited(_closeControlEvents());
      }
    };
    _dc!.onMessage = (message) {
      if (_closed || _controlEvents.isClosed) return;
      try {
        _controlEvents.add(message.isBinary ? utf8.decode(message.binary) : message.text);
      } catch (error, stack) {
        _controlEvents.addError(error, stack);
      }
    };

    if (options.screenVideo) await _addScreenLine(pc);

    final gathered = Completer<void>();
    pc.onIceGatheringState = (s) {
      if (s == RTCIceGatheringState.RTCIceGatheringStateComplete && !gathered.isCompleted) {
        gathered.complete();
      }
    };
    final offer = await pc.createOffer({
      'mandatory': {'OfferToReceiveAudio': true, 'OfferToReceiveVideo': false},
    });
    await pc.setLocalDescription(offer);
    if (pc.iceGatheringState != RTCIceGatheringState.RTCIceGatheringStateComplete) {
      await gathered.future.timeout(const Duration(seconds: 2), onTimeout: () {});
    }
    final local = await pc.getLocalDescription();
    final sdp = local?.sdp ?? offer.sdp;
    if (sdp == null || sdp.isEmpty) {
      throw StateError('WebRTC produced an empty offer');
    }
    return sdp;
  }

  @override
  Future<void> setAnswer(String sdp) async {
    final pc = _pc ?? (throw StateError('createOffer() first'));
    if (options.micKbps case final kbps?) sdp = withOpusBitrate(sdp, kbps);
    if (_screenSender != null) sdp = withVideoStartBitrate(sdp, options.screenVideoKbps);
    await pc.setRemoteDescription(RTCSessionDescription(sdp, 'answer'));
    await _keepScreenSize();
  }

  /// How long the mic must stay off before recording stops (push-to-talk
  /// presses close together keep the device open and start instantly).
  static const detachAfter = Duration(seconds: 3);

  @override
  void setMicEnabled(bool enabled) {
    _micEnabled = enabled;
    for (final track in _mic?.getAudioTracks() ?? const <MediaStreamTrack>[]) {
      track.enabled = enabled && !_captureSuspended;
    }
    if (enabled) {
      _detachTimer?.cancel();
      _detachTimer = null;
      if (_mediaReady && !_captureSuspended) _requestAttached(true);
    } else {
      _scheduleDetach();
    }
  }

  @override
  Future<void> setCaptureSuspended(bool suspended) {
    _captureSuspended = suspended;
    _detachTimer?.cancel();
    _detachTimer = null;
    if (suspended) {
      for (final track in _mic?.getAudioTracks() ?? const <MediaStreamTrack>[]) {
        track.enabled = false;
      }
    }
    return _queueMic(() async {
      if (suspended) {
        await _releaseNativeCapture();
      } else if (!_captureSuspended && !_closed && _mediaReady && _micEnabled) {
        await _openNativeCapture();
      }
      _updateDescription();
    });
  }

  /// All device opens, sender changes, and releases share a barrier. A hold
  /// waits for any late getUserMedia result to be stopped before it proceeds.
  Future<void> _queueMic(Future<void> Function() operation) {
    final next = _micOp.then((_) => operation());
    // Keep the queue usable after an operation fails, while its caller still
    // receives that failure (exclusive capture must never assume success).
    _micOp = next.then<void>((_) {}, onError: (Object error, StackTrace stack) {});
    return next;
  }

  Future<void> _openNativeCapture() async {
    final pc = _pc;
    if (_closed || _captureSuspended || pc == null) return;
    try {
      if (_mic == null) {
        _captureLease = await captureDeviceProvider?.call();
        if (_closed || _captureSuspended) {
          await _releaseNativeCapture();
          return;
        }
        final inputId = await _leasedInput();
        if (_closed || _captureSuspended) {
          await _releaseNativeCapture();
          return;
        }
        debugPrint('webrtc input: $inputId');
        _mic = await navigator.mediaDevices.getUserMedia({
          'audio': liveAudioConstraints(
            options,
            android: !kIsWeb && defaultTargetPlatform == TargetPlatform.android,
            externalEchoCapture: _captureLease != null,
            deviceId: inputId,
          ),
          'video': false,
        });
        if (_closed || _captureSuspended) {
          await _releaseNativeCapture();
          return;
        }
        final tracks = _mic!.getAudioTracks();
        if (tracks.length != 1) {
          throw StateError('Expected one native microphone track');
        }
        _micTrack = tracks.single;
      }
      final track = _micTrack!;
      track.enabled = _micEnabled && !_captureSuspended;
      if (_micSender == null) {
        _micSender = await pc.addTrack(track, _mic!);
        _micAttached = true;
      } else if (!_micAttached) {
        await _micSender!.replaceTrack(track);
        _micAttached = true;
      }
      if (_closed || _captureSuspended) {
        await _releaseNativeCapture();
        return;
      }
      if (!_micEnabled) _scheduleDetach();
      _updateDescription();
    } catch (_) {
      // Resume failures need the same cleanup as first-offer failures.
      try {
        await _releaseNativeCapture();
      } catch (error) {
        debugPrint('webrtc failed capture cleanup: $error');
      }
      rethrow;
    }
  }

  Future<void> _releaseNativeCapture() async {
    _detachTimer?.cancel();
    _detachTimer = null;
    final mic = _mic;
    final lease = _captureLease;
    final attached = _micAttached;
    _mic = null;
    _micTrack = null;
    _captureLease = null;
    _micAttached = false;
    Object? failure;
    StackTrace? trace;
    Future<void> attempt(Future<void> Function() release) async {
      try {
        await release();
      } catch (error, stack) {
        failure ??= error;
        trace ??= stack;
      }
    }

    if (attached && _micSender != null) {
      await attempt(() => _micSender!.replaceTrack(null));
    }
    for (final track in mic?.getTracks() ?? const <MediaStreamTrack>[]) {
      await attempt(track.stop);
    }
    if (mic != null) await attempt(mic.dispose);
    if (lease != null) await attempt(lease.release);
    if (failure != null) Error.throwWithStackTrace(failure!, trace!);
  }

  void _scheduleDetach() {
    _detachTimer?.cancel();
    _detachTimer = null;
    if (_closed || _captureSuspended) return;
    _detachTimer = Timer(detachAfter, () {
      _detachTimer = null;
      if (!_micEnabled && _micAttached) _requestAttached(false);
    });
  }

  void _requestAttached(bool attached) {
    unawaited(
      _queueMic(() async {
        if (_closed || _captureSuspended || attached != _micEnabled) return;
        if (attached) {
          await _openNativeCapture();
        } else if (_micAttached && _micSender != null) {
          await _micSender!.replaceTrack(null);
          _micAttached = false;
          debugPrint('webrtc mic detached (recording stopped)');
        }
      }).catchError((Object error) {
        debugPrint('webrtc mic ${attached ? 'attach' : 'detach'}: $error');
      }),
    );
  }

  void _updateDescription() {
    _description =
        'flutter_webrtc (in: ${_captureSuspended ? 'suspended for recording' : _captureLease?.deviceLabel ?? options.inputDeviceMatch ?? 'default'}, '
        'out: ${options.outputDeviceMatch ?? 'default'}${!kIsWeb && defaultTargetPlatform == TargetPlatform.android ? ', ${options.androidAudioRoute} route, software APM' : ''}, aec: ${_captureLease != null ? 'system monitor' : options.echoCancellation})';
  }

  @override
  void setSpeakerEnabled(bool enabled) {
    _speakerEnabled = enabled;
    for (final t in _remoteAudio) {
      t.enabled = enabled;
    }
  }

  @override
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    unawaited(_closeControlEvents());
    _detachTimer?.cancel();
    _detachTimer = null;
    try {
      await _queueMic(_releaseNativeCapture);
    } catch (error) {
      debugPrint('webrtc capture close: $error');
    }
    await shareScreen(false);
    _screenSender = null;
    final pc = _pc;
    _pc = null;
    _mediaReady = false;
    _micSender = null;
    try {
      await _dc?.close();
    } catch (_) {}
    if (pc != null) {
      try {
        await pc.close();
        await pc.dispose();
      } catch (error) {
        debugPrint('webrtc close: $error');
      }
    }
    if (_countedOpen) {
      _countedOpen = false;
      _androidOpen--;
      // Lets Woi leave the call mode it had handed to this call.
      unawaited(
        AndroidBridge.instance
            .call<void>('liveAudioReleased', {'open': _androidOpen})
            .catchError((Object error) => debugPrint('webrtc audio release: $error')),
      );
    }
    _remoteAudio.clear();
    await _closeControlEvents();
    if (!_states.isClosed) await _states.close();
  }
}
