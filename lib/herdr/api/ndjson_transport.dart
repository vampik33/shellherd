import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'herdr_errors.dart';

/// One byte stream to a herdr API socket.
///
/// Locally this is a Unix socket; over SSH it is a
/// `direct-streamlocal@openssh.com` channel. herdr serves exactly one request
/// per connection (it closes the socket after the reply, and resets it if a
/// second line arrives), so every request dials a fresh channel. Event
/// subscriptions keep their channel open for pushed lines.
abstract interface class HerdrChannel {
  Stream<List<int>> get input;
  void write(List<int> bytes);
  Future<void> close();
}

/// Opens a new [HerdrChannel] to the same herdr server. It is called for
/// every request, so an SSH dialer must reuse one SSH connection and open
/// only a new channel each time.
typedef HerdrDialer = Future<HerdrChannel> Function();

/// A line from herdr is not a UTF-8 JSON object. It is a
/// [HerdrProtocolException], so client callers need no extra catch.
class NdjsonFormatException extends HerdrProtocolException {
  const NdjsonFormatException(super.message, [this.line]);
  final String? line;

  @override
  String toString() => 'NdjsonFormatException: $message'
      '${line == null ? '' : ' in line: $line'}';
}

/// Encodes one message as a single newline-terminated UTF-8 line.
List<int> encodeNdjson(Map<String, Object?> message) =>
    utf8.encode('${jsonEncode(message)}\n');

/// Splits [input] into lines and decodes each as a JSON object.
///
/// The lines are those of [ndjsonLines]. Blank lines are skipped. Invalid UTF-8,
/// invalid JSON or a non-object value is reported as an
/// [NdjsonFormatException] stream error.
Stream<Map<String, Object?>> decodeNdjson(
  Stream<List<int>> input, {
  int maxLine = ndjsonMaxLine,
}) => ndjsonLines(input, maxLine: maxLine).transform(
  StreamTransformer<Uint8List, Map<String, Object?>>.fromHandlers(
    handleData: _decodeLine,
  ),
);

/// Splits [input] into lines, the bytes between newlines.
///
/// Chunk boundaries may fall anywhere, including inside a multi-byte UTF-8
/// sequence. A last line with no newline is dropped: herdr and herdr-core
/// end every line with one, so that is a connection cut off in the middle
/// of a line, and the stream just ends. A line over [maxLine] bytes is an
/// [NdjsonFormatException] stream error that also ends the stream: the
/// bytes after it cannot be told from the rest of that line.
///
/// Built from a transformer, not `async*`: an `async*` body cannot be
/// cancelled while it waits for input, so a timed-out read could not
/// release its channel.
///
/// Sockets and SSH channels are `Stream<Uint8List>` at runtime even when
/// typed as `Stream<List<int>>`; the cast keeps the handler type-safe.
Stream<Uint8List> ndjsonLines(
  Stream<List<int>> input, {
  int maxLine = ndjsonMaxLine,
}) {
  final pending = BytesBuilder(copy: false);
  var over = false;
  return input.cast<List<int>>().transform(
    StreamTransformer<List<int>, Uint8List>.fromHandlers(
      handleData: (chunk, sink) {
        if (over) return;
        // Whether [more] bytes still fit the line; else it ends the stream.
        bool fits(int more) {
          if (pending.length + more <= maxLine) return true;
          over = true;
          pending.clear();
          sink
            ..addError(NdjsonFormatException('a line over $maxLine bytes'))
            ..close();
          return false;
        }

        var start = 0;
        for (
          var end = chunk.indexOf(_newline);
          end >= 0;
          end = chunk.indexOf(_newline, start)
        ) {
          if (!fits(end - start)) return;
          pending.add(chunk.sublist(start, end));
          sink.add(pending.takeBytes());
          start = end + 1;
        }
        if (start < chunk.length) {
          if (!fits(chunk.length - start)) return;
          pending.add(chunk.sublist(start));
        }
      },
      handleError: (error, trace, sink) {
        if (!over) sink.addError(error, trace);
      },
    ),
  );
}

/// The longest line the app takes from herdr or herdr-core: 64 MiB, as
/// much as herdr-core keeps of replies for one client (`MAX_CONTROL` in
/// its wire.rs), and four times the largest frame it sends
/// (`hcMaxPayload`), far above any reply the app asks for.
const ndjsonMaxLine = 64 * 1024 * 1024;

const _newline = 0x0A;

void _decodeLine(Uint8List bytes, EventSink<Map<String, Object?>> sink) {
  final String line;
  try {
    line = utf8.decode(bytes);
  } on FormatException catch (e) {
    sink.addError(NdjsonFormatException('invalid UTF-8: ${e.message}'));
    return;
  }
  if (line.trim().isEmpty) return;
  final Object? value;
  try {
    value = jsonDecode(line);
  } on FormatException catch (e) {
    sink.addError(NdjsonFormatException('invalid JSON: ${e.message}', line));
    return;
  }
  if (value is Map<String, Object?>) {
    sink.add(value);
  } else {
    sink.addError(NdjsonFormatException('expected a JSON object', line));
  }
}
