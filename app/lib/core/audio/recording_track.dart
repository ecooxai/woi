import 'dart:math';
import 'dart:typed_data';

/// The microphone's own sound at a high rate, recorded next to the 24 kHz
/// audio of the voice session. The session decides when a turn starts and
/// ends; [cut] finds that turn in here, so the saved clip is the microphone
/// itself and not what was compressed for the call.
///
/// The two recordings have different delays, levels and noise, so they are
/// matched by the rise and fall of their loudness, not sample by sample.
class RecordingTrack {
  RecordingTrack(this.sampleRate) : _frameBytes = sampleRate ~/ 100 * 2;

  final int sampleRate;
  final int _frameBytes; // 10 ms

  /// Keeps everything (up to [_maxSeconds]) while the user speaks.
  bool speaking = false;

  static const _idleSeconds = 20;
  static const _maxSeconds = 300;
  static const _minMatch = 0.75;

  final List<Uint8List> _chunks = [];
  int _start = 0; // absolute byte position of the first chunk
  int _end = 0;
  // Loudness (dB) of each whole 10 ms frame since _levelBase.
  final List<double> _levels = [];
  int _levelBase = 0;
  double _energy = 0;
  int _energyBytes = 0;
  int _lastCut = 0; // frame
  int? _mark; // frame

  int get bufferedMs => (_end - _start) * 10 ~/ _frameBytes;

  void add(Uint8List pcm) {
    if (pcm.isEmpty) return;
    _chunks.add(pcm);
    _end += pcm.length;
    final data = ByteData.sublistView(pcm);
    for (var i = 0; i + 1 < pcm.length; i += 2) {
      final s = data.getInt16(i, Endian.little);
      _energy += s * s;
      _energyBytes += 2;
      if (_energyBytes == _frameBytes) {
        _levels.add(_db(_energy / (_frameBytes / 2)));
        _energy = 0;
        _energyBytes = 0;
      }
    }
    _trim();
  }

  void _trim() {
    final keep = (speaking ? _maxSeconds : _idleSeconds) * 100 * _frameBytes;
    while (_chunks.length > 1 && _end - _start - _chunks.first.length >= keep) {
      _start += _chunks.removeAt(0).length;
    }
    final base = (_start + _frameBytes - 1) ~/ _frameBytes;
    if (base - _levelBase >= 200) {
      _levels.removeRange(0, min(base - _levelBase, _levels.length));
      _levelBase = base;
    }
  }

  void clear() {
    _chunks.clear();
    _levels.clear();
    _start = _end = _levelBase = _lastCut = 0;
    _energy = 0;
    _energyBytes = 0;
    _mark = null;
    speaking = false;
  }

  /// The next turn began [msAgo] and reaches the session sped up (a wake
  /// recording catching up), so its clip there cannot be matched in time.
  void markStart(int msAgo) => _mark = max(_levelBase, _levelBase + _levels.length - msAgo ~/ 10);

  /// The part that sounds like [clip] (PCM16 at [clipRate]), at about the
  /// same level; null when there is no clear match.
  Uint8List? cut(Uint8List clip, {int clipRate = 24000}) {
    final mark = _mark;
    _mark = null;
    final clipLevels = _envelope(clip, clipRate);
    final span = _match(clipLevels) ?? (mark == null ? null : _speechSince(mark, clipLevels.length));
    if (span == null) return null;
    _lastCut = span.$2;
    final from = max(_start, span.$1 * _frameBytes), to = span.$2 * _frameBytes;
    if (to - from < _frameBytes) return null;
    final out = Uint8List(to - from);
    var at = _start;
    for (final c in _chunks) {
      final a = max(from, at), b = min(to, at + c.length);
      if (a < b) out.setRange(a - from, b - from, c, a - at);
      at += c.length;
    }
    return _raise(out, clip);
  }

