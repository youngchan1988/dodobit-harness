/// Typed Dart interfaces over the dodobit harness wasm core.
///
/// ```dart
/// final backend = HarnessBackend.start(const HarnessOptions(dataDir: './.dodobit-data'));
/// final unsubscribe = backend.onEvent((frame) => print(frame));
/// final session = backend.createSession();
/// final turn = backend.sendMessage(session.sessionId, '你好 harness');
/// backend.close();
/// ```
library;

export 'src/attachments.dart'
    show resolveAttachmentPath, resolveForRequest, resolveRequestAttachments, sniffImageMediaType;
export 'src/backend.dart';
export 'src/errors.dart';
export 'src/runtime.dart' show initHarnessRuntime;
export 'src/types.dart';
