/// herdr-core's framed mode (schema/README.md, Framed mode): after
/// `hello` with `framed: true`, each message is a frame,
/// `[channel u32 LE][kind u8][len u32 LE][payload]`. Channel 0 carries
/// JSON-RPC, each other channel one stream, such as a terminal's screen.
library;

import 'dart:typed_data';

import 'herdr_errors.dart';

/// The kinds of frame the app sends or reads.
abstract final class HcFrameKind {
  /// Channel 0: one JSON-RPC message; another: stream bytes.
  static const data = 0;

  /// u32 LE: the bytes the receiver has consumed.
  static const credit = 1;

  /// The channel is over; from the core, a JSON reason.
  static const close = 2;

  /// u16 LE cols, u16 LE rows: core to observer, the terminal's grid.
  static const resize = 3;
}

/// One frame.
class HcFrame {
  const HcFrame(this.channel, this.kind, this.payload);

  final int channel;
  final int kind;
  final Uint8List payload;
}

/// The largest payload herdr-core sends.
const hcMaxPayload = 16 * 1024 * 1024;

const _header = 9;

/// [payload] as one frame of [kind] on [channel].
Uint8List encodeHcFrame(int channel, int kind, List<int> payload) {
  final out = Uint8List(_header + payload.length);
  ByteData.sublistView(out)
    ..setUint32(0, channel, Endian.little)
    ..setUint8(4, kind)
    ..setUint32(5, payload.length, Endian.little);
  out.setRange(_header, out.length, payload);
  return out;
}

/// A CREDIT frame: [consumed] bytes of [channel] are read.
Uint8List encodeHcCredit(int channel, int consumed) {
  final payload = ByteData(4)..setUint32(0, consumed, Endian.little);
  return encodeHcFrame(
    channel,
    HcFrameKind.credit,
    payload.buffer.asUint8List(),
  );
}

/// Cuts a byte stream into frames, wherever its chunks split them. A
/// payload over [hcMaxPayload] is a [HerdrProtocolException]; a stream that
/// ends inside a frame just ends, as a cut connection does.
class HcFrameDecoder {
  final _pending = BytesBuilder(copy: false);

  /// The bytes the next frame needs, so that a large one is put together
  /// once, not on each chunk.
  var _need = _header;

  /// The frames that [chunk] completes, in order.
  List<HcFrame> add(List<int> chunk) {
    _pending.add(chunk);
    if (_pending.length < _need) return const [];
    final bytes = _pending.takeBytes();
    final view = ByteData.sublistView(bytes);
    final frames = <HcFrame>[];
    var at = 0;
    while (bytes.length - at >= _header) {
      final length = view.getUint32(at + 5, Endian.little);
      if (length > hcMaxPayload) {
        throw HerdrProtocolException('a frame of $length bytes');
      }
      if (bytes.length - at - _header < length) break;
      frames.add(
        HcFrame(
          view.getUint32(at, Endian.little),
          view.getUint8(at + 4),
          Uint8List.sublistView(bytes, at + _header, at + _header + length),
        ),
      );
      at += _header + length;
    }
    _need = _header;
    if (bytes.length - at >= _header) {
      // The loop stopped at a frame whose payload is still to come.
      _need += view.getUint32(at + 5, Endian.little);
    }
    if (at < bytes.length) _pending.add(Uint8List.sublistView(bytes, at));
    return frames;
  }
}
