/// The mock LLM: deterministic chunk records keyed on slash commands in the
/// latest user message, ported from the TypeScript backend.
library;

import 'dart:convert';

import 'types.dart';

String textChunks(String reply) => jsonEncode([
      {'t': 'start', 'i': 0, 'b': 'text'},
      {'t': 'text', 'i': 0, 'd': reply},
      {
        't': 'end',
        'i': 0,
        'block': {'type': 'text', 'text': reply}
      },
      {'t': 'usage', 'i': 0, 'in': 3, 'out': 5},
      {'t': 'finish', 'i': 0, 'r': 'stop'},
    ]);

String replyChunks(String reasoning, String reply) => jsonEncode([
      {'t': 'start', 'i': 0, 'b': 'reasoning'},
      {'t': 'reasoning', 'i': 0, 'd': reasoning},
      {
        't': 'end',
        'i': 0,
        'block': {'type': 'reasoning', 'text': reasoning}
      },
      {'t': 'start', 'i': 1, 'b': 'text'},
      {'t': 'text', 'i': 1, 'd': reply},
      {
        't': 'end',
        'i': 1,
        'block': {'type': 'text', 'text': reply}
      },
      {'t': 'usage', 'i': 1, 'in': 3, 'out': 5},
      {'t': 'finish', 'i': 1, 'r': 'stop'},
    ]);

String toolCallChunks(String name, String args) => jsonEncode([
      {'t': 'start', 'i': 0, 'b': 'tool_call'},
      {'t': 'toolcall', 'i': 0, 'id': 'call1', 'name': name, 'args': args},
      {
        't': 'end',
        'i': 0,
        'block': {'type': 'tool_call', 'id': 'call1', 'name': name, 'arguments': args}
      },
      {'t': 'usage', 'i': 0, 'in': 3, 'out': 5},
      {'t': 'finish', 'i': 0, 'r': 'tool_calls'},
    ]);

String cancelledChunks() => jsonEncode([
      {'t': 'finish', 'i': 0, 'r': 'error', 'message': 'cancelled by user', 'code': 'cancelled'},
    ]);

String messageText(Json message) {
  final blocks = (message['content'] as List?) ?? const [];
  return blocks.map((block) {
    if (block is Map) return (block['text'] as String?) ?? '';
    return '';
  }).join();
}

