/// Public facade: typed methods over the harness wasm core.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'attachments.dart';
import 'errors.dart';
import 'runtime.dart';
import 'types.dart';

class HarnessOptions {
  /// Session JSONL files, attachments and the writable skill root.
  final String dataDir;

  /// Override the bundled core (default `core/harness.wasm`).
  final String? wasmPath;

  /// Initial harness config.
  final Config config;

  /// Pause before each mock LLM answer.
  final int mockDelayMs;

  final int maxLlmRetries;
  final int llmRetryBaseMs;
  final int llmTimeoutMs;

  const HarnessOptions({
    this.dataDir = '',
    this.wasmPath,
    this.config = const {},
    this.mockDelayMs = 0,
    this.maxLlmRetries = 3,
    this.llmRetryBaseMs = 500,
    this.llmTimeoutMs = 300000,
  });
}

/// An embedded harness instance.
class HarnessBackend {
  final String dataDir;
  final HarnessRuntime _runtime;
  final Map<String, AttachmentRef> _receipts = {};
  int _receiptSeq = 0;
  StatusInfo? _lastStatus;
  bool _closed = false;

  HarnessBackend._(this.dataDir, this._runtime);

  /// Boots the core and runs abi_init.
  static HarnessBackend start(HarnessOptions options) {
    final dataDir =
        options.dataDir.isEmpty ? '${Directory.systemTemp.path}/dodobit-harness' : options.dataDir;
    final runtime = HarnessRuntime.boot(
      dataDir: dataDir,
      wasmPath: options.wasmPath ?? 'core/harness.wasm',
      config: Map<String, dynamic>.of(options.config),
      mockDelayMs: options.mockDelayMs,
      maxRetries: options.maxLlmRetries,
      retryBaseMs: options.llmRetryBaseMs,
      timeoutMs: options.llmTimeoutMs,
    );
    final backend = HarnessBackend._(dataDir, runtime);
    backend._refreshStatus();
    return backend;
  }

  StatusInfo? lastStatus() => _lastStatus;

  Config get config => Map<String, dynamic>.of(_runtime.config);

  StatusInfo status() => StatusInfo.fromJson(_invokeJson('abi_status', ['']));

  Json setLlmConfig(Config patch) {
    _runtime.config = {..._runtime.config, ...patch};
    return _invokeJson('abi_set_llm_config', [jsonEncode(_runtime.config)]);
  }

  Json setApprovalPolicy(String policy) =>
      _invokeJson('abi_set_approval_policy', [jsonEncode({'policy': policy})]);

  Json setToolMode(String sessionId, String mode) =>
      _invokeJson('abi_set_tool_mode', [sessionId, mode]);

  CreateSessionResult createSession({String cwd = ''}) =>
      CreateSessionResult.fromJson(_invokeJson('abi_create_session', [cwd]));

  List<SessionMeta> listSessions() => (_invoke('abi_list_sessions', ['']) as List)
      .map((entry) => SessionMeta.fromJson((entry as Map).cast<String, dynamic>()))
      .toList();

  List<HarnessEvent> getSessionEvents(String sessionId) =>
      (_invoke('abi_get_session', [sessionId]) as List)
          .map((entry) => HarnessEvent.fromJson((entry as Map).cast<String, dynamic>()))
          .toList();

  TurnResult sendMessage(String sessionId, String text) {
    _runtime.currentSessionId = sessionId;
    return TurnResult.fromJson(_invokeJson('abi_send_message', [sessionId, text]));
  }

  /// Multi-part entry: receipts resolve into durable refs before the call.
  TurnResult sendMessageParts(String sessionId, String text, List<Part> parts) {
    final blocks = <Json>[];
    if (text.isNotEmpty) blocks.add({'type': 'text', 'text': text});
    for (final part in parts) {
      if (part.type == 'text') {
        blocks.add({'type': 'text', 'text': part.text ?? ''});
        continue;
      }
      final receipt = _receipts[part.receiptId];
      if (receipt == null) throw HarnessError('unknown receipt: ${part.receiptId}');
      blocks.add({'type': part.type, 'attachment': receipt.toJson()});
    }
    if (blocks.isEmpty) throw const HarnessError('parts must not be empty');
    _runtime.currentSessionId = sessionId;
    return TurnResult.fromJson(
      _invokeJson('abi_send_message_parts', [sessionId, jsonEncode(blocks)]),
    );
  }

