/// OpenAI-compatible streaming dispatch, ported from the TypeScript backend.
///
/// wasm_run host callbacks are synchronous, so the HTTP request runs as a
/// `curl` child process (`Process.runSync`) and the streamed chunks are fed
/// back once the response body is complete. The records themselves are the
/// same `{t, i, ...}` vocabulary.
library;

import 'dart:convert';
import 'dart:io';

import 'attachments.dart';
import 'mock_llm.dart' show cancelledChunks;
import 'types.dart';

class LlmOptions {
  final Config config;
  final String sessionId;
  final String dataDir;
  final bool Function() cancelled;
  final int maxRetries;
  final int retryBaseMs;
  final int timeoutMs;

  const LlmOptions({
    required this.config,
    required this.sessionId,
    required this.dataDir,
    required this.cancelled,
    required this.maxRetries,
    required this.retryBaseMs,
    required this.timeoutMs,
  });
}

const _retryableStatus = {408, 409, 429, 500, 502, 503, 504};

String errorJson(String message) => jsonEncode({'error': message});

void _backoff(int baseMs, int attempt) {
  final delay = baseMs * (1 << attempt);
  sleep(Duration(milliseconds: delay > 30000 ? 30000 : delay));
}

String llmRequest(String requestJson, LlmOptions options) {
  Json request;
  try {
    request = jsonDecode(requestJson) as Json;
  } catch (_) {
    request = const {};
  }
  final body = providerBody(request, options);
  final base = (options.config['baseUrl'] as String?)
          ?.replaceAll(RegExp(r'/+$'), '') ??
      'https://api.deepseek.com';
  final url = '$base/chat/completions';
  var attempt = 0;
  while (true) {
    if (options.cancelled()) return cancelledChunks();
    final args = <String>[
      '-sS',
      '--max-time',
      '${(options.timeoutMs / 1000).ceil()}',
      '-w',
      '\n%{http_code}',
      '-H',
      'content-type: application/json',
      '-H',
      'authorization: Bearer ${options.config['apiKey'] ?? ''}',
    ];
    final headers = options.config['headers'];
    if (headers is Map) {
      for (final entry in headers.entries) {
        final name = '${entry.key}';
        final lower = name.toLowerCase();
        if (lower == 'accept' || lower == 'authorization' || lower == 'content-type') {
          continue;
        }
        final value = '${entry.value}'.replaceAll('{session}', options.sessionId);
        args
          ..add('-H')
          ..add('$name: $value');
      }
    }
    args
      ..add('--data-binary')
      ..add(jsonEncode(body))
      ..add(url);
    final result = Process.runSync('curl', args);
    final output = result.stdout.toString();
    if (result.exitCode != 0) {
      if (attempt < options.maxRetries) {
        _backoff(options.retryBaseMs, attempt);
        attempt++;
        continue;
      }
      return errorJson('transport error: ${result.stderr}');
    }
    final split = output.lastIndexOf('\n');
    final statusText = split >= 0 ? output.substring(split + 1).trim() : '';
    final responseBody = split >= 0 ? output.substring(0, split) : output;
    final status = int.tryParse(statusText) ?? 0;
    if (status >= 400) {
      final message = 'HTTP $status: ${_providerMessage(responseBody)}';
      if (_retryableStatus.contains(status) && attempt < options.maxRetries) {
        _backoff(options.retryBaseMs, attempt);
        attempt++;
        continue;
      }
      return errorJson(message);
    }
    try {
      return jsonEncode(streamResponse(responseBody, options));
    } catch (error) {
      return errorJson('$error');
    }
  }
}

String _providerMessage(String body) {
  try {
    final parsed = jsonDecode(body);
    if (parsed is Map) {
      final error = parsed['error'];
      if (error is Map && error['message'] is String) return error['message'] as String;
    }
  } catch (_) {}
  return body.length > 300 ? body.substring(0, 300) : body;
}

Json providerBody(Json request, LlmOptions options) {
  Json resolved;
  try {
    resolved = jsonDecode(resolveRequestAttachments(jsonEncode(request), options.dataDir)) as Json;
  } catch (_) {
    resolved = request;
  }
  final body = <String, dynamic>{
    'model': _firstNonEmpty([resolved['model'], options.config['model'], 'deepseek-chat']),
    'messages': mapMessages((resolved['messages'] as List?) ?? const []),
    'stream': true,
    'stream_options': {'include_usage': true},
  };
  final tools = resolved['tools'];
  if (tools is List && tools.isNotEmpty) body['tools'] = tools;
  return body;
}

