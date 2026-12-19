import 'dart:async';
import 'dart:io';

typedef SocketOpener = Future<Socket> Function(String host, int port);

/// A connection to a host opened before its request is ready, so the request
/// does not wait for DNS, TCP and TLS. The first request of [client] uses it;
/// a later or late request opens its own.
class EarlyConnection {
  EarlyConnection(Uri uri, {SocketOpener? open, this.maxIdle = const Duration(seconds: 8)})
    : uri = uri.isScheme('wss') ? uri.replace(scheme: 'https') : uri,
      _open = open ?? ((host, port) => SecureSocket.connect(host, port, timeout: const Duration(seconds: 10))) {
    // Behind a proxy HttpClient has to build the tunnel itself.
    if (HttpClient.findProxyFromEnvironment(this.uri) != 'DIRECT') return;
    final socket = _socket = _open(this.uri.host, this.uri.port);
    unawaited(socket.then<void>((_) => _idle.start(), onError: (Object _) {}));
  }

  final Uri uri;

  /// Servers close connections that stay silent; an older one is not used.
  final Duration maxIdle;
  final SocketOpener _open;
  final _idle = Stopwatch();
  Future<Socket>? _socket;

  HttpClient client() => HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..connectionFactory = (url, proxyHost, proxyPort) async => proxyHost != null
        ? await Socket.startConnect(proxyHost, proxyPort!)
        : ConnectionTask.fromSocket(_take(url), () {});

  Future<Socket> _take(Uri url) async {
    final early = url.host == uri.host && url.port == uri.port ? _socket : null;
    if (early != null) {
      _socket = null;
      try {
        final socket = await early;
        if (_idle.elapsed < maxIdle) return socket;
        socket.destroy();
      } catch (_) {
        // Try once more; a second failure is the request's own.
      }
    }
    return _open(url.host, url.port);
  }

  /// Closes the connection if no request took it.
  void drop() {
    final socket = _socket;
    _socket = null;
    if (socket != null) unawaited(socket.then<void>((s) => s.destroy(), onError: (Object _) {}));
  }
}
