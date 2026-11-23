import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';
import 'package:xmpp_dart/src/transport.dart';

import 'support/fake_transport.dart' show pump;

void main() {
  test('TcpTransport connects, writes, receives, and closes', () async {
    // Loopback echo server.
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((sock) {
      sock.listen(sock.add); // echo bytes back
    });
    addTearDown(server.close);

    final t = await TcpTransport.connect('127.0.0.1', server.port);
    final received = StringBuffer();
    t.incoming.transform(utf8.decoder).listen(received.write);

    t.write('hello');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(received.toString(), 'hello');

    await t.close();
    await t.done; // completes without hanging
  });

  test('TcpTransport.done completes when the peer closes', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((sock) => sock.destroy()); // drop immediately
    addTearDown(server.close);

    final t = await TcpTransport.connect('127.0.0.1', server.port);
    t.incoming.listen((_) {}); // drain so the socket isn't paused
    await t.done.timeout(const Duration(seconds: 2));
    await t.close();
  });

  for (final phase in ['cancel', 'close']) {
    test('TcpTransport finalizes after a socket $phase failure', () async {
      final socket = _TestSocket(
        cancelError: phase == 'cancel' ? const SocketException('cancel failed') : null,
        closeError: phase == 'close' ? const SocketException('close failed') : null,
      );
      final transport = await _connectSocket(socket);
      final incomingClosed = Completer<void>();
      final sub = transport.incoming.listen((_) {}, onDone: incomingClosed.complete);
      addTearDown(sub.cancel);
      addTearDown(socket.destroy);

      final closing = transport.close();
      expect(transport.close(), same(closing));
      await closing.timeout(const Duration(seconds: 1));
      await transport.done.timeout(const Duration(seconds: 1));
      await incomingClosed.future.timeout(const Duration(seconds: 1));
      expect(socket.closeCalls, 1);
      expect(socket.destroyed, phase == 'close');
    });
  }

  test('TcpTransport finalizes even when cancellation throws a programming error', () async {
    final error = StateError('cancel failed');
    final socket = _TestSocket(cancelError: error);
    final transport = await _connectSocket(socket);
    final incomingClosed = Completer<void>();
    final sub = transport.incoming.listen((_) {}, onDone: incomingClosed.complete);
    addTearDown(sub.cancel);
    addTearDown(socket.destroy);

    await expectLater(transport.close(), throwsA(same(error)));
    await transport.done.timeout(const Duration(seconds: 1));
    await incomingClosed.future.timeout(const Duration(seconds: 1));
    expect(socket.closeCalls, 1);
  });

  test('TcpTransport aborts a stalled socket drain and finalizes shutdown', () async {
    final socket = _TestSocket(stallClose: true);
    final transport = await _connectSocket(socket);
    final clock = FakeAsync();
    var closed = false;
    Object? failure;
    clock.run((_) {
      unawaited(transport.close().then<void>((_) => closed = true, onError: (Object e) => failure = e));
    });
    try {
      await _flushUntil(clock, () => socket.closeCalls == 1, 'socket close never started');
      expect(closed, isFalse);
      clock.elapse(const Duration(seconds: 2));
      await _flushUntil(clock, () => closed || failure != null, 'socket drain deadline did not finalize close');
      expect(failure, isNull);
      expect(socket.destroyed, isTrue);
      await transport.done.timeout(const Duration(seconds: 1));
    } finally {
      socket.destroy();
      clock.flushMicrotasks();
      await pump();
      clock.flushMicrotasks();
    }
  });

  test('TcpTransport destroys the socket after an unexpected close error', () async {
    final error = StateError('close failed');
    final socket = _TestSocket(closeError: error);
    final transport = await _connectSocket(socket);
    addTearDown(socket.destroy);
    await expectLater(transport.close(), throwsA(same(error)));
    await transport.done.timeout(const Duration(seconds: 1));
    expect(socket.destroyed, isTrue);
  });

  test('TcpTransport close does not wait for a paused incoming listener', () async {
    final socket = _TestSocket();
    final transport = await _connectSocket(socket);
    final incomingClosed = Completer<void>();
    final sub = transport.incoming.listen((_) {}, onDone: incomingClosed.complete)..pause();
    addTearDown(sub.cancel);
    addTearDown(socket.destroy);

    await transport.close().timeout(const Duration(seconds: 1));
    await transport.done.timeout(const Duration(seconds: 1));
    expect(socket.closeCalls, 1);
    expect(() => transport.write('after close'), throwsStateError);
    sub.resume();
    await incomingClosed.future.timeout(const Duration(seconds: 1));
  });
}

Future<TcpTransport> _connectSocket(_TestSocket socket) => IOOverrides.runZoned(
  () => TcpTransport.connect('unused', 5222),
  socketConnect: (host, port, {sourceAddress, sourcePort = 0, timeout}) async => socket,
);

class _TestSocket extends Stream<Uint8List> implements Socket {
  _TestSocket({this.cancelError, this.closeError, this.stallClose = false}) {
    _incoming = StreamController<Uint8List>(
      onCancel: () {
        final error = cancelError;
        if (error != null) throw error;
      },
    );
  }

  final Object? cancelError;
  final Object? closeError;
  final bool stallClose;
  final _pendingClose = Completer<Socket>();
  late final StreamController<Uint8List> _incoming;
  int closeCalls = 0;
  bool destroyed = false;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _incoming.stream.listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);

  @override
  Future<Socket> close() async {
    closeCalls++;
    final error = closeError;
    if (error != null) throw error;
    if (stallClose) return _pendingClose.future;
    await _incoming.close();
    return this;
  }

  @override
  void destroy() {
    destroyed = true;
    if (stallClose && !_pendingClose.isCompleted) _pendingClose.complete(this);
    unawaited(_incoming.close());
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _flushUntil(FakeAsync clock, bool Function() ready, String reason) async {
  for (var turn = 0; turn < 1000; turn++) {
    clock.flushMicrotasks();
    if (ready()) return;
    await Future<void>.delayed(Duration.zero);
  }
  clock.flushMicrotasks();
  expect(ready(), isTrue, reason: reason);
}
