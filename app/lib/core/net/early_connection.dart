import 'dart:async';
import 'dart:io';

typedef SocketOpener = Future<Socket> Function(String host, int port);

/// A connection to a host opened before its request is ready, so the request
/// does not wait for DNS, TCP and TLS. The first request of [client] uses it;
/// a later or late request opens its own.
class EarlyConnection {
  EarlyConnection(Uri uri, {SocketOpener? open, Duration maxIdle = const Duration(seconds: 8)})
    : this._(_httpUri(uri), open, maxIdle);

  EarlyConnection._(this.uri, SocketOpener? open, this.maxIdle)
    : _open =
          open ??
          ((host, port) => uri.isScheme('https')
              ? SecureSocket.connect(host, port, timeout: _timeout)
              : Socket.connect(host, port, timeout: _timeout)) {
    // Behind a proxy HttpClient has to build the tunnel itself.
    if (HttpClient.findProxyFromEnvironment(uri) != 'DIRECT') return;
    final socket = _socket = _open(uri.host, uri.port);
    unawaited(socket.then<void>((_) => _idle.start(), onError: (Object _) {}));
  }

  static const _timeout = Duration(seconds: 10);

  /// The address as HttpClient sees it, with its default port.
  static Uri _httpUri(Uri uri) => uri.isScheme('wss')
      ? uri.replace(scheme: 'https')
      : uri.isScheme('ws')
      ? uri.replace(scheme: 'http')
      : uri;

  final Uri uri;

  /// Servers close connections that stay silent; an older one is not used.
  final Duration maxIdle;
  final SocketOpener _open;
  final _idle = Stopwatch();
  Future<Socket>? _socket;

  /// The connection the last request got; null behind a proxy.
  Socket? used;

  HttpClient client() => HttpClient()
    ..connectionTimeout = _timeout
    ..connectionFactory = (url, proxyHost, proxyPort) async => proxyHost != null
        ? await Socket.startConnect(proxyHost, proxyPort!)
        : ConnectionTask.fromSocket(_take(url), () {});

  Future<Socket> _take(Uri url) async {
    // WebSocket.connect passes a wss address on as https with port 0.
    final port = url.port != 0
        ? url.port
        : url.isScheme('https')
        ? HttpClient.defaultHttpsPort
        : HttpClient.defaultHttpPort;
    final early = url.host == uri.host && port == uri.port ? _socket : null;
    if (early != null) {
      _socket = null;
      try {
        final socket = await early;
        if (_idle.elapsed < maxIdle) return used = socket;
        socket.destroy();
      } catch (_) {
        // Try once more; a second failure is the request's own.
      }
    }
    return used = await _open(url.host, port);
  }

  /// Closes the connection if no request took it.
  void drop() {
    final socket = _socket;
    _socket = null;
    if (socket != null) unawaited(socket.then<void>((s) => s.destroy(), onError: (Object _) {}));
  }
}
