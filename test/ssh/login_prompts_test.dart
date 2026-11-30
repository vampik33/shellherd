/// The pure helpers of SshConnector's logins: the keyboard-interactive
/// answer and the link of a Tailscale check.
library;

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/ssh/ssh_connector.dart';

void main() {
  group('answerPasswordPrompt', () {
    late int asked;

    /// Gives the password once, as the connector's own closure does.
    String? once() => asked++ == 0 ? 'pw' : null;

    setUp(() => asked = 0);

    SSHUserInfoRequest request(List<SSHUserInfoPrompt> prompts) =>
        SSHUserInfoRequest('', '', prompts);

    test('a round with no prompts gets an empty answer', () {
      expect(answerPasswordPrompt(request([]), once), isEmpty);
      expect(asked, 0, reason: 'the password is kept');
    });

    test('one hidden prompt gets the password, only once', () {
      final password = request([SSHUserInfoPrompt('Password: ', false)]);
      expect(answerPasswordPrompt(password, once), ['pw']);
      expect(answerPasswordPrompt(password, once), isNull);
    });

    test('a prompt that echoes gets nothing', () {
      final code = request([SSHUserInfoPrompt('Verification code: ', true)]);
      expect(answerPasswordPrompt(code, once), isNull);
      expect(asked, 0, reason: 'the password is kept');
    });

    test('more than one prompt gets nothing', () {
      final two = request([
        SSHUserInfoPrompt('Password: ', false),
        SSHUserInfoPrompt('Code: ', false),
      ]);
      expect(answerPasswordPrompt(two, once), isNull);
      expect(asked, 0, reason: 'the password is kept');
    });
  });

  group('tailscaleCheckUrl', () {
    test('finds the link of the Tailscale banner', () {
      expect(
        tailscaleCheckUrl(
          '# Tailscale SSH requires an additional check.\n'
          '# To authenticate, visit: https://login.tailscale.com/a/abc123\n',
        ),
        Uri.parse('https://login.tailscale.com/a/abc123'),
      );
    });

    test('ignores a banner with no https link', () {
      expect(tailscaleCheckUrl('Welcome to workbox'), isNull);
      expect(tailscaleCheckUrl('see http://example.com/x'), isNull);
      expect(tailscaleCheckUrl('https://'), isNull);
    });
  });
}
