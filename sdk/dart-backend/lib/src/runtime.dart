/// The wasm host: loads the non-GC core through wasm_run, implements the
/// blocking host seams, and marshals MoonBit strings over linear memory.
///
/// wasm_run executes wasm synchronously on the calling isolate, so the whole
/// backend is synchronous: facade methods block until the turn settles and
/// host callbacks run inline (they must not re-enter the backend).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:wasm_run/wasm_run.dart';

import 'exec.dart';
import 'llm.dart';
import 'mock_llm.dart';
import 'types.dart';

/// Initializes the wasm_run native bindings (once per process). Call it
/// before the first [HarnessBackend.start].
Future<void> initHarnessRuntime() => WasmRunLibrary.setUp();

class EventListener {
  final int id;
  final void Function(EmitFrame) fn;
  const EventListener(this.id, this.fn);
}

class HarnessRuntime {
  final String dataDir;
  Config config;
  String currentSessionId = '';
  final int mockDelayMs;
  final int maxRetries;
  final int retryBaseMs;
  final int timeoutMs;

  late final ExecSeam exec;
  late WasmInstance instance;
  late WasmMemory memory;
  bool cancelled = false;
  final List<EventListener> listeners = [];
  int nextListener = 0;
  DecisionAnswer Function(DecisionRequest)? decisionHandler;

  HarnessRuntime({
    required this.dataDir,
    required this.config,
    this.mockDelayMs = 0,
    this.maxRetries = 3,
    this.retryBaseMs = 500,
    this.timeoutMs = 300000,
  }) {
    exec = ExecSeam(dataDir);
  }

  /// Boots the core: instantiate, abi_init, initial status.
  static HarnessRuntime boot({
    required String dataDir,
    required String wasmPath,
    required Config config,
    int mockDelayMs = 0,
    int maxRetries = 3,
    int retryBaseMs = 500,
    int timeoutMs = 300000,
  }) {
    Directory('$dataDir/sessions').createSync(recursive: true);
    final runtime = HarnessRuntime(
      dataDir: dataDir,
      config: config,
      mockDelayMs: mockDelayMs,
      maxRetries: maxRetries,
      retryBaseMs: retryBaseMs,
      timeoutMs: timeoutMs,
    );
    runtime._instantiate(wasmPath);
    final init = runtime.callAbi(
      'abi_init',
      [jsonEncode(runtime.config)],
    );
    final initJson = jsonDecode(init) as Json;
    if (initJson['ok'] != true) {
      throw Exception('abi_init failed: ${initJson['error']}');
    }
    return runtime;
  }

