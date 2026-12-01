import 'dart:async';

/// Ends an SSH connection that has gone silent, the way a dead mobile
/// network leaves it: dartssh2's own keepalive waits for each reply with no
/// deadline, so a stalled connection would hang forever.
///
/// Any byte that arrives counts as a sign of life ([received]). After
/// [idle] with none, it pings; when nothing at all arrives within
/// [deadline] after the ping, it calls [close]. [check] pings at once, as
/// when the app comes back to the front or the network changed.
///
/// A deadline that ran out while the app was frozen or the device slept
/// says nothing about the link: when its timer fires more than [slack]
/// late, or the wall clock moved more than [slack] past the monotonic one,
/// it pings again instead of judging. While [pause]d, as while the app is
/// in the background, it still pings after [idle], which keeps a carrier's
/// NAT from forgetting the connection, but judges nothing; [resume] pings
/// at once and judges again.
class LinkLiveness {
  /// [monotonic] and [wall] are the clocks, for tests.
  LinkLiveness({
    required this._ping,
    required this._close,
    this.idle = defaultIdle,
    this.deadline = defaultDeadline,
    this.slack = const Duration(seconds: 2),
    Duration Function()? monotonic,
    DateTime Function()? wall,
  }) : _monotonic = monotonic ?? (() => _clock.elapsed),
       _wall = wall ?? DateTime.now;

  /// Mobile radios wake for dartssh2's keepalive every 10 s already.
  static const defaultIdle = Duration(seconds: 10);

  /// Room for a slow LTE link, and for Tailscale to find its way again
  /// after a network change: its connections survive one.
  static const defaultDeadline = Duration(seconds: 10);

  static final _clock = Stopwatch()..start();

  final Future<void> Function() _ping;
  final void Function() _close;
  final Duration idle;
  final Duration deadline;
  final Duration slack;
  final Duration Function() _monotonic;
  final DateTime Function() _wall;

  Duration _lastReceived = Duration.zero;
  Timer? _idleTimer;
  Timer? _deadlineTimer;

  /// When the ping that waits for its deadline went, on each clock; null
  /// while none waits.
  (Duration, DateTime)? _pingSent;
  var _stopped = false;
  var _paused = false;

  /// Pings sent so far, for tests.
  int get pings => _pings;
  var _pings = 0;

  /// Whether a ping waits for its deadline, for tests.
  bool get waiting => _pingSent != null;

  /// Starts watching; the link counts as alive now.
  void start() {
    if (_stopped) return;
    received();
  }

  /// Bytes arrived: the link is alive.
  void received() {
    if (_stopped) return;
    _lastReceived = _monotonic();
    _deadlineTimer?.cancel();
    _deadlineTimer = null;
    _pingSent = null;
    // One timer for a stream of chunks: it checks the time when it fires.
    _idleTimer ??= Timer(idle, _onIdle);
  }

  void _onIdle() {
    _idleTimer = null;
    if (_stopped) return;
    final left = idle - (_monotonic() - _lastReceived);
    if (left > Duration.zero) {
      _idleTimer = Timer(left, _onIdle);
      return;
    }
    if (_paused) {
      // Keeps the NAT mapping; the reply, as any byte, restarts the timer.
      _pings++;
      _sendPing();
      _idleTimer = Timer(idle, _onIdle);
      return;
    }
    check();
  }

  /// Pings now, unless a ping is waiting for its deadline already. Does
  /// nothing while paused.
  void check() {
    if (_stopped || _paused || _pingSent != null) return;
    _pingSent = (_monotonic(), _wall());
    _pings++;
    _deadlineTimer = Timer(deadline, _judge);
    _sendPing();
  }

  /// The reply arrives as bytes, which [received] counts; an error means
  /// the connection closed, which its owner sees.
  void _sendPing() => unawaited(_ping().catchError((Object _) {}));

  void _judge() {
    _deadlineTimer = null;
    final sent = _pingSent;
    if (_stopped || sent == null) return;
    final monotonic = _monotonic() - sent.$1;
    final wall = _wall().difference(sent.$2);
    if (monotonic - deadline > slack || wall - monotonic > slack) {
      _pingSent = null;
      check();
      return;
    }
    stop();
    _close();
  }

  /// Stops judging until [resume], and drops the ping on its way; pings
  /// still go after [idle].
  void pause() {
    if (_stopped) return;
    _paused = true;
    _deadlineTimer?.cancel();
    _deadlineTimer = null;
    _pingSent = null;
    _idleTimer ??= Timer(idle, _onIdle);
  }

  /// Judges again, and pings at once.
  void resume() {
    if (_stopped || !_paused) return;
    _paused = false;
    received();
    check();
  }

  /// Stops watching, as when the connection has closed.
  void stop() {
    _stopped = true;
    _idleTimer?.cancel();
    _deadlineTimer?.cancel();
    _idleTimer = null;
    _deadlineTimer = null;
  }
}