  Json renameSession(String sessionId, String title) =>
      _invokeJson('abi_rename_session', [sessionId, title]);

  Json deleteSession(String sessionId) => _invokeJson('abi_delete_session', [sessionId]);

  ForkResult forkSession(String sessionId, {int? boundary}) => ForkResult.fromJson(
        _invokeJson('abi_fork_session', [sessionId, boundary?.toString() ?? '']),
      );

  Object? compactSession(String sessionId) {
    _runtime.currentSessionId = sessionId;
    return _invoke('abi_compact_session', [sessionId]);
  }

  List<SkillEntry> listSkills({String sessionId = ''}) =>
      (_invoke('abi_list_skills', [sessionId]) as List)
          .map((entry) => SkillEntry.fromJson((entry as Map).cast<String, dynamic>()))
          .toList();

  UploadResult uploadFile(Uint8List bytes, String name, {String? mediaType}) {
    final AttachmentRef reference;
    if (mediaType != null) {
      reference = storeImage(dataDir, bytes, name, mediaType);
    } else {
      reference = storeFile(dataDir, bytes, name).$1;
    }
    _receiptSeq++;
    final receiptId = 'r$_receiptSeq';
    _receipts[receiptId] = reference;
    return UploadResult(receiptId: receiptId, attachment: reference);
  }

  Uint8List getAttachment(String attachmentId, {String? name}) {
    final path = resolveAttachmentPath(dataDir, attachmentId, name);
    if (path == null) throw HarnessError('no such attachment: $attachmentId');
    return File(path).readAsBytesSync();
  }

  List<ReferenceCandidate> listReferences({String? sessionId, String query = ''}) {
    if (sessionId == null) return const [];
    final cwd = listSessions()
        .where((session) => session.id == sessionId)
        .map((session) => session.cwd ?? '')
        .firstOrNull;
    if (cwd == null || cwd.isEmpty) return const [];
    return _runtime.exec.listReferences(cwd, query, 50);
  }

  /// Registers an event listener; the returned function unsubscribes.
  void Function() onEvent(void Function(EmitFrame) listener) {
    final id = _runtime.nextListener++;
    final entry = EventListener(id, listener);
    _runtime.listeners.add(entry);
    return () => _runtime.listeners.removeWhere((candidate) => candidate.id == id);
  }

  /// Registers the approval/question handler (one at a time). It runs
  /// synchronously on the wasm call stack, so it must return an answer
  /// immediately and must not re-enter the backend.
  void Function() onDecision(DecisionAnswer Function(DecisionRequest) handler) {
    _runtime.decisionHandler = handler;
    return () => _runtime.decisionHandler = null;
  }

  /// Sets the flag the LLM seam checks at its next dispatch boundary.
  void cancel() => _runtime.cancelled = true;

  /// Stops the backend and reaps background jobs.
  void close() {
    if (_closed) return;
    _closed = true;
    _runtime.exec.dispose();
  }

  dynamic _invoke(String function, List<String> args) {
    if (_closed) throw const HarnessError('backend closed');
    final data = _unwrap(_runtime.callAbi(function, args));
    if (function != 'abi_status') _refreshStatus();
    return data;
  }

  Json _invokeJson(String function, List<String> args) {
    final data = _invoke(function, args);
    if (data is Map) return data.cast<String, dynamic>();
    return {'value': data};
  }

  void _refreshStatus() {
    try {
      final envelope = jsonDecode(_runtime.callAbi('abi_status', [''])) as Json;
      if (envelope['ok'] == true && envelope['data'] is Map) {
        _lastStatus = StatusInfo.fromJson((envelope['data'] as Map).cast<String, dynamic>());
      }
    } catch (_) {}
  }

  dynamic _unwrap(String text) {
    Json envelope;
    try {
      envelope = jsonDecode(text) as Json;
    } catch (_) {
      throw HarnessError('invalid ABI response: $text');
    }
    if (envelope['ok'] == true) return envelope['data'];
    final error = envelope['error'];
    throw HarnessError(error is String ? error : '$error');
  }
}

extension _FirstOrNull<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
