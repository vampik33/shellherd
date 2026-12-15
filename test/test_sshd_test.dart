/// The throwaway sshd of test/support itself.
@Tags(['sshd'])
library;

import 'package:flutter_test/flutter_test.dart';

import 'support/net_proxy.dart';
import 'support/test_sshd.dart';

void main() {
  test('a connect to a server that closes at once fails as a login, with '
      'nothing left unhandled', () async {
    final sshd = await TestSshd.start();
    addTearDown(sshd.stop);
    final proxy = await NetProxy.start(sshd.port);
    addTearDown(proxy.close);
    proxy.refuse = true;
    // The race between the server's EOF and a failed write of the key
    // exchange shows in a few connects of a hundred.
    for (var i = 0; i < 2000; i++) {
      await expectLater(
        sshd.connect(via: proxy.port),
        throwsA(isA<StateError>()),
      );
    }
  }, skip: TestSshd.binary == null ? 'no sshd' : false);
}
