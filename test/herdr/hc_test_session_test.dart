/// [HcTestSession] stops only the core it started, never one that `hc`
/// reaches by another session. Skipped when `hc` is missing.
@Tags(['hc'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';

import '../support/hc_test_session.dart';

Future<void> main() async {
  final skip = await HcTestSession.available() ? null : 'hc is not on PATH';

  Future<bool> answers(HcTestSession session) async {
    try {
      final client = await session.connect();
      await client.request('server.status');
      await client.close();
      return true;
    } on HerdrException {
      return false;
    }
  }

  /// An `hc` that runs [line] of shell first; its folder holds [line]'s
  /// files too.
  Future<String> hcWith(String Function(String dir) line) async {
    final dir = await Directory.systemTemp.createTemp('shellherd-hc-');
    addTearDown(() => dir.delete(recursive: true));
    final hc = (await Process.run('which', ['hc'])).stdout.toString().trim();
    final wrapper = File('${dir.path}/hc')
      ..writeAsStringSync('#!/bin/sh\n${line(dir.path)}\nexec $hc "\$@"\n');
    await Process.run('chmod', ['+x', wrapper.path]);
    return wrapper.path;
  }

  /// An `hc` that takes [command] to [other]'s core, whatever session it
  /// is given.
  Future<String> hcReaching(HcTestSession other, String command) => hcWith(
    (_) => 'case "\$*" in "$command"*) export HC_SESSION=${other.name};; esac',
  );

  test('stops the core it started', skip: skip, () async {
    final session = await HcTestSession.start();
    expect(await answers(session), isTrue);
    await session.stop();
    expect(await answers(session), isFalse);
  });

  test(
    'finds its core when the hc config puts sockets elsewhere',
    skip: skip,
    () async {
      late String elsewhere;
      // An hc with that config, as a user's own could be.
      final hc = await hcWith((dir) {
        elsewhere = '$dir/elsewhere.sock';
        File('$dir/herdr-core/config.toml')
          ..createSync(recursive: true)
          ..writeAsStringSync('socket = "$elsewhere"\n');
        return 'export XDG_CONFIG_HOME=$dir';
      });

      final session = await HcTestSession.start(program: hc);
      addTearDown(session.stop);
      expect(await answers(session), isTrue);
      await session.stop();
      expect(await answers(session), isFalse);
      expect(File(elsewhere).existsSync(), isFalse);
    },
  );

  test('stops nothing when hc started another core', skip: skip, () async {
    // A core of its own stands in for the user's.
    final other = await HcTestSession.start();
    addTearDown(other.stop);
    final hc = await hcReaching(other, 'server start');

    await expectLater(HcTestSession.start(program: hc), throwsStateError);
    expect(await answers(other), isTrue);
  });

  test('stops its own core when hc would stop another', skip: skip, () async {
    final other = await HcTestSession.start();
    addTearDown(other.stop);
    final hc = await hcReaching(other, 'server stop');
    final session = await HcTestSession.start(program: hc);
    addTearDown(session.stop);

    await session.stop();
    expect(await answers(session), isFalse);
    expect(await answers(other), isTrue);
  });
}
