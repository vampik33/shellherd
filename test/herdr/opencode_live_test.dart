/// Runs a real OpenCode against a stand-in model endpoint
/// (test/support/opencode_stub.dart), in a throwaway profile, and reads the
/// session it made with the chat's own command and parser. Skipped when
/// `opencode` is not on PATH.
/// Run alone with: flutter test --tags opencode
@Tags(['opencode'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/transcript/chat_items.dart';
import 'package:shellherd/herdr/transcript/opencode_session.dart';
import 'package:shellherd/herdr/transcript/slash_commands.dart';
import 'package:shellherd/herdr/transcript/transcript.dart';

import '../support/opencode_stub.dart';
import '../support/poll.dart';

void main() {
  final available =
      Process.runSync('sh', ['-c', 'command -v opencode']).exitCode == 0;

  late Directory profile;
  late OpenCodeStub stub;
  late Map<String, String> env;

  setUp(() async {
    profile = await Directory.systemTemp.createTemp('opencode profile');
    stub = await OpenCodeStub.start(
      tool: 'read',
      toolArgs: {'path': '${profile.path}/work/note.txt'},
    );
    // OpenCode's data, config, cache and state go under the XDG roots
    // (opencode v2.5.1 util/src/global-roots.ts): all of them throwaway.
    // Nothing else comes from this environment: OPENCODE_DB, OPENCODE_CONFIG
    // and the like would name the user's own.
    env = {
      'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
      'HOME': '${profile.path}/home',
      for (final root in ['DATA', 'CONFIG', 'CACHE', 'STATE'])
        'XDG_${root}_HOME': '${profile.path}/${root.toLowerCase()}',
      'OPENCODE_DISABLE_AUTOUPDATE': '1',
    };
    File('${profile.path}/config/opencode/opencode.jsonc')
      ..createSync(recursive: true)
      ..writeAsStringSync(stub.config);
    File('${profile.path}/work/note.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('spike file\n');
    Directory('${profile.path}/home').createSync();
  });
  tearDown(() async {
    await stub.close();
    await profile.delete(recursive: true);
  });

  /// Runs [args] of `opencode` in the work folder, with the profile.
  Future<ProcessResult> opencode(List<String> args) => Process.run(
    'opencode',
    args,
    workingDirectory: '${profile.path}/work',
    environment: env,
    includeParentEnvironment: false,
  );

  /// The output of [openCodeMessagesCommand] run by `sh`, with the profile.
  Future<List<int>> read(String session, {required int limit, String? cursor}) async {
    final r = await Process.run(
      'sh',
      ['-c', openCodeMessagesCommand(session, limit: limit, cursor: cursor)],
      environment: env,
      includeParentEnvironment: false,
      stdoutEncoding: null,
    );
    expect(r.exitCode, 0, reason: '${r.stderr}');
    return r.stdout as List<int>;
  }

  test(
    'a turn with a tool call reads as the chat shows it, page by page',
    skip: available ? false : 'opencode is not on PATH',
    () async {
      final run = await opencode(['run', '--standalone', 'read the note']);
      expect(run.exitCode, 0, reason: '${run.stdout}${run.stderr}');
      final list = await opencode(['session', 'list', '--standalone', '--format', 'json']);
      final [session] = (jsonDecode(list.stdout as String) as List).cast<Map<String, Object?>>();
      final id = session['id']! as String;
      expect(id, matches(openCodeSessionId));

      final page = openCodePageOf(await read(id, limit: 50));
      final transcript = Transcript(AgentKind.opencode);
      for (final m in page.messages.reversed) {
        transcript.addParsed(m.parsed);
      }
      final items = transcript.items;
      expect(items.first, const ChatPrompt('read the note'));
      final tool = items.whereType<ChatTool>().single;
      expect(tool.name, 'read');
      expect(tool.summary, '${profile.path}/work/note.txt');
      expect(tool.result?.isError, isFalse);
      expect(tool.result?.text, contains('spike file'));
      expect(items.last, const ChatReply(OpenCodeStub.afterTool));

      // One message a page, the newest first, back to the first.
      final ids = <String>[];
      String? cursor;
      do {
        final one = openCodePageOf(await read(id, limit: 1, cursor: cursor));
        if (one.messages.isEmpty) break;
        ids.add(one.messages.single.id);
        cursor = one.older;
      } while (cursor != null && ids.length < 20);
      expect(ids, [for (final m in page.messages) m.id]);
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'the menu lists its commands as its TUI does: its own, its plugins\', '
    'the user\'s and the project\'s; its server and MCP servers end after',
    skip: available ? false : 'opencode is not on PATH',
    () async {
      final config = '${profile.path}/config/opencode';
      final work = '${profile.path}/work';
      final mcpLog = '${profile.path}/mcp.log';
      File('$config/command/files.md')
        ..createSync(recursive: true)
        ..writeAsStringSync('---\ndescription: user cmd\n---\nList files\n');
      File('$work/.opencode/command/greet.md')
        ..createSync(recursive: true)
        ..writeAsStringSync('---\ndescription: project cmd\n---\nSay hi\n');
      // A stand-in MCP server with one prompt: it ends when its stdin
      // closes, as one does.
      final withMcp = (jsonDecode(stub.config) as Map<String, Object?>)
        ..['mcp'] = {
          'probe': {
            'type': 'local',
            'command': ['python3', '-I', '-c', _mcpServer, mcpLog],
          },
        };
      File('$config/opencode.jsonc').writeAsStringSync(jsonEncode(withMcp));
      final r = await Process.run(
        'sh',
        ['-c', openCodeCommandsCommand(work)],
        environment: env,
        includeParentEnvironment: false,
      );
      expect(r.exitCode, 0, reason: '${r.stderr}');
      final found = parseOpenCodeCommands(r.stdout as String);
      final names = [for (final c in found) c.name];
      expect(
        names,
        containsAll(['init', 'review', 'files', 'greet', 'probe:hello']),
      );
      expect(
        found.firstWhere((c) => c.name == 'greet').description,
        'project cmd',
      );
      expect(
        [
          for (final f in profile.listSync(recursive: true))
            if (f.path.contains('.db')) f.path,
        ],
        isEmpty,
        reason: "its server has no database of the profile's: it runs none "
            'of its automations',
      );
      List<String> mcp() =>
          File(mcpLog).existsSync() ? File(mcpLog).readAsLinesSync() : [];
      await eventually(
        () async => mcp().contains('started'),
        'OpenCode to start the MCP server',
      );
      await eventually(
        () async =>
            mcp().where((l) => l == 'ended').length ==
            mcp().where((l) => l == 'started').length,
        'the MCP servers to end',
        within: const Duration(seconds: 10),
      );
      await eventually(
        () async => !_running(profile.path),
        'no process of the profile left',
        within: const Duration(seconds: 10),
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'a session it does not have fails with what OpenCode said',
    skip: available ? false : 'opencode is not on PATH',
    () async {
      expect(
        () async => openCodePageOf(await read('ses_none', limit: 5)),
        throwsA(isA<OpenCodeReadFailed>()),
      );
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );
}

/// A stdio MCP server with the prompt `hello`, which logs `started` and
/// `ended` to the file its first argument names.
const _mcpServer = '''
import json, sys
log = open(sys.argv[1], "a", buffering=1)
log.write("started\\n")
for line in sys.stdin:
    try:
        m = json.loads(line)
    except ValueError:
        continue
    if "id" not in m:
        continue
    method = m.get("method")
    if method == "initialize":
        r = {"protocolVersion": m["params"]["protocolVersion"],
             "capabilities": {"prompts": {}, "tools": {}},
             "serverInfo": {"name": "probe", "version": "1"}}
    elif method == "prompts/list":
        r = {"prompts": [{"name": "hello", "description": "Say hello"}]}
    elif method == "tools/list":
        r = {"tools": []}
    else:
        print(json.dumps({"jsonrpc": "2.0", "id": m["id"],
                          "error": {"code": -32601, "message": method}}), flush=True)
        continue
    print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": r}), flush=True)
log.write("ended\\n")
''';

/// Whether a process of this user runs with [marker] in its environment,
/// as one started with the throwaway profile does.
bool _running(String marker) {
  for (final dir in Directory('/proc').listSync()) {
    if (int.tryParse(dir.uri.pathSegments.where((s) => s.isNotEmpty).last) ==
        null) {
      continue;
    }
    try {
      final environ = File('${dir.path}/environ').readAsStringSync();
      if (environ.contains(marker)) return true;
    } on FileSystemException {
      // Another user's, or gone.
    }
  }
  return false;
}
