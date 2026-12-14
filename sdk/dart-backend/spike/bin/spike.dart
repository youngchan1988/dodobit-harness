// Phase 0 spike (Dart): host the non-GC harness core through wasm_run.
//
// The native wasm_run library is built locally from the package's Rust
// sources (sdk/dart-backend/native-build) because GitHub release downloads are
// blocked here. This mirrors the Rust/Go smoke tests: boot, status, session,
// echo turn and one approval decision.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:wasm_run/wasm_run.dart';

late WasmInstance instance;
late WasmMemory memory;
final sessions = <String, String>{};
final events = <String>[];
final logs = <String>[];

Uint8List get view => memory.view;

int readU32(int offset) {
  final data = ByteData.sublistView(view);
  return data.getUint32(offset, Endian.little);
}

String readHostBytes(int ptr) {
  if (ptr == 0) return '';
  final length = readU32(ptr - 4);
  return utf8.decode(view.sublist(ptr, ptr + length));
}

String readString(int ptr) {
  if (ptr == 0) return '';
  final length = readU32(ptr - 4);
  final units = <int>[];
  for (var i = 0; i < length; i++) {
    units.add(view[ptr + i * 2] | (view[ptr + i * 2 + 1] << 8));
  }
  return String.fromCharCodes(units);
}

int allocBytes(String text) {
  final bytes = utf8.encode(text);
  final alloc = instance.getFunction('abi_host_alloc_bytes')!;
  final ptr = alloc([bytes.length]).first as int;
  view.setRange(ptr, ptr + bytes.length, bytes);
  return ptr;
}

int makeString(String text) {
  final ptr = allocBytes(text);
  final convert = instance.getFunction('abi_host_bytes_to_string')!;
  return convert([ptr]).first as int;
}

String callAbi(String name, List<String> args) {
  final fn = instance.getFunction(name)!;
  final params = args.map(makeString).toList();
  return readString(fn(params).first as int);
}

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

String mockLlm(String requestJson) {
  final request = jsonDecode(requestJson) as Map<String, dynamic>;
  final messages = (request['messages'] as List?) ?? const [];
  if (messages.isNotEmpty) {
    final last = messages.last as Map<String, dynamic>;
    if (last['role'] == 'tool') {
      return textChunks('tool: ${messageText(last)}');
    }
  }
  var userText = '';
  for (final entry in messages.reversed) {
    final message = entry as Map<String, dynamic>;
    if (message['role'] == 'user') {
      userText = messageText(message);
      break;
    }
  }
  if (userText.startsWith('/run ')) {
    return toolCallChunks('host_echo', jsonEncode({'message': userText.substring(5)}));
  }
  return textChunks('echo: $userText');
}

String messageText(Map<String, dynamic> message) {
  final blocks = (message['content'] as List?) ?? const [];
  return blocks
      .map((block) => ((block as Map<String, dynamic>)['text'] as String?) ?? '')
      .join();
}

String execSeam(String requestJson) {
  final request = jsonDecode(requestJson) as Map<String, dynamic>;
  if (request['op'] == 'skill_roots') {
    return jsonEncode({
      'ok': true,
      'data': {'roots': []}
    });
  }
  return jsonEncode({'ok': false, 'error': 'spike exec op not implemented: ${request['op']}'});
}

Future<void> main() async {
  final dylib = Platform.environment['WASM_RUN_LIB'];
  if (dylib != null) {
    await WasmRunLibrary.setUp(lib: ExternalLibrary.open(dylib));
  } else {
    await WasmRunLibrary.setUp();
  }

  final module = compileWasmModuleSync(File('harness.wasm').readAsBytesSync());
  final builder = module.builder();

  builder.addImport(
    'host',
    'emit',
    WasmFunction.voidReturn((int ptr) {
      events.add(readHostBytes(ptr));
    }, params: [ValueTy.i32]),
  );
  builder.addImport(
    'host',
    'llm_request',
    WasmFunction((int ptr) => allocBytes(mockLlm(readHostBytes(ptr))),
        params: [ValueTy.i32], results: [ValueTy.i32]),
  );
  builder.addImport(
    'host',
    'now_ms',
    WasmFunction(() => DateTime.now().millisecondsSinceEpoch,
        params: [], results: [ValueTy.i64]),
  );
  builder.addImport(
    'host',
    'read_session_file',
    WasmFunction((int ptr) => allocBytes(sessions[readHostBytes(ptr)] ?? ''),
        params: [ValueTy.i32], results: [ValueTy.i32]),
  );
  builder.addImport(
    'host',
    'write_session_file',
    WasmFunction.voidReturn((int idPtr, int contentPtr) {
      sessions[readHostBytes(idPtr)] = readHostBytes(contentPtr);
    }, params: [ValueTy.i32, ValueTy.i32]),
  );
  builder.addImport(
    'host',
    'append_session_file',
    WasmFunction.voidReturn((int idPtr, int contentPtr) {
      final id = readHostBytes(idPtr);
      sessions[id] = (sessions[id] ?? '') + readHostBytes(contentPtr);
    }, params: [ValueTy.i32, ValueTy.i32]),
  );
  builder.addImport(
    'host',
    'list_session_ids',
    WasmFunction((int _) => allocBytes(jsonEncode(sessions.keys.toList())),
        params: [ValueTy.i32], results: [ValueTy.i32]),
  );
  builder.addImport(
    'host',
    'remove_session_file',
    WasmFunction.voidReturn((int ptr) {
      sessions.remove(readHostBytes(ptr));
    }, params: [ValueTy.i32]),
  );
  builder.addImport(
    'host',
    'decision_request',
    WasmFunction((int ptr) {
      logs.add('decision: ${readHostBytes(ptr)}');
      return allocBytes('{"action":"allow"}');
    }, params: [ValueTy.i32], results: [ValueTy.i32]),
  );
  builder.addImport(
    'host',
    'exec',
    WasmFunction((int ptr) => allocBytes(execSeam(readHostBytes(ptr))),
        params: [ValueTy.i32], results: [ValueTy.i32]),
  );
  builder.addImport(
    '__moonbit_time_unstable',
    'now',
    WasmFunction(() => DateTime.now().millisecondsSinceEpoch,
        params: [], results: [ValueTy.i64]),
  );
  builder.addImport(
    'spectest',
    'print_char',
    WasmFunction.voidReturn((int code) {}, params: [ValueTy.i32]),
  );

  instance = builder.buildSync();
  memory = instance.getMemory('memory')!;

  print('abi_init -> ${callAbi('abi_init', ['{"provider":"mock","model":"mock-chat","plugins":[],"mcp":[]}'])}');
  print('abi_status -> ${callAbi('abi_status', [''])}');
  final created = callAbi('abi_create_session', ['']);
  print('abi_create_session -> $created');
  final sessionId = ((jsonDecode(created) as Map<String, dynamic>)['data']
      as Map<String, dynamic>)['sessionId'] as String;
  print('abi_send_message -> ${callAbi('abi_send_message', [sessionId, 'hello dart'])}');
  print('abi_send_message(/run) -> ${callAbi('abi_send_message', [sessionId, '/run hello approval'])}');
  print('events=${events.length} logs=$logs');
}
