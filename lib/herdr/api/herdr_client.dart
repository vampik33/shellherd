import 'dart:async';

import '../../bounded_open.dart';
import 'herdr_errors.dart';
import 'json_fields.dart';
import 'models.dart';
import 'ndjson_transport.dart';

export 'herdr_errors.dart';
export 'models.dart';
export 'ndjson_transport.dart';

/// Client for the herdr JSON socket API.
///
/// Each [request] dials its own channel, because herdr closes a connection
/// after one reply. [subscribe] keeps a dedicated channel open for events.
class HerdrClient {
  HerdrClient(this._dial, {this.timeout = const Duration(seconds: 15)});

  final HerdrDialer _dial;

  /// Default time to wait for the channel to open, and then again for the
  /// reply. A dialer over a stalled network can hang, so the dial is bounded
  /// too.
  final Duration timeout;

  var _seq = 0;

  /// `sh-` marks this client's requests in herdr logs.
  String _nextId() => 'sh-${++_seq}';

  /// Sends one raw request and returns its `result` object.
  Future<Map<String, Object?>> request(
    String method, [
    Map<String, Object?> params = const {},
    Duration? timeout,
  ]) async {
    final (channel, lines, result) = await _exchange(method, params, timeout);
    await lines.cancel();
    await channel.close();
    return result;
  }

  Future<HerdrPing> ping() async =>
      HerdrPing.fromJson(await _call('ping', 'pong'));

  Future<HerdrSnapshot> snapshot() async {
    const method = 'session.snapshot';
    final r = await _call(method, 'session_snapshot');
    return HerdrSnapshot.fromJson(_field(r, 'snapshot', method));
  }

  /// Reads pane text. With [ReadFormat.ansi] the escape sequences are kept.
  Future<String> paneRead(
    String paneId, {
    ReadSource source = ReadSource.recentUnwrapped,
    ReadFormat format = ReadFormat.text,
    int? lines,
  }) async {
    const method = 'pane.read';
    final r = await _call(method, 'pane_read', {
      'pane_id': paneId,
      'source': source.wire,
      'format': format.name,
      'lines': ?lines,
      if (format == ReadFormat.ansi) 'strip_ansi': false,
    });
    return jsonField<String>(_field(r, 'read', method), 'text');
  }

  /// Sends literal [text], then herdr key names such as `enter`, in order.
  /// Success means herdr queued the input, not that a command ran.
  Future<void> paneSendInput(
    String paneId, {
    String? text,
    List<String> keys = const [],
  }) async {
    if (text == null && keys.isEmpty) {
      throw ArgumentError('paneSendInput needs text or keys');
    }
    await _call('pane.send_input', 'ok', {
      'pane_id': paneId,
      'text': ?text,
      if (keys.isNotEmpty) 'keys': keys,
    });
  }

  /// Sends herdr key names: `esc`, `enter`, `ctrl+c`, `up`, `f1`, ...
  Future<void> paneSendKeys(String paneId, List<String> keys) async {
    if (keys.isEmpty) throw ArgumentError('paneSendKeys needs keys');
    await _call('pane.send_keys', 'ok', {'pane_id': paneId, 'keys': keys});
  }

  /// Submits [text] plus Enter to the agent in [target] (a pane id or a live
  /// agent name). herdr rejects a blocked agent with `agent_blocked`.
  Future<void> agentPrompt(String target, String text) async {
    await _call('agent.prompt', 'agent_prompted', {
      'target': target,
      'text': text,
    });
  }

  /// Makes a workspace named [label] (null: herdr's name) whose shell
  /// starts in [cwd] (null: herdr's choice), without moving the focus on
  /// the PC. Returns the id of its first pane.
  Future<String> workspaceCreate({String? label, String? cwd}) async {
    const method = 'workspace.create';
    final r = await _call(method, 'workspace_created', {
      'label': ?label,
      'cwd': ?cwd,
      'focus': false,
    });
    return jsonField<String>(_field(r, 'root_pane', method), 'pane_id');
  }

  /// Closes a workspace and ends what runs in its panes.
  Future<void> workspaceClose(String workspaceId) async {
    await _call('workspace.close', 'ok', {'workspace_id': workspaceId});
  }

