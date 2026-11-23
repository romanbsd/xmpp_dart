import 'dart:async';
import 'dart:io' show HandshakeException, OSError, SocketException;

import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';
import 'package:xmpp_dart/src/connection.dart';
import 'package:xmpp_dart/src/errors.dart';

import 'support/fake_transport.dart';

const _header =
    "<stream:stream xmlns='jabber:client' "
    "xmlns:stream='http://etherx.jabber.org/streams' id='s1'>";

String _features(String inner) => '$_header<stream:features>$inner</stream:features>';

const _plain =
    "<mechanisms xmlns='urn:ietf:params:xml:ns:xmpp-sasl'>"
    '<mechanism>PLAIN</mechanism></mechanisms>';

const _tlsFeature = "<starttls xmlns='urn:ietf:params:xml:ns:xmpp-tls'/>";
const _success = "<success xmlns='urn:ietf:params:xml:ns:xmpp-sasl'/>";
const _bindResult =
    "<iq type='result' id='bind'>"
    "<bind xmlns='urn:ietf:params:xml:ns:xmpp-bind'>"
    '<jid>alice@ex/r</jid></bind></iq>';

XmppConnection _conn(FakeTransport t, TlsMode tls) =>
    XmppConnection(transport: t, domain: 'ex', username: 'alice', password: 'secret', tls: tls, ackInterval: null);

class _StalledTlsTransport extends FakeTransport {
  final upgrade = Completer<void>();
  bool upgradeStarted = false;

  @override
  Future<void> upgradeTls(String host) {
    upgradeStarted = true;
    return upgrade.future;
  }
}

