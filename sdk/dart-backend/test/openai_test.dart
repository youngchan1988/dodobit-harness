import 'dart:io';
import 'dart:typed_data';

import 'package:dodobit_harness_backend/src/attachments.dart';
import 'package:dodobit_harness_backend/src/llm.dart';
import 'package:test/test.dart';

const sseText = 'data: {"choices":[{"delta":{"content":"Hello"}}]}\n\n'
    'data: {"choices":[{"delta":{"content":" world"}}]}\n\n'
    'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\n'
    'data: {"choices":[],"usage":{"prompt_tokens":3,"completion_tokens":5,"total_tokens":8}}\n\n'
    'data: [DONE]\n\n';

LlmOptions options(String dataDir) => LlmOptions(
      config: const {'mode': 'openai', 'model': 'stub-model'},
      sessionId: 's1',
      dataDir: dataDir,
      cancelled: () => false,
      maxRetries: 0,
      retryBaseMs: 1,
      timeoutMs: 5000,
    );

void main() {
  test('SSE stream maps to chunk records', () {
    final records = streamResponse(sseText, options(Directory.systemTemp.path));
    final text = records
        .where((record) => record['t'] == 'text')
        .map((record) => record['d'])
        .join();
    expect(text, 'Hello world');
    expect(records.last['t'], 'finish');
    expect(records.last['r'], 'stop');
    expect(records.any((record) => record['t'] == 'usage'), isTrue);
  });

  test('tool call deltas accumulate into one block', () {
    const body = 'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call1","function":{"name":"bash","arguments":"{\\"comm"}}]}}]}\n\n'
        'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"and\\":\\"ls\\"}"}}]}}]}\n\n'
        'data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}\n\n';
    final records = streamResponse(body, options(Directory.systemTemp.path));
    final end = records.lastWhere((record) => record['t'] == 'end');
    final block = end['block'] as Map;
    expect(block['name'], 'bash');
    expect(block['arguments'], '{"command":"ls"}');
    expect(records.last['r'], 'tool_calls');
  });

  test('image attachment resolves into a data URL', () {
    final dir = Directory.systemTemp.createTempSync('dodobit-dart-llm-');
    final png = Uint8List.fromList([
      0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44,
      0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1f,
      0x15, 0xc4, 0x89,
    ]);
    final reference = storeImage(dir.path, png, 'pixel.png', 'image/png');
    final request = {
      'messages': [
        {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'look'},
            {'type': 'image', 'attachment': reference.toJson()},
          ],
        }
      ],
    };
    final body = providerBody(request, options(dir.path));
    final messages = body['messages'] as List;
    final content = (messages.single as Map)['content'] as List;
    expect((content.first as Map)['type'], 'text');
    expect((content.last as Map)['type'], 'image_url');
    expect(((content.last as Map)['image_url'] as Map)['url'], startsWith('data:image/png;base64,'));
  });
}
