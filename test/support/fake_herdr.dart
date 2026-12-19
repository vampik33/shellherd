import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:dartssh2/dartssh2.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';
import 'package:shellherd/herdr/herdr_connection.dart';
import 'package:shellherd/herdr/installed_agents.dart';
import 'package:shellherd/herdr/pane_stream.dart';
import 'package:shellherd/herdr/server_api.dart';
import 'package:shellherd/herdr/transcript/opencode_session.dart';
import 'package:shellherd/herdr/transcript/slash_commands.dart';
import 'package:shellherd/herdr/transcript/transcript_stream.dart';

import 'fake_channel.dart';

/// A herdr server in memory that answers each request by its method.
class FakeHerdr {
  FakeHerdr() {
    dialer.dialed.listen(_serve);
  }

  final dialer = FakeDialer();
  late final client = HerdrClient(
    dialer.call,
    timeout: const Duration(seconds: 2),
  );

  /// When set, the snapshot to serve instead of one built from [panes].
  Map<String, Object?>? snapshotJson;

  /// Pane ids of the next snapshots.
  var panes = ['w1:p1'];

  /// Methods in the order they arrived.
  final methods = <String>[];

  /// Open and finished subscriptions, oldest first.
  final subscriptions = <FakeChannel>[];

  /// The last pane set that a subscribe asked for.
  List<String> watched = const [];

  /// While set, snapshot replies wait for it.
  Completer<void>? holdSnapshots;

  /// While set, subscribe replies wait for it.
  Completer<void>? holdSubscribes;

  /// Error codes to answer the next requests of a method with.
  final errors = <String, List<String>>{};

  /// Methods whose reply stops in the middle of a line, as when the
  /// connection drops.
  final torn = <String>{};

  /// Methods whose channel fails with an error of the SSH library.
  final broken = <String>{};

  /// Changes whose reply has a result type no client knows, after the
  /// change was made.
  final strangeReplies = <String>{};

  /// What `pane.read` answers, by source; [paneText] for the others.
  final paneTexts = <String, String>{};
  var paneText = 'hello';

  /// When set, what a `pane.read` of a source other than `visible`
  /// answers in place of [paneText]: the last `lines` of these, at most
  /// [maxReadLines] of them, without the blank lines at their end, as
  /// herdr leaves them out.
  List<String>? paneLines;
  int? maxReadLines;

  /// When it gives an error code for the parameters of a `pane.read`,
  /// that read fails with it.
  String? Function(Map<String, Object?> params)? readError;

  /// While set, `pane.read` replies, errors too, wait for it.
  Completer<void>? holdReads;

  /// While set, replies to input wait for it.
  Completer<void>? holdInput;

  /// Parameters of each `pane.read`, and of each input request as
  /// `(method, params)`.
  final reads = <Map<String, Object?>>[];
  final inputs = <(String, Map<String, Object?>)>[];

  /// Each change of workspaces, tabs, panes and agents, as
  /// `(method, params)`.
  final changes = <(String, Map<String, Object?>)>[];

  /// The pane that the next `workspace.create` or `tab.create` makes.
  var newPane = 'w9:p1';

  /// While set, closes and agent starts wait for it before they answer.
  Completer<void>? holdChanges;

  /// The target of each `agent.get`.
  final agentGets = <Object?>[];

  /// The `agent` objects of the next `agent.get` replies, in order; then
  /// [launch].
  final launches = <Map<String, Object?>>[];

  /// Once [launches] is empty, `agent.get` fails with `agent_not_found`,
  /// as herdr 0.9.5 does once it has dropped the name.
  var launchGone = false;

  /// What `agent.get` answers once [launches] is empty: by default an agent
  /// that takes input.
  Map<String, Object?> launch = const {
    'agent_status': 'idle',
    'launch_pending': false,
    'interactive_ready': true,
  };

  int count(String method) => methods.where((m) => m == method).length;

  /// Pushes one event on the newest subscription.
  void push([String kind = 'pane_created']) => subscriptions.last.reply({
    'event': kind,
    'data': {'type': kind},
  });

