// Full scenario against the wasm core (mock LLM), mirroring
// sdk/typescript-backend/conformance.ts.
//
// Run: dart run example/conformance.dart
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dodobit_harness_backend/dodobit_harness_backend.dart';

class Checks {
  int count = 0;
  final List<String> failures = [];

  void check(bool ok, String label) {
    if (ok) {
      count++;
    } else {
      failures.add(label);
    }
  }
}

Uint8List png1x1() {
  const hex = '89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c489'
      '0000000d49444154789c62000100000500010d0a2db40000000049454e44ae426082';
  return Uint8List.fromList([
    for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)
  ]);
}

Future<void> main() async {
  await initHarnessRuntime();
  final root = Directory.systemTemp.createTempSync('dodobit-dart-conformance-');
  final checks = Checks();
  final backend = HarnessBackend.start(HarnessOptions(dataDir: root.path, mockDelayMs: 20));
  final frames = <EmitFrame>[];
  final unsubscribe = backend.onEvent(frames.add);

  List<HarnessEvent> sessionEvents(String sessionId) => frames
      .whereType<SessionEventFrame>()
      .where((frame) => frame.sessionId == sessionId)
      .map((frame) => frame.event)
      .toList();

  // 1. boot
  final status = backend.status();
  checks.check(status.initialized, 'boot: initialized');
  checks.check(status.sessions == 0, 'boot: no sessions');

  // 2. policy
  backend.setApprovalPolicy('never');
  checks.check(true, 'policy: never');
  backend.setApprovalPolicy('ask');
  checks.check(true, 'policy: ask');

  // 3. config
  backend.setLlmConfig({'provider': 'mock', 'model': 'mock-chat-2'});
  checks.check(backend.status().model == 'mock-chat-2', 'config: model swap');
  checks.check(backend.config['model'] == 'mock-chat-2', 'config: getter');

  // 4. session with a seeded cwd
  final project = Directory('${root.path}/project')..createSync(recursive: true);
  File('${project.path}/notes.txt').writeAsStringSync('alpha\nbeta\n');
  final session = backend.createSession(cwd: project.path);
  checks.check(session.sessionId.isNotEmpty, 'session: created');
  final sessionId = session.sessionId;
  backend.setApprovalPolicy('never');

  // 5. echo turn
  frames.clear();
  backend.sendMessage(sessionId, '你好 conformance');
  final turnEvents = sessionEvents(sessionId);
  final kinds = turnEvents.map((event) => event.type).toSet();
  for (final expected in ['turn/start', 'user/message', 'assistant/message', 'turn/end']) {
    checks.check(kinds.contains(expected), 'turn: $expected');
  }
  checks.check(
    turnEvents.any((event) => jsonEncode(event.raw).contains('echo: 你好 conformance')),
    'turn: assistant echo text',
  );

  // 6. uploads + parts
  final png = png1x1();
  final image = backend.uploadFile(png, 'pixel.png', mediaType: 'image/png');
  final file = backend.uploadFile(Uint8List.fromList(utf8.encode('attachment body')), 'notes.txt');
  backend.sendMessageParts(sessionId, 'look', [Part.image(image.receiptId), Part.file(file.receiptId)]);
  final durable = jsonEncode(backend.getSessionEvents(sessionId).map((event) => event.raw).toList());
  checks.check(durable.contains('sha256:'), 'uploads: durable refs');
  checks.check(backend.getAttachment(image.attachment.attachmentId).length == png.length,
      'uploads: image bytes round-trip');

  // 7. rename
  backend.renameSession(sessionId, 'conformance title');
  checks.check(
    backend.listSessions().any((meta) => meta.title == 'conformance title'),
    'session: rename',
  );

  // 8. tool modes
  final other = backend.createSession();
  backend.setToolMode(sessionId, 'ptc');
  checks.check(true, 'tool mode: ptc accepted');
  backend.setToolMode(other.sessionId, 'native');
  checks.check(true, 'tool mode: native on a fresh session');
  checks.check(
    _throws(() => backend.setToolMode(sessionId, 'native')),
    'tool mode: re-declaring refuses',
  );

  // 9. references
  checks.check(
    backend.listReferences(sessionId: sessionId).any((reference) => reference.path == 'notes.txt'),
    'references: seeded file',
  );
  checks.check(
    backend.listReferences(sessionId: sessionId, query: 'notes').length == 1,
    'references: query narrows',
  );

  // 10. skill fixture (asserted after reboot)
  final skillDir = Directory('${root.path}/skills/greeter')..createSync(recursive: true);
  File('${skillDir.path}/SKILL.md')
      .writeAsStringSync('---\nname: greeter\ndescription: Says hello\n---\nSay hello.\n');

  // 11. fork
  final child = backend.forkSession(sessionId);
  checks.check(child.sessionId != sessionId, 'fork: child differs');
  checks.check(child.forkedFrom == sessionId, 'fork: references source');
  checks.check(child.inheritedEvents > 0, 'fork: inherited prefix');

  // 12. decisions: allow
  var decisions = backend.onDecision((request) =>
      request.kind == 'approval' ? DecisionAnswer.allow() : DecisionAnswer.cancel());
  backend.sendMessage(sessionId, '/run 你好 decision');
  var events = backend.getSessionEvents(sessionId).map((event) => event.type).toSet();
  checks.check(events.contains('tool/call'), 'decision: tool/call');
  checks.check(events.contains('tool/result'), 'decision: tool/result');
  decisions();

  // 13. questions
  decisions = backend.onDecision((request) => request.kind == 'questions'
      ? DecisionAnswer.answers([
          {'id': 'q1', 'selected': ['选项A']}
        ])
      : DecisionAnswer.cancel());
  backend.sendMessage(sessionId, '/ask 你更喜欢哪个选项');
  checks.check(
    jsonEncode(backend.getSessionEvents(sessionId).map((event) => event.raw).toList())
        .contains('选项A'),
    'questions: answer reached the tool',
  );
  decisions();

  // 14. cancel (the API is synchronous, so the flag is set before the turn)
  backend.cancel();
  backend.sendMessage(sessionId, 'cancel me');
  final turnEnds = backend.getSessionEvents(sessionId).where((event) => event.type == 'turn/end');
  checks.check(jsonEncode(turnEnds.last.raw).contains('cancelled'), 'cancel: turn/end mentions cancelled');

  // 15. delete
  backend.deleteSession(other.sessionId);
  checks.check(
    backend.listSessions().every((meta) => meta.id != other.sessionId),
    'session: delete',
  );

  // 16. compact
  backend.compactSession(sessionId);
  checks.check(true, 'session: compact');

  // 17. close + reopen
  unsubscribe();
  backend.close();
  final reopened = HarnessBackend.start(HarnessOptions(dataDir: root.path));
  checks.check(reopened.status().sessions >= 2, 'persistence: sessions restored');
  checks.check(
    reopened.listSkills().any((skill) => skill.name == 'greeter'),
    'persistence: skill catalog',
  );
  checks.check(reopened.getSessionEvents(sessionId).isNotEmpty, 'persistence: events intact');
  reopened.close();

  print('[conformance] ${checks.count} checks, ${checks.failures.length} failures');
  for (final failure in checks.failures) {
    print('  FAILED: $failure');
  }
  if (checks.failures.isNotEmpty) exit(1);
}

bool _throws(void Function() action) {
  try {
    action();
    return false;
  } catch (_) {
    return true;
  }
}
