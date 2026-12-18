import 'dart:convert';
import 'dart:io';

import 'package:shellherd/herdr/api/hc_client.dart';
import 'package:shellherd/herdr/api/herdr_errors.dart';

import 'herdr_test_session.dart';
import 'poll.dart';

/// A throwaway herdr-core in its own named session, with its own socket
/// and state directory.
///
/// It must never reach the user's own core. A shell inside the Herdr app
/// has `HC_TERMINAL_SOCKET` pointing at that core, so every `hc` command
/// here runs without the `HC_TERMINAL_*` variables, with `HC_SOCKET` set
/// to [socketPath] over any `socket` in the user's hc config, and [stop]
/// sends `server.stop` over [socketPath] only to the core
/// `hc server start` reported. [stop] also deletes its state directory.
class HcTestSession {
  HcTestSession._(this.name, this.socketPath, this._program, this._extra);

  final String name;
  final String socketPath;
  final String _program;

  /// Variables over the test's own, for the core and its terminals.
  final Map<String, String> _extra;

  /// The id of the core `hc server start` started, once the core at
  /// [socketPath] has the same id.
  String? _coreId;

  /// Reads lines and reports each as OSC 7501, as an agent does. It stays
  /// in front, so its status holds (a shell prompt clears it).
  static const agentScript =
      r'stty -echo; while IFS= read -r l; do printf "\033]7501;%s\007" "$l"; done';

  /// [state] as an OSC 7501 report for [agentScript], `msg` in base64 as
  /// the core wants it. It goes in as shell text: the script has no status
  /// until it reports.
  static String report(
    String state, {
    String? msg,
    String app = 'demo',
    String? kind,
  }) => [
    'state=$state',
    'app=$app',
    if (kind != null) 'kind=$kind',
    if (msg != null) 'msg=${base64.encode(utf8.encode(msg))}',
  ].join(':');

  /// Opens a client on the socket, as the app does over SSH.
  Future<HcClient> connect() => HcClient.connect(
    SocketHerdrChannel.dialer(socketPath),
    timeout: const Duration(seconds: 10),
  );

  static Future<bool> available() async {
    try {
      return (await Process.run('hc', ['--version'])).exitCode == 0;
    } on ProcessException {
      return false;
    }
  }

  static String get _runtimeDir =>
      Platform.environment['XDG_RUNTIME_DIR'] ??
      '/run/user/${(Process.runSync('id', ['-u']).stdout as String).trim()}';

  static String get _stateDir =>
      '${Platform.environment['XDG_STATE_HOME'] ?? '${Platform.environment['HOME']}/.local/state'}'
      '/herdr-core';

  Map<String, String> get _environment => {
    for (final MapEntry(:key, :value) in Platform.environment.entries)
      if (!key.startsWith('HC_')) key: value,
    ..._extra,
    'HC_SESSION': name,
    'HC_SOCKET': socketPath,
  };

  /// Starts a core in a session of its own. [program] stands in for `hc`;
  /// [environment] sets variables of the core and its terminals, such as
  /// a HOME of the test's own.
  static Future<HcTestSession> start({
    String program = 'hc',
    Map<String, String> environment = const {},
  }) async {
    final name = 'shellherd-test-$pid-${DateTime.now().microsecondsSinceEpoch}';
    final session = HcTestSession._(
      name,
      '$_runtimeDir/herdr-core/$name.sock',
      program,
      environment,
    );
    final r = await session._hc(['server', 'start', '--json']);
    final started = r.exitCode == 0 ? _coreIdIn(r.stdout as String) : null;
    final atSocket = await session._coreAtSocket();
    if (started == null || atSocket != started) {
      // Without the core at the socket confirmed as the one hc started, hc
      // may have reached another core: stop nothing.
      await session.stop();
      throw StateError(
        'hc server start failed (${r.exitCode}), or the core at '
        '${session.socketPath} (${atSocket ?? 'none'}) is not the one it '
        'started: ${r.stdout}${r.stderr}',
      );
    }
    session._coreId = started;
    return session;
  }

  /// The core id in the output of `hc server start --json`.
  static String? _coreIdIn(String output) {
    try {
      return _coreIdOf(jsonDecode(output));
    } on FormatException {
      return null;
    }
  }

  /// The core id in a server status.
  static String? _coreIdOf(Object? status) => switch (status) {
    {'core': {'id': final String id}} => id,
    _ => null,
  };

  /// The id of the core listening at [socketPath], or null when none
  /// answers there.
  Future<String?> _coreAtSocket() => _onSocket(_coreIdOfCore);

  /// Stops the core at [socketPath] if it has [coreId], over the
  /// connection that read its id.
  Future<void> _stopCore(String coreId) => _onSocket((client) async {
    if (await _coreIdOfCore(client) == coreId) {
      await client.request('server.stop');
    }
    return null;
  });

  static Future<String?> _coreIdOfCore(HcClient client) async =>
      _coreIdOf(await client.request('server.status'));

  /// [use] on a client of the core at [socketPath]; null when none answers.
  Future<String?> _onSocket(Future<String?> Function(HcClient) use) async {
    if (!File(socketPath).existsSync()) return null;
    HcClient? client;
    try {
      client = await connect();
      return await use(client);
    } on HerdrException {
      return null;
    } finally {
      await client?.close();
    }
  }

  Future<ProcessResult> _hc(List<String> args) => Process.run(
    _program,
    args,
    environment: _environment,
    includeParentEnvironment: false,
  );

  Future<void> stop() async {
    final coreId = _coreId;
    if (coreId != null) {
      await _stopCore(coreId);
      // The core removes its socket as it stops; until then it may still
      // run, so its id stays for another try.
      await until(
        () => !File(socketPath).existsSync(),
        'the test core at $socketPath stopped',
      );
      _coreId = null;
    }
    final state = Directory('$_stateDir/$name');
    if (name.startsWith('shellherd-test-') && state.existsSync()) {
      await state.delete(recursive: true);
    }
  }
}

/// Terminals and a layout in a test core, as the Herdr app keeps them: one
/// space "work" (s1) with one tab (b1).
extension HcTestLayout on HcClient {
  /// Starts [argv] in a terminal of space s1, tab [tab], with [labels]
  /// besides those, and returns its address.
  Future<String> run(
    List<String> argv, {
    String tab = 'b1',
    Map<String, String> labels = const {},
  }) async {
    final r = await request('terminal.run', {
      'argv': argv,
      'wait': false,
      'size': {'cols': 80, 'rows': 24},
      'labels': {'herdr.space': 's1', 'herdr.tab': tab, ...labels},
    });
    return r['address']! as String;
  }

  /// Lays [terminals] out side by side in tab b1.
  Future<void> writeLayout(
    List<String> terminals, {
    String tabName = '',
  }) async {
    final current = await request('doc.get', {'name': 'herdr-app'});
    await request('doc.set', {
      'name': 'herdr-app',
      'version': current['version'],
      'value': {
        'spaces': [
          {
            'id': 's1',
            'name': 'work',
            'folder': '/tmp',
            'tabs': [
              {
                'id': 'b1',
                'name': tabName,
                'root': {
                  'id': 'b1',
                  'type': 'row',
                  'children': [
                    for (final t in terminals)
                      {
                        'id': 'p$t',
                        'type': 'block',
                        'content': {'terminal': t},
                      },
                  ],
                },
              },
            ],
          },
        ],
      },
    });
  }
}
