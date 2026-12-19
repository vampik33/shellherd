import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// A stand-in for an OpenAI-compatible chat endpoint, so that a real
/// OpenCode runs whole turns without a model account. A request whose last
/// message is no tool result gets a call of [tool] with [toolArgs], when
/// it offers that tool; one after a tool result gets the text
/// [afterTool]; with no [tool], [reply]. Each reply streams as the
/// `/v1/chat/completions` SSE chunks OpenCode 2.5.1 reads.
class OpenCodeStub {
  OpenCodeStub._(this._server, {required this.tool, required this.toolArgs});

  final HttpServer _server;
  final String? tool;
  final Map<String, Object?> toolArgs;
  static const reply = 'Stub reply: hello.';
  static const afterTool = 'Stub reply: done.';

  /// The requests' tool names, for a test to wait on.
  final requests = <List<String>>[];

  /// While set and not complete, each reply waits for it: a turn stays
  /// working until the test lets it go on.
  Completer<void>? hold;

  int get port => _server.port;

  /// A provider `stub` with the model `coder`, at this endpoint, as
  /// OpenCode's `opencode.jsonc`.
  String get config => jsonEncode({
    'model': 'stub/coder',
    'providers': {
      'stub': {
        'name': 'Stub',
        'package': '@opencode/ai/providers/openai-compatible',
        'settings': {'baseURL': 'http://127.0.0.1:$port/v1', 'apiKey': 'stub'},
        'models': {
          'coder': {'name': 'Stub Coder'},
        },
      },
    },
  });

  static Future<OpenCodeStub> start({
    String? tool,
    Map<String, Object?> toolArgs = const {},
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final stub = OpenCodeStub._(server, tool: tool, toolArgs: toolArgs);
    server.listen(stub._handle);
    return stub;
  }

  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    if (request.method != 'POST') {
      response.headers.contentType = ContentType.json;
      response.write(jsonEncode({'object': 'list', 'data': [{'id': 'coder', 'object': 'model'}]}));
      await response.close();
      return;
    }
    final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map<String, Object?>;
    final messages = (body['messages'] as List?) ?? const [];
    final offered = [
      for (final t in (body['tools'] as List?) ?? const [])
        if (t case {'function': {'name': final String name}}) name,
    ];
    requests.add(offered);
    await hold?.future;
    final afterResult = messages.isNotEmpty &&
        messages.last is Map &&
        (messages.last as Map)['role'] == 'tool';
    final call = tool != null && offered.contains(tool) && !afterResult;
    final delta = call
        ? {
            'role': 'assistant',
            'tool_calls': [
              {
                'index': 0,
                'id': 'call_${requests.length}',
                'type': 'function',
                'function': {'name': tool, 'arguments': jsonEncode(toolArgs)},
              },
            ],
          }
        : {'role': 'assistant', 'content': afterResult ? afterTool : reply};
    final finish = call ? 'tool_calls' : 'stop';
    Map<String, Object?> chunk(Map<String, Object?> choice, {bool usage = false}) => {
      'id': 'chatcmpl-${requests.length}',
      'object': 'chat.completion.chunk',
      'created': 0,
      'model': 'coder',
      'choices': [choice],
      if (usage) 'usage': {'prompt_tokens': 10, 'completion_tokens': 5, 'total_tokens': 15},
    };
    response.headers.contentType = ContentType('text', 'event-stream');
    for (final c in [
      chunk({'index': 0, 'delta': delta, 'finish_reason': null}),
      chunk({'index': 0, 'delta': <String, Object?>{}, 'finish_reason': finish}, usage: true),
    ]) {
      response.write('data: ${jsonEncode(c)}\n\n');
    }
    response.write('data: [DONE]\n\n');
    await response.close();
  }
}
