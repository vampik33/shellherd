/// [HcTestSession] stops only the core it started, never one that `hc`
/// reached by another session. Skipped when `hc` is missing.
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

  test('stops nothing when hc reached another core', skip: skip, () async {
    // A core of its own stands in for the user's.
    final other = await HcTestSession.start();
    addTearDown(other.stop);
    final dir = await Directory.systemTemp.createTemp('shellherd-hc-');
    addTearDown(() => dir.delete(recursive: true));
    final hc = (await Process.run('which', ['hc'])).stdout.toString().trim();
    // An hc that ignores the session it is given.
    final wrongHc = File('${dir.path}/hc')
      ..writeAsStringSync(
        '#!/bin/sh\nHC_SESSION=${other.name} exec $hc "\$@"\n',
      );
    await Process.run('chmod', ['+x', wrongHc.path]);

    await expectLater(
      HcTestSession.start(program: wrongHc.path),
      throwsStateError,
    );
    expect(await answers(other), isTrue);
  });
}