  /// Makes a tab in [workspaceId] with a shell, without moving the focus
  /// on the PC. Returns the id of its pane.
  Future<String> tabCreate(String workspaceId) async {
    const method = 'tab.create';
    final r = await _call(method, 'tab_created', {
      'workspace_id': workspaceId,
      'focus': false,
    });
    return jsonField<String>(_field(r, 'root_pane', method), 'pane_id');
  }

  /// Starts agent [kind] (such as `claude`) named [name] in [paneId], which
  /// must be at its shell prompt, with [args] after its program on the
  /// command line. herdr 0.9.5 answers once it has typed the command,
  /// before the agent runs: [agentLaunch] tells how it goes. A pane whose
  /// shell is not at its prompt yet fails with `agent_pane_busy`, and
  /// nothing is typed.
  /// herdr drops the name of an agent that does not take input within
  /// [ready], unless it waits on a question.
  Future<void> agentStart(
    String paneId, {
    required String name,
    required String kind,
    List<String> args = const [],
    Duration ready = const Duration(seconds: 30),
  }) async {
    await _call(
      'agent.start',
      'agent_started',
      {
        'pane_id': paneId,
        'name': name,
        'kind': kind,
        if (args.isNotEmpty) 'args': args,
        'timeout_ms': ready.inMilliseconds,
      },
      // Generous: no herdr version this was checked against waits.
      ready + timeout,
    );
  }

  /// How far the agent named [name] that [agentStart] launched has got.
  /// Fails with `agent_not_found` once herdr has dropped the name: the
  /// agent ended, or did not take input in time.
  Future<AgentLaunch> agentLaunch(String name) async {
    const method = 'agent.get';
    final r = await _call(method, 'agent_info', {'target': name});
    return AgentLaunch.fromJson(_field(r, 'agent', method));
  }

  /// Closes a pane and ends what runs in it. herdr closes a tab with its
  /// last pane, and a workspace with its last tab.
  Future<void> paneClose(String paneId) async {
    await _call('pane.close', 'ok', {'pane_id': paneId});
  }

  /// Opens an event subscription. Returns after herdr acknowledges it.
  ///
  /// herdr does not replay events from before the acknowledgement, so take
  /// a [snapshot] after this returns, not before.
  Future<HerdrSubscription> subscribe(
    List<Subscription> subscriptions, {
    Duration? timeout,
  }) async {
    if (subscriptions.isEmpty) throw ArgumentError('no subscriptions');
    const method = 'events.subscribe';
    final (channel, lines, ack) = await _exchange(method, {
      'subscriptions': [for (final s in subscriptions) s.toJson()],
    }, timeout);
    try {
      _expectType(ack, 'subscription_started', method);
    } catch (_) {
      await lines.cancel();
      await channel.close();
      rethrow;
    }
    return HerdrSubscription._(channel, lines);
  }

  /// [request] plus a check of the result `type`.
  Future<Map<String, Object?>> _call(
    String method,
    String type, [
    Map<String, Object?> params = const {},
    Duration? timeout,
  ]) async =>
      _expectType(await request(method, params, timeout), type, method);

  /// Dials, writes one request and reads its reply. On success the caller
  /// owns the open channel and line iterator; on failure both are released.
  Future<
    (HerdrChannel, StreamIterator<Map<String, Object?>>, Map<String, Object?>)
  >
  _exchange(
    String method,
    Map<String, Object?> params,
    Duration? timeout,
  ) async {
    final id = _nextId();
    final wait = timeout ?? this.timeout;
    final channel = await openChannel(_dial, wait, method);
    // A channel can fail with an error of the SSH library.
    final lines = StreamIterator(
      decodeNdjson(channel.input).handleError(
        (Object _) => throw HerdrConnectionClosedException(method),
        test: (e) => e is! HerdrException,
      ),
    );
    try {
      try {
        channel.write(
          encodeNdjson({'id': id, 'method': method, 'params': params}),
        );
      } on StateError {
        // The channel has just closed.
        throw HerdrConnectionClosedException(method);
      }
      return (channel, lines, _resultOf(await _next(lines, method, wait), id, method));
    } catch (_) {
      await lines.cancel();
      await channel.close();
      rethrow;
    }
  }

