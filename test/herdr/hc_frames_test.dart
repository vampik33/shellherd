import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellherd/herdr/api/hc_frames.dart';
import 'package:shellherd/herdr/api/herdr_client.dart';

void main() {
  test('a frame is its channel, kind and length, little-endian, then its '
      'payload', () {
    expect(encodeHcFrame(0x01020304, 3, [9, 8]), [
      4, 3, 2, 1, // channel
      3, // kind
      2, 0, 0, 0, // length
      9, 8,
    ]);
    final [frame] = HcFrameDecoder().add(encodeHcFrame(7, 1, const []));
    expect([frame.channel, frame.kind, frame.payload], [7, 1, isEmpty]);
  });

  test('property: frames come back as sent, however the stream is cut', () {
    for (var seed = 0; seed < 300; seed++) {
      final rnd = Random(seed);
      final sent = [
        for (var i = rnd.nextInt(6); i > 0; i--)
          (
            rnd.nextInt(1 << 32),
            rnd.nextInt(256),
            Uint8List.fromList([
              for (
                var n = rnd.nextBool() ? rnd.nextInt(4) : rnd.nextInt(3000);
                n > 0;
                n--
              )
                rnd.nextInt(256),
            ]),
          ),
      ];
      final bytes = [
        for (final (channel, kind, payload) in sent)
          ...encodeHcFrame(channel, kind, payload),
      ];
      final decoder = HcFrameDecoder();
      final got = <List<Object>>[];
      var at = 0;
      while (at < bytes.length) {
        final end = min(
          bytes.length,
          at + 1 + rnd.nextInt(rnd.nextBool() ? 4 : 5000),
        );
        for (final f in decoder.add(bytes.sublist(at, end))) {
          got.add([
            f.channel,
            f.kind,
            [...f.payload],
          ]);
        }
        at = end;
      }
      expect(got, [
        for (final (c, k, p) in sent)
          [
            c,
            k,
            [...p],
          ],
      ], reason: 'seed $seed');
      // Nothing is left over to make another frame.
      expect(decoder.add(const []), isEmpty, reason: 'seed $seed');
    }
  });

  test('a frame still on its way gives nothing yet', () {
    final bytes = encodeHcFrame(1, 0, List.filled(100, 7));
    final decoder = HcFrameDecoder();
    expect(decoder.add(bytes.sublist(0, 5)), isEmpty);
    expect(decoder.add(bytes.sublist(5, 50)), isEmpty);
    expect(decoder.add(bytes.sublist(50)).single.payload, hasLength(100));
  });

  test('a payload over 16 MiB is a protocol error, before it arrives', () {
    final header = ByteData(9)..setUint32(5, hcMaxPayload + 1, Endian.little);
    expect(
      () => HcFrameDecoder().add(header.buffer.asUint8List()),
      throwsA(isA<HerdrProtocolException>()),
    );
    final most = ByteData(9)..setUint32(5, hcMaxPayload, Endian.little);
    expect(HcFrameDecoder().add(most.buffer.asUint8List()), isEmpty);
  });
}
