import 'dart:async';
import 'dart:io' show HandshakeException, SocketException;

import 'package:test/test.dart';
import 'package:xmpp_dart/src/connection.dart';
import 'package:xmpp_dart/src/stream_management.dart';
import 'package:xmpp_dart/src/transport.dart';
import 'package:xmpp_dart/src/xml.dart';
import 'package:xmpp_dart/xmpp_dart.dart' show ReconnectException, SaslException, TlsException, XmppClient, XmppState;

import 'support/fake_transport.dart';

const _sm = StreamManagement.ns;
const _header =
    "<stream:stream xmlns='jabber:client' "
    "xmlns:stream='http://etherx.jabber.org/streams' id='s1'>";

String _features(String inner) => '$_header<stream:features>$inner</stream:features>';

const _plain =
    "<mechanisms xmlns='urn:ietf:params:xml:ns:xmpp-sasl'>"
    '<mechanism>PLAIN</mechanism></mechanisms>';

const _bindResult =
    "<iq type='result' id='bind'>"
    "<bind xmlns='urn:ietf:params:xml:ns:xmpp-bind'>"
    '<jid>alice@ex/res</jid></bind></iq>';

Future<void> _startTls(FakeTransport t) async {
  t.deliver(_features("<starttls xmlns='urn:ietf:params:xml:ns:xmpp-tls'/>"));
  await pump();
  t.deliver("<proceed xmlns='urn:ietf:params:xml:ns:xmpp-tls'/>");
  await pump();
}

Future<void> _login(FakeTransport t, {bool starttls = true}) async {
  if (starttls) {
    await _startTls(t);
    expect(t.tlsUpgraded, isTrue);
  }
  t.deliver(_features(_plain));
  await pump();
  t.deliver("<success xmlns='urn:ietf:params:xml:ns:xmpp-sasl'/>");
  await pump();
  t.deliver(_features(''));
  await pump();
  t.deliver(_bindResult);
  await pump();
}

Future<T> _deadline<T>(Future<T> future, String milestone) => future.timeout(
  const Duration(seconds: 5),
  onTimeout: () => throw TimeoutException('Timed out waiting for $milestone'),
);

