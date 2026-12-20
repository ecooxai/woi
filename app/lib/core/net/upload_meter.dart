import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// Tells when the server has received what was written to a connection, from
/// the kernel's own TCP counters (Linux and Android). dart:io only tells when
/// it accepted the data, which says nothing about a slow uplink.
class UploadMeter {
  UploadMeter(this._read);

  UploadMeter.socket(Socket socket) : _read = (() => _tcpInfo(socket));

  /// Bytes handed to the network so far and bytes the other side confirmed;
  /// null when the system does not say.
  final ({int written, int acked})? Function() _read;

  static const _poll = Duration(milliseconds: 4), _limit = Duration(seconds: 60);

  /// Polls without another write that end a message of unknown length.
  static const _stillPolls = 3;

  /// The place in the stream to measure from; null without counters.
  int? mark() => _read()?.written;

  /// How long from now until everything after [mark] has arrived: [bytes]
  /// when known, otherwise (compressed messages) what is written until the
  /// connection pauses, but [atLeast] that many. Null when that cannot be told.
  Future<Duration?> uploaded(int mark, {int? bytes, int atLeast = 0}) async {
    final watch = Stopwatch()..start();
    var last = mark, still = 0;
    Duration? arrived;
    while (watch.elapsed < _limit) {
      final now = _read();
      if (now == null) return null;
      if (bytes != null) {
        if (now.acked >= mark + bytes) return watch.elapsed;
      } else if (now.written > mark) {
        if (now.written != last) {
          last = now.written;
          still = 0;
          arrived = null;
        } else {
          still++;
        }
        if (now.acked >= last) arrived ??= watch.elapsed;
        if (arrived != null && still >= _stillPolls && last - mark >= atLeast) return arrived;
      }
      await Future<void>.delayed(_poll);
    }
    return null;
  }

  /// `struct tcp_info` of linux/tcp.h.
  static ({int written, int acked})? _tcpInfo(Socket socket) {
    if (!Platform.isLinux && !Platform.isAndroid) return null;
    try {
      final raw = socket.getRawOption(RawSocketOption(RawSocketOption.levelTcp, 11, Uint8List(232)));
      final info = ByteData.sublistView(raw);
      final acked = info.getUint64(120, Endian.host);
      final notSent = info.getUint32(144, Endian.host);
      final sent = info.getUint64(200, Endian.host), again = info.getUint64(208, Endian.host);
      // Kernels before 4.19 do not count sent bytes. A new connection has had
      // its opening confirmed, which counts as one.
      return sent == 0 && acked > 1 ? null : (written: sent - again + notSent, acked: acked);
    } catch (_) {
      return null; // Closed, or taken over by a proxy tunnel.
    }
  }
}
