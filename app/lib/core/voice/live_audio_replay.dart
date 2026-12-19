import 'dart:typed_data';

/// Delay line in front of a WebRTC microphone track. GPT-Live only accepts
/// audio from that track, so speech recorded before the call was up is put in
/// front of the live capture here, inside WebRTC's capture processing.
///
/// Order: [begin] (the track sends silence, live capture is kept aside),
/// [push] earlier audio, [play], and, once live capture runs, [handover] (its
/// newest part and everything after it follow the pushed audio). The native
/// side drops long silences until the delay is gone.
abstract interface class LiveAudioReplay {
  /// False when this device cannot replay; the track then works as usual.
  Future<bool> begin();

  /// Appends PCM16 24 kHz mono (empty: only asks). Returns the milliseconds
  /// of live capture kept aside: 0 = capture not running yet, -1 = not active.
  Future<int> push(Uint8List pcm16);

  /// Lets live capture follow the pushed audio, beginning with the newest
  /// [keepMs] of what was kept aside (-1 = all of it).
  Future<void> handover({required int keepMs});

  Future<void> play();

  /// Back to the plain microphone; drops what was not sent. Idempotent.
  Future<void> end();
}

/// Optional capability of a managed-audio backend.
abstract interface class ReplayableAudioBackend {
  /// Null when the platform has no delay line.
  LiveAudioReplay? get audioReplay;
}