  (int, int)? _match(List<double> clipLevels) {
    final n = clipLevels.length, m = _levels.length;
    if (n < 20 || m < 20) return null;
    final a = _shape(clipLevels), b = _shape(_levels);
    final stride = max(1, n ~/ 1500);
    // A little may be missing at either end: the second recorder starts and
    // delivers a moment after the first.
    const head = 30, tail = 40;
    final from = max(-head, _lastCut - _levelBase - 50);
    var best = -2.0, bestAt = 0;
    for (var o = from; o <= m - n + tail; o++) {
      final first = max(0, -o), last = min(n, m - o);
      if (last - first < max(15, n - head - tail)) continue;
      var count = 0;
      var sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0;
      for (var i = first; i < last; i += stride) {
        final x = a[i], y = b[o + i];
        count++;
        sa += x;
        sb += y;
        saa += x * x;
        sbb += y * y;
        sab += x * y;
      }
      final va = saa - sa * sa / count, vb = sbb - sb * sb / count;
      // Steady sound has no shape to recognize.
      if (va < count * 4 || vb < count * 4) continue;
      final score = (sab - sa * sb / count) / sqrt(va * vb);
      // Of two equal matches the later one is the turn that just ended.
      final ranked = score - (m - n - o).abs() * 0.00005;
      if (ranked > best) {
        best = ranked;
        bestAt = o;
      }
    }
    if (best < _minMatch) return null;
    // Only silence may be missing.
    final loud = clipLevels.reduce(max) - 25;
    for (var i = 0; i < n; i++) {
      if ((i < -bestAt || i >= m - bestAt) && clipLevels[i] > loud) return null;
    }
    return (_levelBase + max(0, bestAt), _levelBase + min(m, bestAt + n));
  }

  /// From [mark] on, without the silence around the speech.
  (int, int)? _speechSince(int mark, int clipFrames) {
    final levels = _levels.sublist(max(0, mark - _levelBase));
    if (levels.length < 20) return null;
    final sorted = [...levels]..sort();
    final limit = max(sorted[sorted.length ~/ 5] + 8, sorted[(sorted.length * 0.98).floor()] - 30);
    final first = levels.indexWhere((l) => l > limit);
    if (first < 0) return null;
    final last = levels.lastIndexWhere((l) => l > limit);
    final start = max(0, first - 20), end = min(levels.length, last + 26);
    if (end - start > clipFrames * 2.5 + 100) return null;
    final base = max(mark, _levelBase);
    return (base + start, base + end);
  }

  /// Smoothed, with everything far below the loudest part made equal: noise
  /// suppression changes only what lies there.
  static List<double> _shape(List<double> levels) {
    final floor = levels.reduce(max) - 35;
    final out = Float64List(levels.length);
    for (var i = 0; i < out.length; i++) {
      var sum = 0.0;
      final a = max(0, i - 2), b = min(levels.length - 1, i + 2);
      for (var k = a; k <= b; k++) {
        sum += max(floor, levels[k]);
      }
      out[i] = sum / (b - a + 1);
    }
    return out;
  }

  static List<double> _envelope(Uint8List pcm, int rate) {
    final data = ByteData.sublistView(pcm);
    final frame = rate ~/ 100;
    return [
      for (var f = 0; (f + 1) * frame * 2 <= pcm.length; f++)
        _db(() {
          var e = 0.0;
          for (var i = f * frame; i < (f + 1) * frame; i++) {
            final s = data.getInt16(i * 2, Endian.little);
            e += s * s;
          }
          return e / frame;
        }()),
    ];
  }

  static double _db(double power) => 10 * log(power + 1) / ln10;

  /// The call's automatic gain made [clip] louder; a quiet microphone gets
  /// the same here, as far as its peaks allow.
  static Uint8List _raise(Uint8List pcm, Uint8List clip) {
    (double, int) measure(Uint8List p) {
      final d = ByteData.sublistView(p);
      var e = 0.0;
      var peak = 0;
      for (var i = 0; i + 1 < p.length; i += 2) {
        final s = d.getInt16(i, Endian.little);
        e += s * s;
        peak = max(peak, s.abs());
      }
      return (sqrt(e / max(1, p.length ~/ 2)), peak);
    }

    final (rms, peak) = measure(pcm);
    if (rms < 1) return pcm;
    final gain = min(measure(clip).$1 / rms, min(16.0, 29000 / max(1, peak)));
    if (gain <= 1.05) return pcm;
    final d = ByteData.sublistView(pcm);
    for (var i = 0; i + 1 < pcm.length; i += 2) {
      d.setInt16(i, (d.getInt16(i, Endian.little) * gain).round(), Endian.little);
    }
    return pcm;
  }
}