  static Future<Map<String, Object?>> _next(
    StreamIterator<Map<String, Object?>> lines,
    String method,
    Duration wait,
  ) async {
    final bool hasLine;
    try {
      hasLine = await lines.moveNext().timeout(wait);
    } on TimeoutException {
      throw HerdrTimeoutException(method, wait);
    }
    if (!hasLine) throw HerdrConnectionClosedException(method);
    return lines.current;
  }

  static Map<String, Object?> _resultOf(
    Map<String, Object?> reply,
    String id,
    String method,
  ) {
    final error = reply['error'];
    if (error is Map<String, Object?>) {
      // herdr echoes our id on errors too; an empty id means it could not
      // read the request, which is still an answer to this request.
      final replyId = reply['id'];
      if (replyId != id && replyId != '') {
        throw HerdrProtocolException('$method: reply id "$replyId" != "$id"');
      }
      throw HerdrApiException.fromJson(method, error);
    }
    if (reply['id'] != id) {
      throw HerdrProtocolException('$method: reply id "${reply['id']}" != "$id"');
    }
    final result = reply['result'];
    if (result is! Map<String, Object?>) {
      throw HerdrProtocolException('$method: reply has no result object');
    }
    return result;
  }

  static Map<String, Object?> _expectType(
    Map<String, Object?> result,
    String type,
    String method,
  ) {
    if (result['type'] != type) {
      throw HerdrProtocolException(
        '$method: expected result type "$type", got "${result['type']}"',
      );
    }
    return result;
  }

  static Map<String, Object?> _field(
    Map<String, Object?> result,
    String key,
    String method,
  ) {
    final v = result[key];
    if (v is! Map<String, Object?>) {
      throw HerdrProtocolException('$method: result has no "$key" object');
    }
    return v;
  }
}

/// A live subscription. Listen to [events] once; cancel it or call [close]
/// to release the channel.
///
/// The stream ends when herdr closes the connection. On `events_lost` it
/// emits a [HerdrApiException] and ends: the caller's cache is stale and must
/// subscribe again and take a new snapshot.
class HerdrSubscription {
  HerdrSubscription._(this._channel, this._lines);

  final HerdrChannel _channel;
  final StreamIterator<Map<String, Object?>> _lines;
  var _closed = false;

  /// Single-subscription stream of pushed events.
  late final Stream<HerdrEvent> events = _events();

  Stream<HerdrEvent> _events() {
    // A StreamController instead of async*: an async* body cannot be
    // cancelled while it waits for the next line, so cancel would hang.
    final out = StreamController<HerdrEvent>(onCancel: close);
    out.onListen = () async {
      try {
        while (await _lines.moveNext()) {
          if (out.isClosed) return;
          final line = _lines.current;
          if (line['error'] case final Map<String, Object?> error) {
            throw HerdrApiException.fromJson('events.subscribe', error);
          }
          if (!line.containsKey('event')) {
            throw const HerdrProtocolException(
              'events.subscribe: unexpected line',
            );
          }
          out.add(HerdrEvent.fromJson(line));
        }
      } on HerdrException catch (e) {
        // Includes NdjsonFormatException, a HerdrProtocolException.
        if (!out.isClosed) out.addError(e);
      } finally {
        await close();
        if (!out.isClosed) await out.close();
      }
    };
    return out.stream;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _lines.cancel();
    await _channel.close();
  }
}

/// Dials a channel for [method] within [wait]. A dial that fails is a
/// [HerdrConnectException]; one that takes too long a
/// [HerdrTimeoutException].
Future<HerdrChannel> openChannel(
  HerdrDialer dial,
  Duration wait,
  String method,
) async {
  try {
    return await openWithin(dial(), wait, (c) => unawaited(c.close()), method);
  } on HerdrException {
    rethrow;
  } catch (e) {
    throw HerdrConnectException(method, e);
  }
}

/// [boundedOpen] that throws [HerdrTimeoutException] with [method].
Future<T> openWithin<T>(
  Future<T> open,
  Duration timeout,
  void Function(T late) discard,
  String method,
) async {
  try {
    return await boundedOpen(open, timeout, discard);
  } on TimeoutException {
    throw HerdrTimeoutException(method, timeout);
  }
}