void main() {
  group('STARTTLS semantics', () {
    test('required but not offered -> TlsException, transport closed', () async {
      final t = FakeTransport();
      // Attach the matcher before driving so the negotiation error is handled.
      final result = expectLater(_conn(t, TlsMode.starttls).connect(), throwsA(isA<TlsException>()));
      await pump();
      t.deliver(_features(_plain)); // no <starttls>
      await result;
      expect(t.closed, isTrue); // deterministic teardown
    });

    test('opportunistic continues in plaintext when not offered', () async {
      final t = FakeTransport();
      final fut = _conn(t, TlsMode.opportunistic).connect();
      await pump();
      t.deliver(_features(_plain));
      await pump();
      expect(t.writes.any((w) => w.contains('<auth')), isTrue);

      t.deliver(_success);
      await pump();
      t.deliver(_features(''));
      await pump();
      t.deliver(_bindResult);
      expect((await fut).toString(), 'alice@ex/r');
    });

    for (final entry in <String, Object>{
      'socket reset': const SocketException('Connection reset by peer'),
      'peer handshake termination': const HandshakeException('Connection terminated during handshake'),
      'upgrade timeout': TimeoutException('TLS upgrade timed out'),
      'wrapped socket reset': TlsException('TLS interrupted', cause: const SocketException('Connection reset')),
    }.entries) {
      test('${entry.key} during TLS upgrade stays retryable and closes transport', () async {
        final t = FakeTransport()..tlsError = entry.value;
        final result = expectLater(
          _conn(t, TlsMode.starttls).connect(),
          throwsA(
            isA<TlsException>()
                .having((e) => e.isPermanent, 'isPermanent', isFalse)
                .having((e) => e.cause, 'cause', same(entry.value)),
          ),
        );
        await pump();
        t.deliver(_features(_tlsFeature));
        await pump();
        t.deliver("<proceed xmlns='urn:ietf:params:xml:ns:xmpp-tls'/>");
        await result;
        expect(t.closed, isTrue);
        expect(t.writes.any((w) => w.contains('<auth')), isFalse);
      });
    }

    for (final entry in <String, Object>{
      'certificate rejection': const HandshakeException('Certificate verification failed'),
      'termination with error details': const HandshakeException(
        'Connection terminated during handshake',
        OSError('verification failure', 20),
      ),
      'unknown handshake failure': const HandshakeException('Unrecognized TLS failure'),
      'explicit TLS policy failure': TlsException('Pinned certificate changed'),
    }.entries) {
      test('${entry.key} during TLS upgrade stays permanent', () async {
        final t = FakeTransport()..tlsError = entry.value;
        final result = expectLater(
          _conn(t, TlsMode.starttls).connect(),
          throwsA(
            isA<TlsException>()
                .having((e) => e.isPermanent, 'isPermanent', isTrue)
                .having((e) => e.cause, 'cause', same(entry.value)),
          ),
        );
        await pump();
        t.deliver(_features(_tlsFeature));
        await pump();
        t.deliver("<proceed xmlns='urn:ietf:params:xml:ns:xmpp-tls'/>");
        await result;
        expect(t.closed, isTrue);
        expect(t.writes.any((w) => w.contains('<auth')), isFalse);
      });
    }

    test('a stalled TLS upgrade times out, closes, and ignores late completion', () async {
      final clock = FakeAsync();
      late _StalledTlsTransport t;
      late XmppConnection conn;
      Object? failure;
      var succeeded = false;
      Future<void> flushUntil(bool Function() ready, String reason) async {
        for (var turn = 0; turn < 1000; turn++) {
          clock.flushMicrotasks();
          if (ready()) return;
          await Future<void>.delayed(Duration.zero);
        }
        clock.flushMicrotasks();
        expect(ready(), isTrue, reason: reason);
      }

      clock.run((_) {
        t = _StalledTlsTransport();
        conn = XmppConnection(transport: t, domain: 'ex', username: 'alice', password: 'secret', ackInterval: null);
        unawaited(
          conn.connect().then<void>(
            (_) {
              succeeded = true;
            },
            onError: (Object error) {
              failure = error;
            },
          ),
        );
      });
      try {
        clock.flushMicrotasks();
        t.deliver(_features(_tlsFeature));
        clock.flushMicrotasks();
        t.deliver("<proceed xmlns='urn:ietf:params:xml:ns:xmpp-tls'/>");
        clock.flushMicrotasks();
        await flushUntil(() => t.upgradeStarted || failure != null, 'TLS upgrade never started');
        expect(failure, isNull);
        expect(t.upgradeStarted, isTrue);
        expect(t.closed, isFalse);
        clock.elapse(conn.timeout);
        // Stream cancellation can complete in its registration zone. Advance
        // those event turns without advancing the virtual handshake deadline.
        await flushUntil(() => failure != null || succeeded, 'TLS timeout teardown never completed');
        expect(
          failure,
          isA<TlsException>()
              .having((e) => e.isPermanent, 'isPermanent', isFalse)
              .having((e) => e.cause, 'cause', isA<TimeoutException>()),
        );
        expect(t.closed, isTrue);
        final writesAfterTeardown = t.writes.toList();
        t.upgrade.complete();
        clock.flushMicrotasks();
        expect(succeeded, isFalse);
        expect(t.writes, writesAfterTeardown, reason: 'late TLS completion must not resume negotiation');
        expect(conn.state, XmppState.disconnected);
        expect(t.writes.any((w) => w.contains('<auth')), isFalse);
      } finally {
        if (!t.upgrade.isCompleted) t.upgrade.complete();
        await conn.close();
        clock.flushMicrotasks();
      }
    });

    test('handshake failure -> TlsException', () async {
      final t = FakeTransport()..tlsError = Exception('bad cert');
      final result = expectLater(_conn(t, TlsMode.starttls).connect(), throwsA(isA<TlsException>()));
      await pump();
      t.deliver(_features(_tlsFeature));
      await pump();
      t.deliver("<proceed xmlns='urn:ietf:params:xml:ns:xmpp-tls'/>");
      await result;
    });
  });

  group('namespace validation', () {
    test('SASL element in wrong namespace -> NegotiationException', () async {
      final t = FakeTransport();
      final result = expectLater(_conn(t, TlsMode.none).connect(), throwsA(isA<NegotiationException>()));
      await pump();
      t.deliver(_features(_plain));
      await pump();
      t.deliver('<success/>'); // missing SASL namespace
      await result;
    });

    test('mechanisms in wrong namespace -> SaslException', () async {
      final t = FakeTransport();
      final result = expectLater(_conn(t, TlsMode.none).connect(), throwsA(isA<SaslException>()));
      await pump();
      t.deliver(_features('<mechanisms xmlns="wrong"><mechanism>PLAIN</mechanism></mechanisms>'));
      await result;
    });
  });

  group('error surfacing + cleanup', () {
    test('incoming stream error during negotiation -> XmlParseException', () async {
      final t = FakeTransport();
      final result = expectLater(_conn(t, TlsMode.none).connect(), throwsA(isA<XmlParseException>()));
      await pump();
      t.deliverError(const FormatException('bad utf8'));
      await result;
      expect(t.closed, isTrue);
    });

    test('bind error reply -> NegotiationException', () async {
      final t = FakeTransport();
      final result = expectLater(_conn(t, TlsMode.none).connect(), throwsA(isA<NegotiationException>()));
      await pump();
      t.deliver(_features(_plain));
      await pump();
      t.deliver(_success);
      await pump();
      t.deliver(_features(''));
      await pump();
      t.deliver("<iq type='error' id='bind'><error type='cancel'/></iq>");
      await result;
    });

    test('bind result without <jid> -> NegotiationException', () async {
      final t = FakeTransport();
      final result = expectLater(_conn(t, TlsMode.none).connect(), throwsA(isA<NegotiationException>()));
      await pump();
      t.deliver(_features(_plain));
      await pump();
      t.deliver(_success);
      await pump();
      t.deliver(_features(''));
      await pump();
      t.deliver(
        "<iq type='result' id='bind'>"
        "<bind xmlns='urn:ietf:params:xml:ns:xmpp-bind'/></iq>",
      );
      await result;
    });

    test('stream error surfaces on errors stream when online', () async {
      final t = FakeTransport();
      final conn = _conn(t, TlsMode.none);
      final errors = <Object>[];
      conn.errors.listen(errors.add);
      final fut = conn.connect();
      await pump();
      t.deliver(_features(_plain));
      await pump();
      t.deliver(_success);
      await pump();
      t.deliver(_features(''));
      await pump();
      t.deliver(_bindResult);
      await fut;

      // Online: parser depth is 1, so the error is a top-level element (no
      // fresh stream header).
      t.deliver('<stream:error><host-unknown/></stream:error>');
      await pump();
      expect(errors.single, isA<StreamErrorException>());
      expect((errors.single as StreamErrorException).condition, 'host-unknown');
    });
  });
}
