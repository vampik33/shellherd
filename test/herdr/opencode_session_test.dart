import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/agent_kind.dart';
import 'package:shellherd/herdr/api/models.dart';
import 'package:shellherd/herdr/earlier_load.dart';
import 'package:shellherd/herdr/transcript/chat_items.dart';
import 'package:shellherd/herdr/transcript/opencode_session.dart';

import '../support/fake_opencode.dart';
import '../support/poll.dart';

const _session = 'ses_d77d410e9ffevESYx6uBN9QTaG';

/// [body] as [openCodeMessagesCommand] prints it, after [noise].
List<int> reply(
  String body, {
  int code = 0,
  bool gzipped = false,
  String noise = '',
  int? size,
}) {
  final bytes = utf8.encode(body);
  return [
    ...utf8.encode(
      '$noise$openCodeMarker$code ${size ?? bytes.length} '
      '${gzipped ? 'gzip' : 'plain'}\n',
    ),
    ...(gzipped ? gzip.encode(bytes) : bytes),
  ];
}

void main() {
  final fixture = File(
    'test/herdr/fixtures/opencode_messages.json',
  ).readAsStringSync();

  group('openCodeMessagesCommand', () {
    test('takes only an OpenCode session id, a limit and a page cursor', () {
      for (final bad in ['', 'abc', "ses_x'y", r'ses_$(id)', 'ses_a b', 'ses_${"a" * 70}']) {
        expect(
          () => openCodeMessagesCommand(bad, limit: 5),
          throwsArgumentError,
          reason: bad,
        );
      }
      for (final limit in [0, -1, 501]) {
        expect(
          () => openCodeMessagesCommand(_session, limit: limit),
          throwsArgumentError,
        );
      }
      for (final cursor in ['', "a'b", 'a b', r'a$b']) {
        expect(
          () => openCodeMessagesCommand(_session, limit: 5, cursor: cursor),
          throwsArgumentError,
        );
      }
    });

    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('opencode cmd'));
    tearDown(() => dir.deleteSync(recursive: true));

    String? find(String program) {
      final r = Process.runSync('sh', ['-c', 'command -v $program']);
      return r.exitCode == 0 ? (r.stdout as String).trim() : null;
    }

    /// The path of [tool], which the host must have: says what the lookup
    /// gave when it fails.
    String need(String tool) {
      final r = Process.runSync('sh', ['-c', 'command -v $tool']);
      if (r.exitCode != 0) {
        throw StateError(
          'command -v $tool: exit ${r.exitCode}, '
          'stdout [${r.stdout}], stderr [${r.stderr}]',
        );
      }
      return (r.stdout as String).trim();
    }

    /// A PATH directory with [shell] as `sh`, the tools the command uses,
    /// gzip with [withGzip], and a stand-in `opencode` with [opencode]
    /// that logs its args, its folder and its update switch, prints
    /// [fixture] and exits [exit]; the stand-in goes in
    /// `~/.opencode/bin` instead with [inHome].
    String bin(
      String shell, {
      bool withGzip = true,
      bool opencode = true,
      bool inHome = false,
      int exit = 0,
      String? say,
      int? big,
    }) {
      final bin = Directory('${dir.path}/bin')..createSync();
      for (final tool in ['head', 'wc', 'tr', 'mktemp', 'rm', 'cat', if (withGzip) 'gzip']) {
        Link('${bin.path}/$tool').createSync(need(tool));
      }
      Link('${bin.path}/sh').createSync(shell);
      if (opencode) {
        final at = inHome
            ? (Directory('${dir.path}/fakehome/.opencode/bin')..createSync(recursive: true)).path
            : bin.path;
        File('$at/opencode').writeAsStringSync(
            '#!/bin/sh\n'
            'printf "%s\\n" "\$@" "\$(pwd)" "\$OPENCODE_DISABLE_AUTOUPDATE" > "${dir.path}/args"\n'
            '${big != null ? '${need('head')} -c $big /dev/zero' : say != null ? 'echo "$say"; exit $exit' : '/bin/cat "${dir.path}/page"; exit $exit'}\n',
          );
        Process.runSync('chmod', ['+x', '$at/opencode']);
      }
      File('${dir.path}/page').writeAsStringSync(fixture);
      Directory('${dir.path}/fakehome').createSync(recursive: true);
      Directory('${dir.path}/tmp').createSync();
      return bin.path;
    }

    String header(List<int> out) =>
        utf8.decode(out.sublist(0, out.indexOf(0x0a)));

    Future<List<int>> run(String path, String command) async {
      final r = await Process.run(
        '/bin/sh',
        ['-c', command],
        environment: {
          'PATH': path,
          'HOME': '${dir.path}/fakehome',
          'TMPDIR': '${dir.path}/tmp',
        },
        includeParentEnvironment: false,
        stdoutEncoding: null,
      );
      expect(r.exitCode, 0, reason: '${r.stderr}');
      return r.stdout as List<int>;
    }

    final shells = {
      for (final s in ['sh', 'dash', 'bash', 'zsh']) ?find(s),
      ?find('busybox'),
    };
    for (final shell in shells) {
      final name = shell.split('/').last;
      test('under $name it reads the page, gzipped, in the temporary '
          'folder, without the update check', () async {
        // busybox runs as sh by the name it is called by.
        final path = bin(shell);
        final out = await run(
          path,
          openCodeMessagesCommand(_session, limit: 5, cursor: 'c-2_x='),
        );
        final page = openCodePageOf(out);
        expect(page.messages.map((m) => m.id), hasLength(4));
        expect(header(out), endsWith(' gzip'));
        expect(File('${dir.path}/args').readAsLinesSync(), [
          'api',
          '--standalone',
          'GET',
          '/api/session/$_session/message?limit=5&cursor=c-2_x=',
          File('${dir.path}/tmp').resolveSymbolicLinksSync(),
          '1',
        ]);
        expect(Directory('${dir.path}/tmp').listSync(), isEmpty,
            reason: 'its temporary file is gone');
      });

      test('under $name without gzip it reads the page plain', () async {
        final out = await run(
          bin(shell, withGzip: false),
          openCodeMessagesCommand(_session, limit: 5),
        );
        // busybox has gzip of its own.
        expect(header(out), endsWith(name == 'busybox' ? ' gzip' : ' plain'));
        expect(openCodePageOf(out).messages, hasLength(4));
      });

      test('under $name it finds opencode in ~/.opencode/bin', () async {
        final out = await run(
          bin(shell, inHome: true),
          openCodeMessagesCommand(_session, limit: 5),
        );
        expect(openCodePageOf(out).messages, hasLength(4));
      });

      test('under $name without opencode it says so', () async {
        final out = await run(
          bin(shell, opencode: false),
          openCodeMessagesCommand(_session, limit: 5),
        );
        expect(
          () => openCodePageOf(out),
          throwsA(
            isA<OpenCodeReadFailed>().having(
              (e) => e.message,
              'message',
              contains('not on the PATH'),
            ),
          ),
        );
      });

      test('under $name a reply over the cap stops one byte over it, and '
          'reads as too large', () async {
        final out = await run(
          bin(shell, big: maxOpenCodePage + 4096),
          openCodeMessagesCommand(_session, limit: 5),
        );
        expect(header(out).split(' ')[2], '${maxOpenCodePage + 1}');
        expect(
          () => openCodePageOf(out),
          throwsA(isA<OpenCodeReadFailed>().having((e) => e.tooLarge, 'tooLarge', isTrue)),
        );
        expect(Directory('${dir.path}/tmp').listSync(), isEmpty,
            reason: 'its temporary files are gone');
      });

      test('under $name a failure of opencode says what it said', () async {
        final out = await run(
          bin(shell, exit: 1, say: 'Session not found'),
          openCodeMessagesCommand(_session, limit: 5),
        );
        expect(
          () => openCodePageOf(out),
          throwsA(
            isA<OpenCodeReadFailed>().having(
              (e) => e.message,
              'message',
              'Session not found',
            ),
          ),
        );
      });
    }
  });

  group('openCodePageOf', () {
    test('reads a page after what the shell printed, plain or gzipped', () {
      for (final gzipped in [false, true]) {
        final page = openCodePageOf(
          reply(fixture, gzipped: gzipped, noise: 'welcome\nback\n'),
        );
        expect(page.messages.map((m) => m.id).first, 'msg_2882c1012001B61gnjyh7jd019');
        expect(page.messages, hasLength(4));
        expect(page.older, startsWith('eyJ'));
      }
    });

    test('fails without a reply, too large, or with no page', () {
      void fails(List<int> out, Object message, {bool tooLarge = false}) =>
          expect(
            () => openCodePageOf(out),
            throwsA(
              isA<OpenCodeReadFailed>()
                  .having((e) => e.message, 'message', message)
                  .having((e) => e.tooLarge, 'tooLarge', tooLarge),
            ),
          );
      fails(utf8.encode('nothing\n'), 'no reply from the read');
      fails(utf8.encode('${openCodeMarker}x 1 plain\n'), 'no reply from the read');
      fails(utf8.encode('${openCodeMarker}0 1 zip\n'), 'no reply from the read');
      fails(
        reply(fixture, size: maxOpenCodePage + 1),
        'the page is too large',
        tooLarge: true,
      );
      fails(reply('<html>'), 'OpenCode did not reply with messages');
      fails(reply('{"data": 3}'), 'OpenCode did not reply with messages');
      fails(
        [...utf8.encode('${openCodeMarker}0 3 gzip\n'), 1, 2, 3],
        startsWith('the reply does not read'),
      );
      fails(reply('', code: 2), 'opencode exited 2');
      // The cut ends OpenCode with a broken pipe.
      fails(
        reply('x', code: 141, size: maxOpenCodePage + 1),
        'the page is too large',
        tooLarge: true,
      );
    });

    test('drops a message that does not encode, keeps the others, and '
        'counts all it was sent', () {
      final page = openCodePageOf(
        reply(
          '{"data": [{"id": "msg_2", "type": "user", "text": "kept"}, '
          '{"id": "msg_1", "type": "user", "text": "x", "n": 1e999}, '
          '{"type": "user", "text": "no id"}], "cursor": {"next": "c0"}}',
        ),
      );
      expect(page.messages.map((m) => m.id), ['msg_2']);
      expect(page.sent, 3);
      expect(page.older, 'c0');
    });

    test('drops a message without an id, and a cursor it cannot use', () {
      final page = openCodePageOf(
        reply(
          jsonEncode({
            'data': [
              {'type': 'user', 'text': 'no id'},
              {'id': 'msg_1', 'type': 'user', 'text': 'kept'},
              'junk',
            ],
            'cursor': {'next': "it's"},
          }),
        ),
      );
      expect(page.messages.map((m) => m.id), ['msg_1']);
      expect(page.older, isNull);
    });
  });

  group('openCodeSessionIn', () {
    test('the session a record names, else the one known', () {
      expect(openCodeSessionIn([], null), isNull);
      expect(openCodeSessionIn([], 'ses_a'), 'ses_a');
      expect(openCodeSessionIn(['', 'x', 'ses_b'], 'ses_a'), 'ses_b');
      expect(openCodeSessionIn(['ses_b', 'ses_a'], 'ses_a'), 'ses_a');
      expect(openCodeSessionIn(['ses_c', 'ses_b'], null), 'ses_b',
          reason: 'the newest sorts first');
      expect(openCodeSessionIn(["ses_'x"], null), isNull);
    });
  });

  group('OpenCodeStream', () {
    late FakeOpenCode server;
    late ValueNotifier<int> changes;
    late OpenCodeReader? reader;
    late TranscriptSession? session;
    late AgentStatus status;
    late OpenCodeStream stream;

    setUp(() {
      server = FakeOpenCode();
      for (var i = 0; i < 5; i++) {
        server.add('m$i', type: i.isEven ? 'user' : 'assistant');
      }
      changes = ValueNotifier(0);
      reader = server.read;
      session = (kind: AgentKind.opencode, id: _session);
      status = AgentStatus.idle;
      stream = OpenCodeStream(
        () => reader,
        () => session,
        () => status,
        changes: changes,
        pollEvery: const Duration(milliseconds: 20),
        retryDelay: const Duration(milliseconds: 10),
        maxRetryDelay: const Duration(milliseconds: 40),
        pageSize: 3,
      );
    });
    tearDown(() {
      stream.dispose();
      changes.dispose();
    });

    void changed() => changes.value++;
    List<String> texts() => [
      for (final item in stream.view.value.items ?? const <ChatItem>[])
        switch (item) {
          ChatPrompt(:final text) || ChatReply(:final text) => text,
          _ => '$item',
        },
    ];
    Future<void> quiet() => Future<void>.delayed(const Duration(milliseconds: 80));

    test('reads the newest page once running, and nothing before', () async {
      await quiet();
      expect(server.calls, isEmpty);
      stream.running = true;
      await until(() => texts().isNotEmpty, 'the first page');
      expect(texts(), ['m2', 'm3', 'm4']);
      expect(stream.view.value.startsCut, isTrue);
      expect(stream.live.value, isTrue);
      await quiet();
      expect(server.calls, hasLength(1), reason: 'idle: no polls');
    });

    test('polls while working, replaces what changed, reads once more '
        'when it stops, then rests', () async {
      stream.running = true;
      await until(() => texts().isNotEmpty, 'the first page');
      status = AgentStatus.working;
      changed();
      server.add('m5', type: 'assistant');
      await until(() => texts().last == 'm5', 'the new reply');
      final keys = stream.view.value.keys;
      (server.messages.last['content']! as List)[0] = {'type': 'text', 'text': 'm5 more'};
      await until(() => texts().last == 'm5 more', 'the reply changed');
      expect(stream.view.value.keys, keys, reason: 'keys stay');
      status = AgentStatus.idle;
      server.add('m6');
      changed();
      await until(() => texts().last == 'm6', 'the read after the turn');
      final calls = server.calls.length;
      await quiet();
      expect(server.calls, hasLength(calls), reason: 'it rests');
    });

    test('blocked polls too', () async {
      status = AgentStatus.blocked;
      stream.running = true;
      await until(() => server.calls.length >= 3, 'polls');
    });

    test('a page that shares nothing with what was read starts over', () async {
      stream.running = true;
      await until(() => texts().isNotEmpty, 'the first page');
      for (var i = 5; i < 10; i++) {
        server.add('m$i');
      }
      status = AgentStatus.working;
      changed();
      await until(() => texts().last == 'm9', 'the newest');
      expect(texts(), ['m7', 'm8', 'm9']);
      expect(stream.view.value.startsCut, isTrue);
    });

    test('a message that went (undo) starts over', () async {
      stream.running = true;
      await until(() => texts().isNotEmpty, 'the first page');
      server.messages.removeLast();
      status = AgentStatus.working;
      changed();
      await until(() => texts().last == 'm3', 'm4 gone');
      expect(texts(), ['m1', 'm2', 'm3']);
    });

    test('an empty refresh clears chat history and the cursor', () async {
      stream.running = true;
      await until(() => stream.live.value, 'the first page');
      expect(texts(), ['m2', 'm3', 'm4']);
      expect(stream.view.value.startsCut, isTrue);

      stream.running = false;
      server.messages.clear();
      stream.running = true;
      await until(() => stream.live.value, 'the refreshed page');
      expect(texts(), isEmpty);
      expect(stream.view.value.startsCut, isFalse);
      expect(stream.view.value.earlier, EarlierLoad.none);
    });

    test('a refresh with only unreadable records keeps the chat', () async {
      stream.running = true;
      await until(() => stream.live.value, 'the first page');
      stream.running = false;
      for (final message in server.messages) {
        message.remove('id');
      }
      stream.running = true;
      await until(() => stream.live.value, 'the refreshed page');
      expect(texts(), ['m2', 'm3', 'm4']);
      expect(stream.view.value.startsCut, isTrue);
    });

    test('earlier pages go in front, the keys of those shown stay, until '
        'the start', () async {
      server.add('m5');
      server.add('m6');
      stream.running = true;
      await until(() => texts().isNotEmpty, 'the first page');
      final keys = stream.view.value.keys!;
      await stream.loadEarlier();
      expect(texts(), ['m1', 'm2', 'm3', 'm4', 'm5', 'm6']);
      expect(stream.view.value.keys!.skip(3), keys);
      expect(stream.view.value.earlier, EarlierLoad.idle);
      await stream.loadEarlier();
      expect(texts(), ['m0', 'm1', 'm2', 'm3', 'm4', 'm5', 'm6']);
      expect(stream.view.value.startsCut, isFalse);
      expect(stream.view.value.earlier, EarlierLoad.none);
      final calls = server.calls.length;
      await stream.loadEarlier();
      expect(server.calls, hasLength(calls), reason: 'nothing more to load');
    });

    test('a failed earlier load says so and can be tried again', () async {
      stream.running = true;
      await until(() => texts().isNotEmpty, 'the first page');
      server.failWith = const OpenCodeReadFailed('gone');
      await stream.loadEarlier();
      expect(stream.view.value.earlier, EarlierLoad.failed);
      expect(texts(), ['m2', 'm3', 'm4']);
      server.failWith = null;
      await stream.loadEarlier();
      expect(texts().first, 'm0');
    });

    test('a first read that fails makes it unavailable, and tries again '
        'while the chat is not running', () async {
      server.failWith = const OpenCodeReadFailed('opencode is not on the PATH');
      stream.running = true;
      await until(() => stream.unavailable.value, 'unavailable');
      expect(stream.whyUnavailable, 'opencode is not on the PATH');
      expect(stream.canRead, isFalse);
      // As the pane screen does while it is unavailable.
      stream.running = false;
      server.failWith = null;
      await until(() => !stream.unavailable.value, 'healed');
      expect(texts(), ['m2', 'm3', 'm4']);
    });

    test('a later read that fails keeps the chat and reads again', () async {
      stream.running = true;
      await until(() => texts().isNotEmpty, 'the first page');
      server.failWith = const OpenCodeReadFailed('link');
      status = AgentStatus.working;
      changed();
      await until(() => !stream.live.value, 'not current');
      expect(texts(), ['m2', 'm3', 'm4']);
      expect(stream.unavailable.value, isFalse);
      server.failWith = null;
      server.add('m5');
      await until(() => texts().last == 'm5' && stream.live.value, 'current');
    });

    test('a session id the command cannot take fails until it changes', () async {
      session = (kind: AgentKind.opencode, id: "ses_x'y");
      changed();
      // As the SSH reader does: its command refuses the id.
      reader = (s, {required limit, cursor}) async {
        openCodeMessagesCommand(s, limit: limit, cursor: cursor);
        return server.read(s, limit: limit, cursor: cursor);
      };
      changed();
      stream.running = true;
      await until(() => stream.unavailable.value, 'unavailable');
      await quiet();
      expect(server.calls, isEmpty);
      expect(stream.unavailable.value, isTrue, reason: 'no try heals it');
      session = (kind: AgentKind.opencode, id: _session);
      changed();
      expect(stream.unavailable.value, isFalse);
      // As the pane screen does once it is available again.
      stream.running = false;
      stream.running = true;
      await until(() => texts().isNotEmpty, 'the chat');
    });

    test('once the agent stops, the chat is not current until the read '
        'after it is in', () async {
      status = AgentStatus.working;
      changed();
      stream.running = true;
      await until(() => texts().isNotEmpty && stream.live.value, 'current');
      server.hold = Completer();
      status = AgentStatus.done;
      changed();
      expect(stream.live.value, isFalse);
      server.add('m5', type: 'assistant');
      server.hold!.complete();
      server.hold = null;
      await until(() => stream.live.value, 'current again');
      expect(texts().last, 'm5');
    });

    test('a page too large asks for fewer messages', () async {
      server.failWith = const OpenCodeReadFailed('big', tooLarge: true);
      stream.running = true;
      await until(() => server.calls.any((c) => c.limit == 1), 'a smaller page');
      expect(server.calls.map((c) => c.limit).take(2), [3, 1]);
    });

    test('a read that comes back after the session changed is dropped, '
        'and the old chat goes', () async {
      stream.running = true;
      await until(() => texts().isNotEmpty, 'the first page');
      server.hold = Completer();
      status = AgentStatus.working;
      changed();
      await until(() => server.calls.length == 2, 'a poll on its way');
      session = (kind: AgentKind.opencode, id: 'ses_other');
      changed();
      expect(stream.view.value.items, isNull, reason: 'the old chat goes');
      server.messages.add({'id': 'msg_9999', 'type': 'user', 'text': 'late'});
      server.hold!.complete();
      server.hold = null;
      await until(
        () => server.calls.any((c) => c.session == 'ses_other'),
        'a read of the new session',
      );
      await until(() => texts().isNotEmpty, 'the new chat');
      expect(server.calls.last.session, 'ses_other');
    });

    test('a new link reads again', () async {
      stream.running = true;
      await until(() => texts().isNotEmpty, 'the first page');
      final other = FakeOpenCode()..messages.addAll(server.messages);
      other.add('m5');
      reader = other.read;
      changed();
      await until(() => texts().last == 'm5', 'the read over the new link');
    });

    test('a message read before that no longer reads stays as it was, '
        'with the pages loaded before it', () async {
      server.add('m5');
      stream.running = true;
      await until(() => texts().isNotEmpty, 'the first page');
      await stream.loadEarlier();
      expect(texts(), ['m0', 'm1', 'm2', 'm3', 'm4', 'm5']);
      server.messages[5].remove('id');
      server.add('m6');
      status = AgentStatus.working;
      changed();
      await until(() => texts().last == 'm6', 'the new message');
      expect(texts(), ['m0', 'm1', 'm2', 'm3', 'm4', 'm5', 'm6']);
    });

    test('more messages gone than left out starts over', () async {
      server.add('m5');
      stream.running = true;
      await until(() => texts().isNotEmpty, 'the first page');
      await stream.loadEarlier();
      server.add('m6');
      server.messages[5].remove('id');
      server.messages.removeAt(4);
      status = AgentStatus.working;
      changed();
      await until(() => texts().last == 'm6', 'the new message');
      expect(texts(), ['m3', 'm6']);
    });

    test('a full page with a message left out keeps the cursor', () async {
      server.messages.insert(3, {'type': 'user', 'text': 'no id'});
      stream.running = true;
      await until(() => texts().isNotEmpty, 'the first page');
      expect(texts(), ['m3', 'm4']);
      expect(stream.view.value.startsCut, isTrue);
      await stream.loadEarlier();
      expect(texts(), ['m0', 'm1', 'm2', 'm3', 'm4']);
    });

    test('a new link while an earlier page loads: it is dropped, and the '
        'next one loads', () async {
      stream.running = true;
      await until(() => texts().isNotEmpty, 'the first page');
      server.hold = Completer();
      final loading = stream.loadEarlier();
      expect(stream.view.value.earlier, EarlierLoad.loading);
      final other = FakeOpenCode()..messages.addAll(server.messages);
      reader = other.read;
      changed();
      await until(() => other.calls.isNotEmpty, 'a read over the new link');
      await until(() => stream.live.value, 'current');
      expect(stream.view.value.earlier, EarlierLoad.idle);
      server.hold!.complete();
      await loading;
      expect(texts(), ['m2', 'm3', 'm4'], reason: 'the old link\'s page is dropped');
      await stream.loadEarlier();
      expect(texts().first, 'm0');
    });

    test('a read on its way when the agent stops does not make the chat '
        'current: only one started after it does', () async {
      status = AgentStatus.working;
      changed();
      stream.running = true;
      await until(() => texts().isNotEmpty && stream.live.value, 'current');
      final before = server.hold = Completer();
      final calls = server.calls.length;
      await until(() => server.calls.length > calls, 'a poll on its way');
      final after = server.hold = Completer();
      status = AgentStatus.done;
      changed();
      expect(stream.live.value, isFalse);
      await until(() => server.calls.length > calls + 1, 'the read after it stopped');
      before.complete();
      await quiet();
      expect(stream.live.value, isFalse, reason: 'the poll is dropped');
      server.add('m5', type: 'assistant');
      server.hold = null;
      after.complete();
      await until(() => stream.live.value, 'current again');
      expect(texts().last, 'm5');
    });

    test('a read on its way when the chat leaves the screen is dropped: '
        'its failure does not count', () async {
      final first = server.hold = Completer();
      stream.running = true;
      await until(() => server.calls.isNotEmpty, 'the first read');
      // As the pane screen does when the app goes to the background.
      stream.running = false;
      server.hold = null;
      server.failWith = const OpenCodeReadFailed('timed out');
      first.complete();
      await quiet();
      expect(stream.unavailable.value, isFalse);
      server.failWith = null;
      stream.running = true;
      await until(() => texts().isNotEmpty, 'the chat');
      expect(stream.unavailable.value, isFalse);
    });

    test('nothing reads without a link or a session', () async {
      reader = null;
      stream.running = true;
      await quiet();
      expect(stream.canRead, isFalse);
      reader = server.read;
      session = null;
      changed();
      await quiet();
      expect(server.calls, isEmpty);
    });
  });
}
