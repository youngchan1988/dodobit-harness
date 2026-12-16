import 'dart:io';
import 'dart:typed_data';

import 'package:dodobit_harness_backend/dodobit_harness_backend.dart';
import 'package:test/test.dart';

void main() {
  setUpAll(() async {
    await initHarnessRuntime();
  });

  // Interface parity: every public operation is callable with its documented
  // shape. Removing or changing a facade method breaks this test.
  test('facade exposes all operations', () {
    final backend = HarnessBackend.start(HarnessOptions(
      dataDir: Directory.systemTemp.createTempSync('dodobit-dart-interface-').path,
    ));

    // system
    backend.status();
    backend.lastStatus();
    backend.config;
    backend.setLlmConfig({'model': 'mock-chat'});
    backend.setApprovalPolicy('never');

    // sessions
    final session = backend.createSession();
    backend.setToolMode(session.sessionId, 'native');
    backend.listSessions();
    backend.getSessionEvents(session.sessionId);
    backend.sendMessage(session.sessionId, 'hello');
    backend.sendMessageParts(session.sessionId, 'text', [Part.text('inline')]);
    backend.renameSession(session.sessionId, 'title');
    backend.forkSession(session.sessionId);
    backend.compactSession(session.sessionId);
    backend.listSkills();

    // uploads / references
    final upload = backend.uploadFile(Uint8List.fromList([1, 2, 3]), 'f.bin');
    backend.getAttachment(upload.attachment.attachmentId, name: 'f.bin');
    backend.listReferences(sessionId: session.sessionId);

    // live surfaces
    final unsubscribeEvents = backend.onEvent((_) {});
    final unsubscribeDecisions = backend.onDecision((_) => DecisionAnswer.cancel());
    backend.cancel();
    unsubscribeEvents();
    unsubscribeDecisions();

    backend.deleteSession(session.sessionId);
    backend.close();
  });
}