  void _instantiate(String wasmPath) {
    final module = compileWasmModuleSync(File(wasmPath).readAsBytesSync());
    final builder = module.builder();

    builder.addImport(
      'host',
      'emit',
      WasmFunction.voidReturn((int ptr) {
        final raw = readHostBytes(ptr);
        try {
          final frame = EmitFrame.fromJson(jsonDecode(raw) as Json);
          for (final listener in List<EventListener>.of(listeners)) {
            try {
              listener.fn(frame);
            } catch (_) {}
          }
        } catch (_) {}
      }, params: [ValueTy.i32]),
    );
    builder.addImport(
      'host',
      'llm_request',
      WasmFunction((int ptr) {
        final request = readHostBytes(ptr);
        String reply;
        if (cancelled) {
          cancelled = false;
          reply = cancelledChunks();
        } else if (config['mode'] == 'openai') {
          reply = llmRequest(
            request,
            LlmOptions(
              config: config,
              sessionId: currentSessionId,
              dataDir: dataDir,
              cancelled: () {
                final value = cancelled;
                cancelled = false;
                return value;
              },
              maxRetries: maxRetries,
              retryBaseMs: retryBaseMs,
              timeoutMs: timeoutMs,
            ),
          );
        } else {
          if (mockDelayMs > 0) {
            sleep(Duration(milliseconds: mockDelayMs));
          }
          if (cancelled) {
            cancelled = false;
            reply = cancelledChunks();
          } else {
            reply = mockLlm(request);
          }
        }
        // Re-entrant abi_llm_stream_feed deadlocks under wasm_run; the
        // returned record array is authoritative.
        // feedChunks(reply);
        return allocBytes(reply);
      }, params: [ValueTy.i32], results: [ValueTy.i32]),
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
      WasmFunction((int ptr) {
        final id = readHostBytes(ptr);
        final file = File('$dataDir/sessions/$id.jsonl');
        return allocBytes(file.existsSync() ? file.readAsStringSync() : '');
      }, params: [ValueTy.i32], results: [ValueTy.i32]),
    );
    builder.addImport(
      'host',
      'write_session_file',
      WasmFunction.voidReturn((int idPtr, int contentPtr) {
        final id = readHostBytes(idPtr);
        final file = File('$dataDir/sessions/$id.jsonl');
        file.parent.createSync(recursive: true);
        file.writeAsStringSync(readHostBytes(contentPtr));
      }, params: [ValueTy.i32, ValueTy.i32]),
    );
    builder.addImport(
      'host',
      'append_session_file',
      WasmFunction.voidReturn((int idPtr, int contentPtr) {
        final id = readHostBytes(idPtr);
        final file = File('$dataDir/sessions/$id.jsonl');
        file.parent.createSync(recursive: true);
        file.writeAsStringSync(readHostBytes(contentPtr), mode: FileMode.append);
      }, params: [ValueTy.i32, ValueTy.i32]),
    );
    builder.addImport(
      'host',
      'list_session_ids',
      WasmFunction((int _) {
        final dir = Directory('$dataDir/sessions');
        final ids = dir.existsSync()
            ? dir
                .listSync()
                .map((entry) => entry.uri.pathSegments.lastWhere((s) => s.isNotEmpty))
                .where((name) => name.endsWith('.jsonl'))
                .map((name) => name.substring(0, name.length - 6))
                .toList()
            : <String>[];
        return allocBytes(jsonEncode(ids));
      }, params: [ValueTy.i32], results: [ValueTy.i32]),
    );
    builder.addImport(
      'host',
      'remove_session_file',
      WasmFunction.voidReturn((int ptr) {
        final id = readHostBytes(ptr);
        final file = File('$dataDir/sessions/$id.jsonl');
        if (file.existsSync()) file.deleteSync();
      }, params: [ValueTy.i32]),
    );
    builder.addImport(
      'host',
      'decision_request',
      WasmFunction((int ptr) {
        DecisionRequest? request;
        try {
          request = DecisionRequest.fromJson(jsonDecode(readHostBytes(ptr)) as Json);
        } catch (_) {}
        var answer = DecisionAnswer.cancel();
        final handler = decisionHandler;
        if (request != null && handler != null) {
          try {
            answer = handler(request);
          } catch (_) {
            answer = DecisionAnswer.cancel();
          }
        }
        return allocBytes(jsonEncode(answer.toJson()));
      }, params: [ValueTy.i32], results: [ValueTy.i32]),
    );
    builder.addImport(
      'host',
      'exec',
      WasmFunction((int ptr) => allocBytes(exec.exec(readHostBytes(ptr))),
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
  }

  Uint8List get _view => memory.view;

  int _readU32(int offset) =>
      ByteData.sublistView(_view).getUint32(offset, Endian.little);

  String readHostBytes(int ptr) {
    if (ptr == 0) return '';
    final length = _readU32(ptr - 4);
    return utf8.decode(_view.sublist(ptr, ptr + length));
  }

  String readString(int ptr) {
    if (ptr == 0) return '';
    final length = _readU32(ptr - 4);
    final units = <int>[];
    for (var i = 0; i < length; i++) {
      units.add(_view[ptr + i * 2] | (_view[ptr + i * 2 + 1] << 8));
    }
    return String.fromCharCodes(units);
  }

  int allocBytes(String text) {
    final bytes = utf8.encode(text);
    final alloc = instance.getFunction('abi_host_alloc_bytes')!;
    final ptr = alloc([bytes.length]).first as int;
    _view.setRange(ptr, ptr + bytes.length, bytes);
    return ptr;
  }

  int makeString(String text) {
    final ptr = allocBytes(text);
    final convert = instance.getFunction('abi_host_bytes_to_string')!;
    return convert([ptr]).first as int;
  }

  String callAbi(String name, List<String> args) {
    final fn = instance.getFunction(name);
    if (fn == null) throw Exception('missing export: $name');
    final params = args.map(makeString).toList();
    return readString(fn(params).first as int);
  }

  void feedChunks(String chunks) {
    Object? decoded;
    try {
      decoded = jsonDecode(chunks);
    } catch (_) {
      return;
    }
    if (decoded is! List) return;
    final feed = instance.getFunction('abi_llm_stream_feed');
    if (feed == null) return;
    for (final record in decoded) {
      if (record is! Map || !record.containsKey('t')) continue;
      feed([makeString(jsonEncode(record))]);
    }
  }

  void fireEvent(EmitFrame frame) {
    for (final listener in List<EventListener>.of(listeners)) {
      listener.fn(frame);
    }
  }
}