List<Object?> mapMessages(List<Object?> messages) {
  final out = <Object?>[];
  for (final entry in messages) {
    if (entry is! Map) continue;
    final message = entry.cast<String, dynamic>();
    final role = message['role'] as String? ?? 'user';
    final blocks = (message['content'] as List?) ?? const [];
    switch (role) {
      case 'system':
        out.add({'role': 'system', 'content': _joinText(blocks)});
      case 'tool':
        out.add({
          'role': 'tool',
          'tool_call_id': message['toolCallId'] ?? message['tool_call_id'],
          'content': _joinText(blocks),
        });
      case 'assistant':
        final text = _joinText(blocks);
        final toolCalls = <Object?>[];
        for (final blockEntry in blocks) {
          if (blockEntry is! Map || blockEntry['type'] != 'tool_call') continue;
          toolCalls.add({
            'id': blockEntry['id'],
            'type': 'function',
            'function': {'name': blockEntry['name'], 'arguments': blockEntry['arguments']},
          });
        }
        if (toolCalls.isEmpty) {
          out.add({'role': 'assistant', 'content': text});
        } else {
          out.add({
            'role': 'assistant',
            'content': text.isEmpty ? null : text,
            'tool_calls': toolCalls,
          });
        }
      default:
        var text = '';
        final parts = <Object?>[];
        for (final blockEntry in blocks) {
          if (blockEntry is! Map) continue;
          switch (blockEntry['type']) {
            case 'text':
              text += (blockEntry['text'] as String?) ?? '';
            case 'image':
              final dataUrl = blockEntry['dataUrl'];
              if (dataUrl is String && dataUrl.isNotEmpty) {
                parts.add({
                  'type': 'image_url',
                  'image_url': {'url': dataUrl},
                });
              } else {
                text += '[image unavailable]';
              }
            case 'file':
              text += (blockEntry['handleText'] as String?) ?? '';
          }
        }
        if (parts.isEmpty) {
          out.add({'role': 'user', 'content': text});
        } else {
          if (text.isNotEmpty) parts.insert(0, {'type': 'text', 'text': text});
          out.add({'role': 'user', 'content': parts});
        }
    }
  }
  return out;
}

List<Json> streamResponse(String body, LlmOptions options) {
  final records = <Json>[];
  var nextIndex = 0;
  int? textIndex;
  int? reasoningIndex;
  final toolBlocks = <int, List<Object?>>{}; // index, id, name, args
  var finishReason = 'stop';
  Json? usage;

  for (final line in const LineSplitter().convert(body)) {
    if (options.cancelled()) throw 'cancelled by user';
    if (!line.startsWith('data:')) continue;
    final data = line.substring(5).trim();
    if (data.isEmpty || data == '[DONE]') continue;
    Json chunk;
    try {
      chunk = jsonDecode(data) as Json;
    } catch (_) {
      continue;
    }
    final rawUsage = chunk['usage'];
    if (rawUsage is Map) {
      usage = {
        't': 'usage',
        'i': 0,
        'in': (rawUsage['prompt_tokens'] as num?)?.toInt() ?? 0,
        'out': (rawUsage['completion_tokens'] as num?)?.toInt() ?? 0,
        'total': (rawUsage['total_tokens'] as num?)?.toInt() ?? 0,
      };
    }
    final choices = (chunk['choices'] as List?) ?? const [];
    if (choices.isEmpty) continue;
    final choice = (choices.first as Map).cast<String, dynamic>();
    final reason = choice['finish_reason'] as String?;
    if (reason != null && reason.isNotEmpty) {
      finishReason = switch (reason) {
        'tool_calls' => 'tool_calls',
        'length' => 'max_tokens',
        _ => 'stop',
      };
    }
    final delta = choice['delta'];
    if (delta is! Map) continue;
    final reasoning = delta['reasoning_content'] ?? delta['reasoning'];
    if (reasoning is String && reasoning.isNotEmpty) {
      reasoningIndex ??= _startBlock(records, 'reasoning', nextIndex++);
      records.add({'t': 'reasoning', 'i': reasoningIndex, 'd': reasoning});
    }
    final content = delta['content'];
    if (content is String) {
      textIndex ??= _startBlock(records, 'text', nextIndex++);
      records.add({'t': 'text', 'i': textIndex, 'd': content});
    }
    final toolCalls = delta['tool_calls'];
    if (toolCalls is List) {
      for (final callEntry in toolCalls) {
        if (callEntry is! Map) continue;
        final providerIndex = (callEntry['index'] as num?)?.toInt() ?? 0;
        final block = toolBlocks.putIfAbsent(providerIndex, () {
          final index = nextIndex++;
          records.add({'t': 'start', 'i': index, 'b': 'tool_call'});
          return [index, '', '', ''];
        });
        if (callEntry['id'] is String) block[1] = '${block[1]}${callEntry['id']}';
        final function = callEntry['function'];
        if (function is Map) {
          block[2] = '${block[2]}${function['name'] ?? ''}';
          block[3] = '${block[3]}${function['arguments'] ?? ''}';
        }
        records.add({
          't': 'toolcall',
          'i': block[0],
          'id': block[1],
          'name': block[2],
          'args': block[3],
        });
      }
    }
  }
  final indexes = toolBlocks.keys.toList()..sort();
  for (final index in indexes) {
    final block = toolBlocks[index]!;
    records.add({
      't': 'end',
      'i': block[0],
      'block': {
        'type': 'tool_call',
        'id': block[1],
        'name': block[2],
        'arguments': block[3],
      },
    });
  }
  if (usage != null) records.add(usage);
  records.add({'t': 'finish', 'i': 0, 'r': finishReason});
  return records;
}

int _startBlock(List<Json> records, String kind, int index) {
  records.add({'t': 'start', 'i': index, 'b': kind});
  return index;
}

String _joinText(List<Object?> blocks) => blocks
    .whereType<Map>()
    .map((block) => (block['text'] as String?) ?? '')
    .join();

Object? _firstNonEmpty(List<Object?> values) {
  for (final value in values) {
    if (value is String && value.isNotEmpty) return value;
  }
  return null;
}
