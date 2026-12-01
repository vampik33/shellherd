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
/// in the background, it does not judge at all; [resume] pings at once.
class LinkLiveness {
  LinkLiveness({
    required this._ping,
    required this._close,
    this.idle = defaultIdle,
    this.deadline = defaultDeadline,
    this.slack = const Duration(seconds: 2),
  });

  /// Mobile radios wake for dartssh2's keepalive every 10 s already.
  static const defaultIdle = Duration(seconds: 10);

  /// Room for a slow LTE link, and for Tailscale to find its way again
  /// after a network change: its connections survive one.
  static const defaultDeadline = Duration(seconds: 10);

  final Future<void> Function() _ping;
  final void Function() _close;
  final Duration idle;
  final Duration deadline;
  final Duration slack;

  final _sinceReceived = Stopwatch();
  Timer? _idleTimer;
  Timer? _deadlineTimer;
  Stopwatch? _sincePing;
  DateTime? _pingSentAt;
  var _stopped = false;
  var _paused = false;

  /// Pings sent so far, for tests.
  int get pings => _pings;
  var _pings = 0;

  /// Starts watching; the link counts as alive now.
  void start() {
    if (_stopped) return;
    received();
  }

  /// Bytes arrived: the link is alive.
  void received() {
    if (_stopped) return;
    _sinceReceived
      ..reset()
      ..start();
    if (_paused) return;
    _deadlineTimer?.cancel();
    _deadlineTimer = null;
    _sincePing = null;
    // One timer for a stream of chunks: it checks the time when it fires.
    _idleTimer ??= Timer(idle, _onIdle);
  }

  void _onIdle() {
    _idleTimer = null;
    if (_stopped) return;
    final left = idle - _sinceReceived.elapsed;
    if (left > Duration.zero) {
      _idleTimer = Timer(left, _onIdle);
      return;
    }
    check();
  }

  /// Pings now, unless a ping is waiting for its deadline already.
  void check() {
    if (_stopped || _paused || _sincePing != null) return;
    _sincePing = Stopwatch()..start();
    _pingSentAt = DateTime.now();
    _pings++;
    _deadlineTimer = Timer(deadline, _judge);
    // The reply arrives as bytes, which [received] counts; an error means
    // the connection closed, which its owner sees.
    unawaited(_ping().catchError((Object _) {}));
  }

  void _judge() {
    _deadlineTimer = null;
    final sincePing = _sincePing;
    final sentAt = _pingSentAt;
    if (_stopped || sincePing == null || sentAt == null) return;
    final monotonic = sincePing.elapsed;
    final wall = DateTime.now().difference(sentAt);
    if (monotonic - deadline > slack || wall - monotonic > slack) {
      _sincePing = null;
      check();
      return;
    }
    stop();
    _close();
  }

  /// Stops judging until [resume], and drops the ping on its way.
  void pause() {
    if (_stopped) return;
    _paused = true;
    _cancelTimers();
    _sincePing = null;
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
    _cancelTimers();
  }

  void _cancelTimers() {
    _idleTimer?.cancel();
    _deadlineTimer?.cancel();
    _idleTimer = null;
    _deadlineTimer = null;
  }
}
