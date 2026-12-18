import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:shellherd/herdr/transcript/opencode_session.dart';

/// An OpenCode session's messages, served as its API pages them: [read]
/// gives the newest first, [limit] at most, and a cursor to the ones
/// before. Pages go through [openCodePageOf], as the SSH reader's do.
class FakeOpenCode {
  /// Oldest first.
  final messages = <Map<String, Object?>>[];
  final calls = <({String session, int limit, String? cursor})>[];

  /// Thrown by each read while set.
  Object? failWith;

  /// Reads wait for it while set.
  Completer<void>? hold;

  /// Adds a prompt or a reply with [text], under the next id.
  void add(String text, {String type = 'user'}) => messages.add({
    'id': 'msg_${messages.length.toString().padLeft(4, '0')}',
    'type': type,
    if (type == 'user') 'text': text,
    if (type == 'assistant')
      'content': [
        {'type': 'text', 'text': text},
      ],
  });

  Future<OpenCodePage> read(
    String session, {
    required int limit,
    String? cursor,
  }) async {
    calls.add((session: session, limit: limit, cursor: cursor));
    if (hold case final hold?) await hold.future;
    if (failWith case final e?) throw e;
    final end = cursor == null ? messages.length : int.parse(cursor.substring(1));
    final start = max(0, end - limit);
    final body = jsonEncode({
      'data': messages.sublist(start, end).reversed.toList(),
      'cursor': {'previous': 'p$end', 'next': 'c$start'},
    });
    return openCodePageOf(
      utf8.encode('${openCodeMarker}0 ${body.length} plain\n$body'),
    );
  }
}