String mockLlm(String requestJson) {
  Json request;
  try {
    request = jsonDecode(requestJson) as Json;
  } catch (_) {
    request = const {};
  }
  if (request['purpose'] == 'compaction') {
    return textChunks('## Primary Request and Intent\n(compaction summary)');
  }
  final messages = (request['messages'] as List?) ?? const [];
  if (messages.isNotEmpty) {
    final last = messages.last;
    if (last is Map && last['role'] == 'tool') {
      return replyChunks('工具结果已返回，整理输出。', 'tool: ${messageText(last.cast<String, dynamic>())}');
    }
  }
  var userText = '';
  for (final entry in messages.reversed) {
    if (entry is Map && entry['role'] == 'user') {
      userText = messageText(entry.cast<String, dynamic>());
      break;
    }
  }
  String arg(Object value) => jsonEncode(value);

  if (userText.startsWith('/ask ')) {
    return toolCallChunks(
      'ask_user_question',
      arg({
        'questions': [
          {
            'id': 'q1',
            'question': userText.substring(5),
            'options': [
              {'label': '选项A'},
              {'label': '选项B'}
            ],
            'multiSelect': false,
          }
        ]
      }),
    );
  }
  if (userText.startsWith('/ptc ')) {
    return toolCallChunks('run_code', arg({'description': 'run ptc program', 'code': userText.substring(5)}));
  }
  if (userText.startsWith('/run ')) {
    return toolCallChunks('host_echo', arg({'message': userText.substring(5)}));
  }
  if (userText.startsWith('/subagent ')) {
    return toolCallChunks('subagent', arg({'description': 'e2e delegation', 'prompt': userText.substring(10)}));
  }
  if (userText.startsWith('/skill ')) {
    return toolCallChunks('skill', arg({'name': userText.substring(7)}));
  }
  if (userText.startsWith('/jobout ')) {
    return toolCallChunks('job_output', arg({'job_id': userText.substring(8)}));
  }
  if (userText.startsWith('/jobkill ')) {
    return toolCallChunks('job_kill', arg({'job_id': userText.substring(9), 'reason': 'e2e kill'}));
  }
  if (userText.startsWith('/joblist')) {
    return toolCallChunks('job_list', '{}');
  }
  if (userText.startsWith('/tool ')) {
    final rest = userText.substring(6);
    final index = rest.indexOf(' ');
    final name = index < 0 ? rest : rest.substring(0, index);
    var args = index < 0 ? '{}' : rest.substring(index + 1);
    try {
      args = jsonEncode(jsonDecode(args));
    } catch (_) {}
    return toolCallChunks(name, args);
  }
  if (userText.startsWith('/prompt ')) {
    final needle = userText.substring(8);
    final found = messages.any((entry) =>
        entry is Map &&
        entry['role'] == 'system' &&
        messageText(entry.cast<String, dynamic>()).contains(needle));
    return textChunks(found ? 'prompt: present' : 'prompt: missing');
  }
  if (userText.startsWith('/shb ')) {
    return toolCallChunks('bash', arg({'description': 'run background job', 'run_in_background': true, 'command': userText.substring(5)}));
  }
  if (userText.startsWith('/sht ')) {
    final rest = userText.substring(5);
    final index = rest.indexOf(' ');
    final timeout = int.tryParse(index < 0 ? rest : rest.substring(0, index)) ?? 1000;
    final command = index < 0 ? '' : rest.substring(index + 1);
    return toolCallChunks('bash', arg({'description': 'run timed command', 'timeoutMs': timeout, 'command': command}));
  }
  if (userText.startsWith('/sh ')) {
    return toolCallChunks('bash', arg({'description': 'run e2e command', 'command': userText.substring(4)}));
  }
  if (userText.startsWith('/readat ')) {
    final fields = userText.substring(8).split(' ');
    final args = <String, dynamic>{'file_path': fields[0]};
    if (fields.length > 1) args['offset'] = int.tryParse(fields[1]) ?? 0;
    if (fields.length > 2) args['limit'] = int.tryParse(fields[2]) ?? 0;
    return toolCallChunks('read', arg(args));
  }
  if (userText.startsWith('/read ')) {
    return toolCallChunks('read', arg({'file_path': userText.substring(6)}));
  }
  if (userText.startsWith('/write ')) {
    final rest = userText.substring(7);
    final index = rest.indexOf(' :: ');
    final path = index < 0 ? rest : rest.substring(0, index);
    final content = index < 0 ? '' : rest.substring(index + 4);
    return toolCallChunks('write', arg({'file_path': path, 'content': content}));
  }
  if (userText.startsWith('/editall ')) {
    return _editChunks(userText.substring(9), true);
  }
  if (userText.startsWith('/edit ')) {
    return _editChunks(userText.substring(6), false);
  }
  if (userText.startsWith('/glob ')) {
    return toolCallChunks('glob', arg({'pattern': userText.substring(6)}));
  }
  if (userText.startsWith('/grep ')) {
    return toolCallChunks('grep', arg({'pattern': userText.substring(6)}));
  }
  return textChunks('echo: $userText');
}

String _editChunks(String rest, bool replaceAll) {
  final fields = rest.split(' :: ');
  final args = <String, dynamic>{'file_path': fields[0]};
  if (fields.length > 1) args['old_string'] = fields[1];
  if (fields.length > 2) args['new_string'] = fields[2];
  if (replaceAll) args['replace_all'] = true;
  return toolCallChunks('edit', jsonEncode(args));
}
