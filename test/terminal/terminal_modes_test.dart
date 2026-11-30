/// resetTerminalModes on a terminal that a program of an earlier session
/// left in other modes.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/terminal/ssh_shell_session.dart';
import 'package:xterm/xterm.dart';

void main() {
  group('resetTerminalModes', () {
    // "q" and "x" are a horizontal and a vertical line in the DEC line
    // drawing set.
    for (final (what, before, after) in [
      ('line drawing in G0', '\x1b(0', ''),
      ('line drawing in G1, shifted out', '\x1b)0\x0e', ''),
      ('line drawing in G1, which a program shifts to later', '\x1b)0', '\x0e'),
    ]) {
      test('puts back ASCII after $what', () {
        final t = Terminal()..resize(20, 5);
        t.write('${before}q${after}q\r\n');
        expect(t.buffer.getText(), contains('─'), reason: 'line drawing is on');
        resetTerminalModes(t);
        t.write('${after}qx');
        expect(t.buffer.getText(), contains('qx'));
      });
    }

    test('puts back ASCII in the alternate screen too', () {
      final t = Terminal()..resize(20, 5);
      t.write('\x1b[?1049h\x1b(0q');
      expect(t.buffer.getText(), contains('─'), reason: 'line drawing is on');
      resetTerminalModes(t);
      expect(t.isUsingAltBuffer, isFalse);
      t.write('\x1b[?1049hqx');
      expect(t.buffer.getText(), contains('qx'));
    });

    test(
      'a cursor saved with line drawing restores ASCII, in both screens',
      () {
        for (final (screen, enter) in [
          ('main', ''),
          ('alternate', '\x1b[?1049h'),
        ]) {
          final t = Terminal()..resize(20, 5);
          // ESC 7 saves the cursor with its character set, ESC 8 restores it.
          t.write('$enter\x1b[2;3H\x1b(0\x1b7q');
          expect(t.buffer.getText(), contains('─'), reason: screen);
          resetTerminalModes(t);
          t.write('$enter\x1b8');
          expect(
            (t.buffer.cursorX, t.buffer.cursorY),
            (2, 1),
            reason: '$screen: the saved position stays',
          );
          t.write('qx');
          expect(t.buffer.getText(), contains('qx'), reason: screen);
        }
      },
    );
  });
}
