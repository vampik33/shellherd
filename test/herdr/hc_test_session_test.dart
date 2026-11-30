/// [HcTestSession] stops only the core it started, never one that `hc`
/// reaches by another session. Skipped when `hc` is missing.
@Tags(['hc'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';

import '../support/hc_test_session.dart';
import '../support/poll.dart';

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

  test('stops the core it started', skip: skip, () async {
    final session = await HcTestSession.start();
    expect(await answers(session), isTrue);
    await session.stop();
    await eventually(() async => !await answers(session), 'the core stopped');
  });

  /// An `hc` that takes [command] to [other]'s core, whatever session it
  /// is given.
  Future<String> hcReaching(HcTestSession other, String command) async {
    final dir = await Directory.systemTemp.createTemp('shellherd-hc-');
    addTearDown(() => dir.delete(recursive: true));
    final hc = (await Process.run('which', ['hc'])).stdout.toString().trim();
    final wrongHc = File('${dir.path}/hc')
      ..writeAsStringSync(
        '#!/bin/sh\n'
        'case "\$*" in "$command"*) export HC_SESSION=${other.name};; esac\n'
        'exec $hc "\$@"\n',
      );
    await Process.run('chmod', ['+x', wrongHc.path]);
    return wrongHc.path;
  }

  test(
    'finds its core when the hc config puts sockets elsewhere',
    skip: skip,
    () async {
      final dir = await Directory.systemTemp.createTemp('shellherd-hc-');
      addTearDown(() => dir.delete(recursive: true));
      File('${dir.path}/herdr-core/config.toml')
        ..createSync(recursive: true)
        ..writeAsStringSync('socket = "${dir.path}/elsewhere.sock"\n');
      final hc = (await Process.run('which', ['hc'])).stdout.toString().trim();
      // An hc with that config, as a user's own could be.
      final configuredHc = File('${dir.path}/hc')
        ..writeAsStringSync(
          '#!/bin/sh\nXDG_CONFIG_HOME=${dir.path} exec $hc "\$@"\n',
        );
      await Process.run('chmod', ['+x', configuredHc.path]);

      final session = await HcTestSession.start(program: configuredHc.path);
      addTearDown(session.stop);
      expect(await answers(session), isTrue);
      await session.stop();
      expect(await answers(session), isFalse);
      expect(File('${dir.path}/elsewhere.sock').existsSync(), isFalse);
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
    await eventually(() async => !await answers(session), 'the core stopped');
    expect(await answers(other), isTrue);
  });
}
