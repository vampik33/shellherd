/// Everything [HerdrClient] throws.
sealed class HerdrException implements Exception {
  const HerdrException();
}

/// herdr answered with `{"error": {"code", "message"}}`.
///
/// Codes seen on herdr 0.9.5 include `pane_not_found`, `agent_not_found`,
/// `agent_blocked`, `invalid_request` and, on a subscription, `events_lost`.
/// herdr-core's errors come as these too (see `herdrCodeOf`).
class HerdrApiException extends HerdrException {
  const HerdrApiException(this.method, this.code, this.message, {this.hint});

  /// From the wire `error` object: `{"code": "...", "message": "..."}`.
  factory HerdrApiException.fromJson(String method, Map<String, Object?> e) =>
      HerdrApiException(
        method,
        e['code'] is String ? e['code']! as String : 'unknown',
        e['message'] is String ? e['message']! as String : '',
      );
  final String method;
  final String code;
  final String message;

  /// What to do about it, where the server says: herdr-core's `data.hint`.
  final String? hint;

  /// [message], and [hint] after it where there is one.
  String get explained {
    final hint = this.hint;
    return hint == null || hint.isEmpty ? message : '$message ($hint)';
  }

  @override
  String toString() => 'HerdrApiException($method): $code: $explained';
}

/// herdr sent something this client cannot read: bad JSON, a wrong id, a
/// missing field, or a reply type that does not fit the request. Also a
/// lookup in the remote shell that gave no value this client can use.
class HerdrProtocolException extends HerdrException {
  const HerdrProtocolException(this.message);
  final String message;

  @override
  String toString() => 'HerdrProtocolException: $message';
}

/// The dialer could not open a channel: no server, no socket, or no SSH link.
class HerdrConnectException extends HerdrException {
  const HerdrConnectException(this.method, this.cause);
  final String method;
  final Object cause;

  @override
  String toString() => 'HerdrConnectException: $method: $cause';
}

/// The channel to the herdr socket did not open: nothing listens at
/// [socketPath], so herdr is not running there. Shows only the path, since
/// the SSH server's dial error is long and says nothing more.
class HerdrNoSocketException extends HerdrConnectException {
  const HerdrNoSocketException(this.socketPath, super.method, super.cause);
  final String socketPath;

  @override
  String toString() => 'herdr socket not found at $socketPath';
}

/// The connection ended before herdr sent a reply.
class HerdrConnectionClosedException extends HerdrException {
  const HerdrConnectionClosedException(this.method);
  final String method;

  @override
  String toString() =>
      'HerdrConnectionClosedException: $method: closed before a reply';
}

/// No reply came within the timeout. A mutation may still have been applied.
class HerdrTimeoutException extends HerdrException {
  const HerdrTimeoutException(this.method, this.timeout);
  final String method;
  final Duration timeout;

  @override
  String toString() =>
      'HerdrTimeoutException: $method: no reply in ${timeout.inMilliseconds} ms';
}