  Future<void> _serve(FakeChannel c) async {
    final request = await c.request;
    final id = request['id'];
    final method = request['method']! as String;
    final params = request['params']! as Map<String, Object?>;
    methods.add(method);
    if (torn.contains(method)) {
      c.replyRaw(utf8.encode('{"id":"cut off by a dro'));
      c.end();
      return;
    }

    if (broken.contains(method)) {
      c.fail(SSHStateError('channel failed'));
      c.end();
      return;
    }

    final queued = errors[method];
    if (queued != null && queued.isNotEmpty) {
      final code = queued.removeAt(0);
      if (method == 'pane.read') await holdReads?.future;
      c.reply({
        'id': id,
        'error': {'code': code, 'message': 'fake'},
      });
      c.end();
      return;
    }
    switch (method) {
      case 'session.snapshot':
        final panesNow = [...panes];
        final n = count('session.snapshot');
        await holdSnapshots?.future;
        c.reply({
          'id': id,
          'result': {
            'type': 'session_snapshot',
            'snapshot': snapshotJson ?? _snapshot(n, panesNow),
          },
        });
        c.end();
      case 'pane.read':
        reads.add(params);
        final source = params['source']! as String;
        final lines = paneLines;
        var text = paneTexts[source] ?? paneText;
        if (lines != null && source != 'visible') {
          var n = params['lines'] as int? ?? lines.length;
          if (maxReadLines case final most? when most < n) n = most;
          final read = lines.sublist(lines.length - min(n, lines.length));
          while (read.isNotEmpty && read.last.trim().isEmpty) {
            read.removeLast();
          }
          text = read.join('\n');
        }
        await holdReads?.future;
        if (readError?.call(params) case final code?) {
          c.reply({
            'id': id,
            'error': {'code': code, 'message': 'fake'},
          });
          c.end();
          return;
        }
        c.reply({
          'id': id,
          'result': {
            'type': 'pane_read',
            'read': {
              'pane_id': params['pane_id'],
              'workspace_id': 'w1',
              'tab_id': 'w1:t1',
              'source': source,
              'format': params['format'],
              'text': text,
              'revision': 0,
              'truncated': false,
            },
          },
        });
        c.end();
      case 'pane.send_keys' || 'pane.send_input' || 'agent.prompt':
        inputs.add((method, params));
        await holdInput?.future;
        c.reply({
          'id': id,
          'result': {
            'type': method == 'agent.prompt' ? 'agent_prompted' : 'ok',
          },
        });
        c.end();
      case 'workspace.create' || 'tab.create':
        changes.add((method, params));
        c.reply({
          'id': id,
          'result': {
            'type': method == 'tab.create' ? 'tab_created' : 'workspace_created',
            'root_pane': {'pane_id': newPane},
          },
        });
        c.end();
      case 'workspace.close' || 'pane.close' || 'agent.start':
        changes.add((method, params));
        await holdChanges?.future;
        c.reply({
          'id': id,
          'result': {
            'type': strangeReplies.contains(method)
                ? 'something_new'
                : method == 'agent.start'
                ? 'agent_started'
                : 'ok',
          },
        });
        c.end();
      case 'agent.get':
        agentGets.add(params['target']);
        if (launches.isEmpty && launchGone) {
          c.reply({
            'id': id,
            'error': {'code': 'agent_not_found', 'message': 'fake'},
          });
          c.end();
          return;
        }
        c.reply({
          'id': id,
          'result': {
            'type': 'agent_info',
            'agent': launches.isEmpty ? launch : launches.removeAt(0),
          },
        });
        c.end();
      case 'events.subscribe':
        subscriptions.add(c);
        await holdSubscribes?.future;
        watched = [
          for (final s in params['subscriptions']! as List<Object?>)
            if ((s! as Map)['pane_id'] case final String pane) pane,
        ];
        c.reply({
          'id': id,
          'result': {'type': 'subscription_started'},
        });
    }
  }

  /// [HerdrSnapshot.workspaces] holds one workspace whose label is the
  /// number of this snapshot.
  static Map<String, Object?> _snapshot(int n, List<String> panes) => {
    'version': '0.9.5',
    'protocol': 22,
    'workspaces': [
      {
        'workspace_id': 'w1',
        'number': n,
        'label': '$n',
        'focused': true,
        'pane_count': panes.length,
        'tab_count': 1,
        'active_tab_id': 'w1:t1',
        'agent_status': 'idle',
      },
    ],
    'tabs': const <Object?>[],
    'panes': [
      for (final id in panes)
        {
          'pane_id': id,
          'workspace_id': 'w1',
          'tab_id': 'w1:t1',
          'focused': false,
          'agent_status': 'idle',
          'revision': 0,
        },
    ],
    'agents': const <Object?>[],
  };
}

/// One open link to a [FakeHerdr].
class FakeLink {
  FakeLink([
    Map<String, Object?>? snapshot,
    this.screens,
    this.transcripts,
    this.slashCommands,
    this.transcriptRanges,
    this.control,
    this.openCode,
  ]) {
    herdr.snapshotJson = snapshot;
  }

  final herdr = FakeHerdr();

  /// The screen streams of the link; null for a server without them.
  final ScreenOpener? screens;

  /// The transcript reads of the link; null for a server without them.
  final TranscriptOpener? transcripts;

  /// The slash command lookup of the link; null for none.
  final SlashCommandLookup? slashCommands;

  /// The transcript range reads of the link; null for none.
  final TranscriptRangeReader? transcriptRanges;

  /// Space and agent changes in place of herdr's own; null for those.
  final SessionControl? control;

  /// The OpenCode reads of the link; null for none.
  final OpenCodeReader? openCode;

  /// Which agents the PC can start; null where the link cannot tell. Set
  /// before the link opens.
  InstalledAgentsCheck? installedAgents;
  final done = Completer<void>();
  var closed = false;

  /// Closed as broken: its SSH connection is not to be used again.
  bool? closedBroken;

  late final OpenLink open = _withControl(
    OpenLink.herdr(
      herdr.client,
      screens: screens,
      transcripts: transcripts,
      transcriptRanges: transcriptRanges,
      slashCommands: slashCommands,
      openCode: openCode,
      installedAgents: installedAgents,
      done: done.future,
      close: ({broken = false}) {
        closed = true;
        closedBroken = broken;
        if (!done.isCompleted) done.complete();
      },
    ),
  );

  OpenLink _withControl(OpenLink link) => switch (control) {
    null => link,
    final control => OpenLink(
      api: link.api,
      control: control,
      cache: link.cache,
      done: link.done,
      close: link.close,
      screens: link.screens,
      transcripts: link.transcripts,
      transcriptRanges: link.transcriptRanges,
      transcriptTails: link.transcriptTails,
      slashCommands: link.slashCommands,
      openCode: link.openCode,
      installedAgents: link.installedAgents,
    ),
  };
}
