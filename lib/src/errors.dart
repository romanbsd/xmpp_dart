/// Error hierarchy for xmpp_dart.
///
/// Every failure carries [isPermanent]: whether reconnecting could ever fix it.
/// Auth failures, TLS policy/trust failures and protocol violations are permanent;
/// socket drops and timeouts are transient, including during a TLS upgrade.
library;

import 'dart:async';
import 'dart:io' as io;

abstract class XmppException implements Exception {
  final String message;
  XmppException(this.message);

  /// True when retrying the connection cannot resolve this failure.
  bool get isPermanent;

  @override
  String toString() => '$runtimeType: $message';
}

/// Stream conditions (RFC 6120 §4.9.3) that a reconnect may recover from.
const _transientStreamConditions = {
  'system-shutdown',
  'reset',
  'resource-constraint',
  'connection-timeout',
  'see-other-host',
};

/// A `<stream:error>` from the server. Most are unrecoverable; a few
/// (e.g. `system-shutdown`) are transient — see [isPermanent].
class StreamErrorException extends XmppException {
  /// The defined condition child, e.g. `host-unknown`, `system-shutdown`.
  final String? condition;

  /// For a `see-other-host` condition, the redirect target as sent by the
  /// server: `host`, `host:port`, or `[ipv6]:port`.
  final String? seeOtherHost;

  StreamErrorException(super.message, {this.condition, this.seeOtherHost});

  @override
  bool get isPermanent => !_transientStreamConditions.contains(condition);
}

/// Authentication failed (bad credentials, no shared mechanism). Permanent.
class SaslException extends XmppException {
  SaslException(super.message);
  @override
  bool get isPermanent => true;
}

/// A TLS/STARTTLS failure (not offered when required, handshake failure).
/// Policy, trust and unknown handshake failures are permanent. Socket errors,
/// timeouts and a peer terminating the handshake are transient.
class TlsException extends XmppException {
  TlsException(super.message, {this.cause});

  /// The original transport failure, when the TLS upgrade threw.
  final Object? cause;

  @override
  bool get isPermanent => switch (cause) {
    final XmppException inner => inner.isPermanent,
    _ => !_isTransientTlsFailure(cause),
  };
}

/// The peer violated the expected negotiation protocol (unexpected element,
/// missing data, malformed sequence). Permanent.
class NegotiationException extends XmppException {
  NegotiationException(super.message);
  @override
  bool get isPermanent => true;
}

/// A XEP-0198 protocol violation (non-monotonic or out-of-range ack counter,
/// malformed `<resumed/>`). Permanent.
class StreamManagementException extends XmppException {
  StreamManagementException(super.message);
  @override
  bool get isPermanent => true;
}

/// The incoming byte/XML stream could not be parsed. Permanent for the current
/// stream (the connection is torn down).
class XmlParseException extends XmppException {
  XmlParseException(super.message);
  @override
  bool get isPermanent => true;
}

/// Auto-reconnect gave up (a permanent failure, or [cause] was not retryable).
class ReconnectException extends XmppException {
  final Object cause;
  ReconnectException(this.cause) : super('reconnect aborted: $cause');
  @override
  bool get isPermanent => true;
}

/// Classifier used by [Reconnect]: permanent errors abort the retry loop.
/// Raw TLS failures from direct-TLS transports use the same policy as STARTTLS:
/// trust, policy and unknown failures stop retries, while transport loss retries.
bool isPermanentError(Object error) => switch (error) {
  final XmppException xmpp => xmpp.isPermanent,
  final io.TlsException tls => !_isTransientTlsFailure(tls),
  _ => false,
};

// dart:io forwards native socket failures as SocketException. Its TLS OSError
// codes come from BoringSSL, so interpreting those numbers as OS errno is unsafe.
// See the SDK's runtime/bin/secure_socket_utils.cc (ThrowIOException).
bool _isTransientTlsFailure(Object? error) => switch (error) {
  io.SocketException() || TimeoutException() => true,
  // dart:io emits this exact, detail-free error when the peer closes before
  // the handshake finishes. Do not infer trust failures from broad substrings.
  io.HandshakeException(message: 'Connection terminated during handshake', osError: null) => true,
  _ => false,
};