void main() {
  for (final entry in <String, Object>{
    'socket reset': const SocketException('Connection reset by peer'),
    'peer handshake termination': const HandshakeException('Connection terminated during handshake'),
    'upgrade timeout': TimeoutException('TLS upgrade timed out'),
    'wrapped socket reset': TlsException('TLS interrupted', cause: const SocketException('Connection reset')),
  }.entries) {
    test('auto-reconnect survives a TLS ${entry.key} and reaches online again', () async {
      final transports = <FakeTransport>[];
      final failedDial = Completer<FakeTransport>();
      final recoveredDial = Completer<FakeTransport>();
      final client = XmppClient(
        host: 'ex',
        domain: 'ex',
        username: 'alice',
        password: 'secret',
        autoReconnect: true,
        reconnectBase: Duration.zero,
        transportFactory: (host, port, {secure = false}) async {
          if (transports.length >= 3) throw SaslException('Unexpected extra TLS reconnect attempt');
          final t = FakeTransport();
          transports.add(t);
          if (transports.length == 2) {
            t.tlsError = entry.value;
            failedDial.complete(t);
          }
          if (transports.length == 3) recoveredDial.complete(t);
          return t;
        },
      );
      addTearDown(client.close);
      final errors = <Object>[];
      final states = <XmppState>[];
      final errorSub = client.errors.listen(errors.add);
      final stateSub = client.states.listen(states.add);
      addTearDown(errorSub.cancel);
      addTearDown(stateSub.cancel);

      final initial = client.connect();
      await pump();
      await _login(transports.single);
      await initial;
      transports.first.drop();
      await _startTls(await _deadline(failedDial.future, 'failed TLS dial'));
      final recovered = await _deadline(recoveredDial.future, 'TLS recovery dial');
      await _login(recovered);
      expect(transports[1].closed, isTrue);
      expect(transports[1].writes.any((w) => w.contains('<auth')), isFalse);
      expect(states.where((state) => state == XmppState.online), hasLength(2));
      expect(client.jid.toString(), 'alice@ex/res');
      expect(errors, isEmpty);
      expect(transports, hasLength(3));
    });
  }

  for (final entry in <String, Object>{
    'certificate rejection': const HandshakeException('Certificate verification failed'),
    'TLS policy failure': TlsException('Pinned certificate changed'),
  }.entries) {
    test('auto-reconnect stops after a TLS ${entry.key}', () async {
      final transports = <FakeTransport>[];
      final failedDial = Completer<FakeTransport>();
      final stopped = Completer<ReconnectException>();
      final client = XmppClient(
        host: 'ex',
        domain: 'ex',
        username: 'alice',
        password: 'secret',
        autoReconnect: true,
        reconnectBase: Duration.zero,
        transportFactory: (host, port, {secure = false}) async {
          if (transports.length >= 2) throw SaslException('Unexpected retry after permanent TLS failure');
          final t = FakeTransport();
          transports.add(t);
          if (transports.length == 2) {
            t.tlsError = entry.value;
            failedDial.complete(t);
          }
          return t;
        },
      );
      addTearDown(client.close);
      final errors = <Object>[];
      final sub = client.errors.listen((error) {
        errors.add(error);
        if (error is ReconnectException && !stopped.isCompleted) stopped.complete(error);
      });
      addTearDown(sub.cancel);
      final initial = client.connect();
      await pump();
      await _login(transports.single);
      await initial;
      transports.first.drop();
      await _startTls(await _deadline(failedDial.future, 'failed TLS dial'));
      await _deadline(stopped.future, 'permanent TLS reconnect stop');
      expect(transports, hasLength(2));
      expect(
        errors.whereType<ReconnectException>().single.cause,
        isA<TlsException>().having((e) => e.cause, 'cause', same(entry.value)),
      );
      expect(transports[1].closed, isTrue);
      expect(transports[1].writes.any((w) => w.contains('<auth')), isFalse);
    });
  }

  for (final entry in <String, Object>{
    'socket reset': const SocketException('Connection reset by peer'),
    'peer handshake termination': const HandshakeException('Connection terminated during handshake'),
  }.entries) {
    test('direct TLS reconnect recovers after a ${entry.key}', () async {
      final first = FakeTransport();
      final recovered = FakeTransport();
      final recoveredDial = Completer<FakeTransport>();
      final secureFlags = <bool>[];
      var attempts = 0;
      final client = XmppClient(
        host: 'ex',
        domain: 'ex',
        username: 'alice',
        password: 'secret',
        tls: TlsMode.direct,
        autoReconnect: true,
        reconnectBase: Duration.zero,
        transportFactory: (host, port, {secure = false}) async {
          secureFlags.add(secure);
          attempts++;
          if (attempts == 1) return first;
          if (attempts == 2) throw entry.value;
          if (attempts > 3) throw SaslException('Unexpected extra direct TLS attempt');
          recoveredDial.complete(recovered);
          return recovered;
        },
      );
      addTearDown(client.close);
      final errors = <Object>[];
      final states = <XmppState>[];
      final errorSub = client.errors.listen(errors.add);
      final stateSub = client.states.listen(states.add);
      addTearDown(errorSub.cancel);
      addTearDown(stateSub.cancel);
      final initial = client.connect();
      await pump();
      await _login(first, starttls: false);
      await initial;
      first.drop();
      await _login(await _deadline(recoveredDial.future, 'direct TLS recovery dial'), starttls: false);
      expect(secureFlags, [true, true, true]);
      expect(attempts, 3);
      expect(states.where((state) => state == XmppState.online), hasLength(2));
      expect(client.jid.toString(), 'alice@ex/res');
      expect(errors, isEmpty);
    });
  }

  test('direct TLS trust rejection stops automatic reconnection', () async {
    final first = FakeTransport();
    const rejected = HandshakeException('Certificate verification failed');
    var attempts = 0;
    final secureFlags = <bool>[];
    final stopped = Completer<ReconnectException>();
    final client = XmppClient(
      host: 'ex',
      domain: 'ex',
      username: 'alice',
      password: 'secret',
      tls: TlsMode.direct,
      autoReconnect: true,
      reconnectBase: Duration.zero,
      transportFactory: (host, port, {secure = false}) async {
        secureFlags.add(secure);
        if (++attempts == 1) return first;
        if (attempts == 2) throw rejected;
        // Bound a broken retry policy so this regression cannot leak a loop.
        throw SaslException('Unexpected extra attempt');
      },
    );
    addTearDown(client.close);
    final errors = <Object>[];
    final sub = client.errors.listen((error) {
      errors.add(error);
      if (error is ReconnectException && !stopped.isCompleted) stopped.complete(error);
    });
    addTearDown(sub.cancel);
    final initial = client.connect();
    await pump();
    await _login(first, starttls: false);
    await initial;
    first.drop();
    await _deadline(stopped.future, 'direct TLS trust rejection');
    expect(secureFlags, [true, true]);
    expect(attempts, 2);
    expect(errors.whereType<ReconnectException>().single.cause, same(rejected));
  });

  test('auto-reconnect resumes the SM session and replays queued stanzas', () async {
    final transports = <FakeTransport>[];
    Future<Transport> factory(String host, int port, {bool secure = false}) async {
      final t = FakeTransport();
      transports.add(t);
      return t;
    }

    final client = XmppClient(
      host: 'ex',
      domain: 'ex',
      username: 'alice',
      password: 'secret',
      tls: TlsMode.none,
      streamManagement: true,
      autoReconnect: true,
      transportFactory: factory,
    );

    // --- initial login + SM enable ---
    final fut = client.connect();
    await pump();
    final t1 = transports[0];
    t1.deliver(_features(_plain));
    await pump();
    t1.deliver("<success xmlns='urn:ietf:params:xml:ns:xmpp-sasl'/>");
    await pump();
    t1.deliver(_features("<sm xmlns='$_sm'/>"));
    await pump();
    t1.deliver(_bindResult);
    await pump();
    t1.deliver("<enabled xmlns='$_sm' id='sess1' resume='true'/>");
    await fut;
    await pump();

    // Send a stanza; it goes on the unacked queue.
    await client.send(xml('message', attrs: {'id': 'm1'}));
    await pump();

    // --- connection drops ---
    t1.drop();
    await pump();

    // A second transport is created for the reconnect.
    expect(transports.length, 2);
    final t2 = transports[1];

    // Re-auth, then resume instead of bind.
    t2.deliver(_features(_plain));
    await pump();
    t2.deliver("<success xmlns='urn:ietf:params:xml:ns:xmpp-sasl'/>");
    await pump();
    t2.deliver(_features(''));
    await pump();
    expect(t2.writes.any((w) => w.contains('<resume') && w.contains('sess1')), isTrue);

    // Server had received 0 of our stanzas -> we resend m1.
    t2.deliver("<resumed xmlns='$_sm' h='0'/>");
    await pump();

    expect(client.jid.toString(), 'alice@ex/res');
    expect(t2.writes.any((w) => w.contains('<bind')), isFalse);
    expect(t2.writes.any((w) => w.contains('id="m1"')), isTrue);

    await client.close();
  });

  test('auto-answers XEP-0199 ping', () async {
    final transports = <FakeTransport>[];
    Future<Transport> factory(String host, int port, {bool secure = false}) async {
      final t = FakeTransport();
      transports.add(t);
      return t;
    }

    final client = XmppClient(
      host: 'ex',
      domain: 'ex',
      username: 'alice',
      password: 'secret',
      tls: TlsMode.none,
      transportFactory: factory,
    );

    final fut = client.connect();
    await pump();
    final t = transports[0];
    t.deliver(_features(_plain));
    await pump();
    t.deliver("<success xmlns='urn:ietf:params:xml:ns:xmpp-sasl'/>");
    await pump();
    t.deliver(_features(''));
    await pump();
    t.deliver(_bindResult);
    await fut;
    await pump();

    t.deliver(
      "<iq type='get' from='srv.ex' id='p1'>"
      "<ping xmlns='urn:xmpp:ping'/></iq>",
    );
    await pump();

    expect(t.writes.any((w) => w.contains('type="result"') && w.contains('id="p1"')), isTrue);

    await client.close();
  });

  test('permanent failure on reconnect surfaces as ReconnectException', () async {
    final transports = <FakeTransport>[];
    Future<Transport> factory(String host, int port, {bool secure = false}) async {
      final t = FakeTransport();
      transports.add(t);
      return t;
    }

    final client = XmppClient(
      host: 'ex',
      domain: 'ex',
      username: 'alice',
      password: 'secret',
      tls: TlsMode.none,
      streamManagement: true,
      autoReconnect: true,
      reconnectBase: const Duration(milliseconds: 1),
      transportFactory: factory,
    );
    final errors = <Object>[];
    client.errors.listen(errors.add);

    final fut = client.connect();
    await pump();
    final t1 = transports[0];
    t1.deliver(_features(_plain));
    await pump();
    t1.deliver("<success xmlns='urn:ietf:params:xml:ns:xmpp-sasl'/>");
    await pump();
    t1.deliver(_features("<sm xmlns='$_sm'/>"));
    await pump();
    t1.deliver(_bindResult);
    await pump();
    t1.deliver("<enabled xmlns='$_sm' id='sess1' resume='true'/>");
    await fut;
    await pump();

    t1.drop();
    await pump();

    // On reconnect the server rejects auth -> permanent -> no more retries.
    final t2 = transports[1];
    t2.deliver(_features(_plain));
    await pump();
    t2.deliver(
      "<failure xmlns='urn:ietf:params:xml:ns:xmpp-sasl'>"
      '<not-authorized/></failure>',
    );
    await pump(16); // auth-fail -> teardown -> Reconnect give-up -> emit

    expect(errors.whereType<ReconnectException>(), isNotEmpty);
    expect(transports.length, 2); // did not keep retrying

    await client.close();
  });

  test('does not reconnect after an explicit close', () async {
    final transports = <FakeTransport>[];
    Future<Transport> factory(String host, int port, {bool secure = false}) async {
      final t = FakeTransport();
      transports.add(t);
      return t;
    }

    final client = XmppClient(
      host: 'ex',
      domain: 'ex',
      username: 'alice',
      password: 'secret',
      tls: TlsMode.none,
      streamManagement: true,
      autoReconnect: true,
      transportFactory: factory,
    );

    final fut = client.connect();
    await pump();
    final t1 = transports[0];
    t1.deliver(_features(_plain));
    await pump();
    t1.deliver("<success xmlns='urn:ietf:params:xml:ns:xmpp-sasl'/>");
    await pump();
    t1.deliver(_features("<sm xmlns='$_sm'/>"));
    await pump();
    t1.deliver(_bindResult);
    await pump();
    t1.deliver("<enabled xmlns='$_sm' id='sess1' resume='true'/>");
    await fut;
    await pump();

    await client.close();
    await pump();

    expect(transports.length, 1); // no reconnect attempted
  });
}
