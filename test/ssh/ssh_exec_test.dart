import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/ssh/ssh_exec.dart';

Stream<List<int>> _chunks(List<List<int>> chunks) => Stream.fromIterable(chunks);

void main() {
  group('stderrExcerpt', () {
    test('keeps stderr under the limit whole, across chunks', () async {
      expect(
        await stderrExcerpt(_chunks([utf8.encode('no such '), utf8.encode('pane')])),
        'no such pane',
      );
      expect(await stderrExcerpt(_chunks([])), '');
    });

    test('keeps exactly maxBytes uncut, and marks one byte more', () async {
      expect(await stderrExcerpt(_chunks([utf8.encode('abcd')]), maxBytes: 4), 'abcd');
      expect(await stderrExcerpt(_chunks([utf8.encode('abcde')]), maxBytes: 4), 'abcd…');
      expect(
        await stderrExcerpt(_chunks([utf8.encode('abcd'), utf8.encode('e')]), maxBytes: 4),
        'abcd…',
      );
    });

    test('reads the rest to the end without keeping it, and keeps '
        'execStderrMax by default', () async {
      var cancelled = false;
      final input = StreamController<List<int>>(onCancel: () => cancelled = true);
      final excerpt = stderrExcerpt(input.stream);
      final kib = List.filled(1024, 0x61);
      for (var i = 0; i < 1024; i++) {
        input.add(kib);
      }
      // Not done until the stream ends: it is still being read.
      var done = false;
      unawaited(excerpt.then((_) => done = true));
      await pumpEventQueue();
      expect(done, isFalse);
      expect(cancelled, isFalse);
      await input.close();
      final text = await excerpt;
      expect(text, '${'a' * execStderrMax}…');
    });

    test('a character cut at the limit, or bad UTF-8, is U+FFFD, not an '
        'error', () async {
      expect(await stderrExcerpt(_chunks([utf8.encode('aé')]), maxBytes: 2), 'a\uFFFD…');
      expect(await stderrExcerpt(_chunks([[0x61, 0xFF, 0x62]])), 'a\uFFFDb');
    });

    test('a read that fails keeps what came before', () async {
      final input = StreamController<List<int>>();
      final excerpt = stderrExcerpt(input.stream);
      input
        ..add(utf8.encode('broken '))
        ..addError(StateError('channel closed'));
      await input.close();
      expect(await excerpt, 'broken ');
    });

    test('property: equals the first maxBytes of all of stderr, marked when '
        'there was more', () async {
      for (var seed = 0; seed < 300; seed++) {
        final random = Random(seed);
        final chunks = [
          for (var i = random.nextInt(6); i > 0; i--)
            [for (var j = random.nextInt(12); j > 0; j--) 0x61 + random.nextInt(3)],
        ];
        final maxBytes = random.nextInt(20);
        final all = [for (final c in chunks) ...c];
        final oracle =
            '${utf8.decode(all.take(maxBytes).toList(), allowMalformed: true)}'
            '${all.length > maxBytes ? '…' : ''}';
        expect(
          await stderrExcerpt(_chunks(chunks), maxBytes: maxBytes),
          oracle,
          reason: 'seed $seed',
        );
      }
    });
  });
}
