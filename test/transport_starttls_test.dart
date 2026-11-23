import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmpp_dart/src/connection.dart';
import 'package:xmpp_dart/src/errors.dart' as xmpp;
import 'package:xmpp_dart/src/transport.dart';

/// Exercises [TcpTransport.upgradeTls] against a minimal STARTTLS-like server.
///
/// Regression for a Dart `dart:io` quirk: [SecureSocket.secure] fails with
/// "Connection terminated during handshake" when the plaintext socket's
/// subscription was canceled before the upgrade call.
void main() {
  late SecurityContext serverContext;
  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('xmpp_dart_starttls_');
    final cert = File('${tempDir.path}/cert.pem');
    final key = File('${tempDir.path}/key.pem');
    final result = await Process.run('openssl', [
      'req',
      '-x509',
      '-newkey',
      'rsa:2048',
      '-keyout',
      key.path,
      '-out',
      cert.path,
      '-days',
      '1',
      '-nodes',
      '-subj',
      '/CN=localhost',
    ]);
    expect(result.exitCode, 0, reason: 'openssl must be available to generate test certs');

    serverContext = SecurityContext()
      ..useCertificateChain(cert.path)
      ..usePrivateKey(key.path);
  });

  tearDownAll(() {
    tempDir.deleteSync(recursive: true);
  });

  test('direct TLS certificate rejection is a permanent connection failure', () async {
    final server = await SecureServerSocket.bind(InternetAddress.loopbackIPv4, 0, serverContext);
    addTearDown(server.close);
    final sub = server.listen((client) => client.destroy(), onError: (Object _) {});
    addTearDown(sub.cancel);
    await expectLater(
      TcpTransport.connect('127.0.0.1', server.port, secure: true),
      throwsA(isA<HandshakeException>().having(xmpp.isPermanentError, 'isPermanentError', isTrue)),
    );
  });

  test('direct TLS graceful peer EOF exercises the detail-free handshake error', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final peers = <Socket>[];
    final serverSub = server.listen((peer) {
      peers.add(peer);
      var closing = false;
      peer.listen(
        (_) {
          if (closing) return;
          closing = true;
          // Consume the ClientHello before sending FIN, avoiding an unread-data
          // reset so the client exercises the SDK's EOF handshake path.
          unawaited(peer.close());
        },
        onError: (Object _) {},
        onDone: peer.destroy,
      );
    });
    addTearDown(() async {
      await serverSub.cancel();
      for (final peer in peers) {
        peer.destroy();
      }
      await server.close();
    });
    await expectLater(
      TcpTransport.connect('127.0.0.1', server.port, secure: true),
      throwsA(
        isA<HandshakeException>()
            .having((e) => e.message, 'message', 'Connection terminated during handshake')
            .having((e) => e.osError, 'osError', isNull)
            .having(xmpp.isPermanentError, 'isPermanentError', isFalse),
      ),
    );
  });

  test('direct TLS abrupt peer disconnect remains retryable', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final sub = server.listen((peer) => peer.destroy());
    addTearDown(() async {
      await sub.cancel();
      await server.close();
    });
    await expectLater(
      TcpTransport.connect('127.0.0.1', server.port, secure: true),
      throwsA(
        allOf(
          // An immediate destroy may report a reset or EOF on different OSes.
          anyOf(isA<HandshakeException>(), isA<SocketException>()),
          predicate<Object>((error) => !xmpp.isPermanentError(error), 'retryable transport failure'),
        ),
      ),
    );
  });

  test('built-in transport tears down a stalled STARTTLS handshake on timeout', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final peers = <Socket>[];
    XmppConnection? connection;
    final serverSub = server.listen((peer) {
      peers.add(peer);
      peer.write(
        "<stream:stream xmlns='jabber:client' xmlns:stream='http://etherx.jabber.org/streams' id='s1'>"
        "<stream:features><starttls xmlns='urn:ietf:params:xml:ns:xmpp-tls'/></stream:features>",
      );
      final received = StringBuffer();
      var proceeding = false;
      peer.listen((bytes) {
        if (proceeding) return;
        received.write(utf8.decode(bytes, allowMalformed: true));
        if (received.toString().contains('<starttls')) {
          proceeding = true;
          peer.write("<proceed xmlns='urn:ietf:params:xml:ns:xmpp-tls'/>");
          // Deliberately never answer the TLS ClientHello.
        }
      }, onError: (Object _) {});
    });
    addTearDown(() async {
      await serverSub.cancel();
      for (final peer in peers) {
        peer.destroy();
      }
      await connection?.close();
      await server.close();
    });
    final transport = await TcpTransport.connect('127.0.0.1', server.port);
    final conn = XmppConnection(
      transport: transport,
      domain: 'ex',
      username: 'alice',
      password: 'secret',
      timeout: const Duration(seconds: 1),
    );
    connection = conn;
    await expectLater(
      conn.connect().timeout(const Duration(seconds: 10)),
      throwsA(isA<xmpp.TlsException>().having((e) => e.cause, 'cause', isA<TimeoutException>())),
    );
    expect(conn.state, XmppState.disconnected);
    await transport.done.timeout(const Duration(seconds: 5));
  });

  test('closing during TLS verification rejects the upgrade and finalizes', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final sockets = <Socket>[];
    final serverSettled = Completer<void>();
    final serverSub = server.listen((peer) async {
      sockets.add(peer);
      try {
        final secure = await SecureSocket.secureServer(peer, serverContext);
        sockets.add(secure);
        secure.write('late encrypted bytes');
        await secure.flush();
      } on IOException {
        // Closing the client during verification can abort the server handshake.
      } finally {
        if (!serverSettled.isCompleted) serverSettled.complete();
      }
    });
    addTearDown(() async {
      await serverSub.cancel();
      for (final socket in sockets) {
        socket.destroy();
      }
      await server.close();
    });
    late TcpTransport transport;
    Future<void>? closing;
    transport = await TcpTransport.connect(
      '127.0.0.1',
      server.port,
      onBadCertificate: (_) {
        closing = transport.close();
        return true;
      },
    );
    final received = <int>[];
    final errors = <Object>[];
    final sub = transport.incoming.listen(received.addAll, onError: errors.add);
    addTearDown(sub.cancel);
    addTearDown(transport.close);
    await expectLater(transport.upgradeTls('localhost').timeout(const Duration(seconds: 5)), throwsStateError);
    expect(closing, isNotNull);
    await closing!.timeout(const Duration(seconds: 5));
    await transport.done.timeout(const Duration(seconds: 5));
    await serverSettled.future.timeout(const Duration(seconds: 5));
    expect(received, isEmpty);
    expect(errors, isEmpty);
  });

  test('upgradeTls completes while incoming listener is active', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);

    final serverHandshake = Completer<void>();
    server.listen((client) async {
      client.write("<proceed xmlns='urn:ietf:params:xml:ns:xmpp-tls'/>");
      await client.flush();
      final secure = await SecureSocket.secureServer(client, serverContext);
      serverHandshake.complete();
      await secure.close();
    });

    final transport = await TcpTransport.connect('127.0.0.1', server.port, onBadCertificate: (_) => true);

    final proceedSeen = Completer<void>();
    transport.incoming.transform(utf8.decoder).listen((chunk) {
      if (!proceedSeen.isCompleted && chunk.contains('proceed')) {
        proceedSeen.complete();
      }
    });

    await proceedSeen.future.timeout(const Duration(seconds: 5));
    await transport.upgradeTls('localhost');
    await serverHandshake.future.timeout(const Duration(seconds: 5));

    expect(transport.incoming, isNotNull);
    await transport.close();
  });
}
