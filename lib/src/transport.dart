import 'dart:async';
import 'dart:io';

/// A bidirectional byte stream to the server. The network seam: the connection
/// state machine talks only to this interface, so tests can drive it with a
/// scripted fake instead of a real socket.
abstract class Transport {
  /// Raw bytes received from the peer. Stable across a TLS upgrade.
  Stream<List<int>> get incoming;

  /// Sends a string (UTF-8 encoded on the wire).
  void write(String data);

  /// Upgrades the current plaintext connection to TLS (STARTTLS).
  Future<void> upgradeTls(String host);

  /// Closes the underlying connection.
  Future<void> close();

  /// Completes when the connection is closed (by either side).
  Future<void> get done;
}

/// [Transport] over a real TCP socket, with optional TLS.
class TcpTransport implements Transport {
  TcpTransport._(this._socket, {this._onBadCertificate}) {
    _listen();
  }

  static const _closeTimeout = Duration(seconds: 2);

  Socket _socket;
  bool _closed = false;
  Future<void>? _closing;
  StreamSubscription<List<int>>? _sub;
  final _incoming = StreamController<List<int>>();
  final _done = Completer<void>();
  final bool Function(X509Certificate certificate)? _onBadCertificate;

  /// Opens a socket. [secure] uses direct TLS (e.g. port 5223); otherwise a
  /// plaintext socket that may later be upgraded with [upgradeTls].
  ///
  /// [onBadCertificate] is forwarded to [SecureSocket.connect] / [upgradeTls]
  /// for self-signed or private-CA servers (development only).
  static Future<TcpTransport> connect(
    String host,
    int port, {
    bool secure = false,
    bool Function(X509Certificate certificate)? onBadCertificate,
  }) async {
    // ignore: close_sinks -- socket lifetime owned by [TcpTransport.close].
    final socket = secure
        ? await SecureSocket.connect(host, port, onBadCertificate: onBadCertificate)
        : await Socket.connect(host, port);
    return TcpTransport._(socket, onBadCertificate: onBadCertificate);
  }

  void _listen() {
    if (_closed) return;
    _sub = _socket.listen(
      (bytes) {
        if (!_closed) _incoming.add(bytes);
      },
      onError: (Object error, StackTrace stack) {
        if (!_closed) _incoming.addError(error, stack);
      },
      onDone: () {
        if (!_done.isCompleted) _done.complete();
      },
      cancelOnError: false,
    );
  }

  @override
  Stream<List<int>> get incoming => _incoming.stream;

  @override
  void write(String data) {
    if (_closed) throw StateError('Transport is closed');
    _socket.write(data);
  }

  @override
  Future<void> upgradeTls(String host) async {
    // SecureSocket.secure requires an active subscription on the plaintext
    // socket; canceling first causes the peer to drop the TLS handshake.
    if (_closed) throw StateError('Transport is closed');
    final oldSub = _sub;
    try {
      final secure = await SecureSocket.secure(_socket, host: host, onBadCertificate: _onBadCertificate);
      if (_closed) {
        secure.destroy();
        throw StateError('Transport closed during TLS upgrade');
      }
      _socket = secure;
      await oldSub?.cancel();
      if (_closed) {
        secure.destroy();
        throw StateError('Transport closed during TLS upgrade');
      }
      _listen();
    } catch (_) {
      if (_closed) throw StateError('Transport closed during TLS upgrade');
      rethrow;
    }
  }

  /// Gives buffered writes up to two seconds to drain, then aborts the socket.
  @override
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    try {
      try {
        await _sub?.cancel();
      } on IOException {
        // A broken socket must not prevent the remaining cleanup.
      } finally {
        _sub = null;
      }
    } finally {
      try {
        await _socket.close().timeout(_closeTimeout);
      } catch (error) {
        _socket.destroy();
        if (error is! IOException && error is! TimeoutException) rethrow;
      } finally {
        // Closing the connection must not wait for a paused incoming listener
        // to consume its done event. The controller still delivers it on resume.
        if (!_incoming.isClosed) unawaited(_incoming.close());
        if (!_done.isCompleted) _done.complete();
      }
    }
  }

  @override
  Future<void> get done => _done.future;
}
