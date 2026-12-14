// Cross-backend interop: reopen a data dir written by another backend.
// Usage: dart run example/interop.dart <dataDir> <write|check>
import 'dart:io';

import 'package:dodobit_harness_backend/dodobit_harness_backend.dart';

Future<void> main(List<String> args) async {
  await initHarnessRuntime();
  final dataDir = args[0];
  final mode = args[1];
  final backend = HarnessBackend.start(HarnessOptions(dataDir: dataDir));
  switch (mode) {
    case 'write':
      final session = backend.createSession();
      backend.sendMessage(session.sessionId, 'cross-backend interop');
      print(session.sessionId);
    case 'check':
      final sessions = backend.listSessions();
      if (sessions.isEmpty) throw StateError('no sessions restored');
      final events = backend.getSessionEvents(sessions.first.id);
      if (!events.any((event) => event.type == 'user/message')) {
        throw StateError('no user/message restored');
      }
      print('ok: ${sessions.length} sessions, ${events.length} events');
    default:
      throw ArgumentError('unknown mode $mode');
  }
  backend.close();
}
