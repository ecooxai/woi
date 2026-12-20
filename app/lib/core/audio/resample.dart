import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

/// Converts PCM16 mono from [from] to [to] Hz with a windowed-sinc filter:
/// nothing above the new Nyquist frequency folds back into the speech.
Uint8List resamplePcm16(Uint8List pcm, int from, int to) {
  if (from == to || pcm.length < 2) return pcm;
  final divisor = from.gcd(to);
  final up = to ~/ divisor, down = from ~/ divisor;
  final cutoff = min(1.0, to / from) * 0.94; // of the source's Nyquist
  final half = (24 / cutoff).ceil();
  // One filter per position an output sample can have between two inputs.
  final filters = List.generate(up, (phase) {
    final taps = Float64List(2 * half);
    var sum = 0.0;
    for (var i = 0; i < taps.length; i++) {
      final x = i - half + 1 - phase / up;
      final s = x == 0 ? 1.0 : sin(pi * x * cutoff) / (pi * x * cutoff);
      final w = x.abs() >= half ? 0.0 : 0.5 + 0.5 * cos(pi * x / half);
      sum += taps[i] = s * w;
    }
    for (var i = 0; i < taps.length; i++) {
      taps[i] /= sum;
    }
    return taps;
  });
  final input = ByteData.sublistView(pcm);
  final n = pcm.length ~/ 2;
  final samples = Float64List(n);
  for (var i = 0; i < n; i++) {
    samples[i] = input.getInt16(i * 2, Endian.little).toDouble();
  }
  final count = n * up ~/ down;
  final out = Uint8List(count * 2);
  final view = ByteData.sublistView(out);
  for (var k = 0; k < count; k++) {
    final at = k * down;
    final taps = filters[at % up];
    final first = at ~/ up - half + 1;
    var v = 0.0;
    for (var i = max(0, -first), end = min(taps.length, n - first); i < end; i++) {
      v += taps[i] * samples[first + i];
    }
    view.setInt16(k * 2, v.round().clamp(-32768, 32767), Endian.little);
  }
  return out;
}

/// [resamplePcm16] off the UI thread when there is much to do.
Future<Uint8List> resamplePcm16Async(Uint8List pcm, int from, int to) async {
  if (from == to) return pcm;
  if (pcm.length < from * 2 * 3) return resamplePcm16(pcm, from, to);
  return Isolate.run(() => resamplePcm16(pcm, from, to));
}
