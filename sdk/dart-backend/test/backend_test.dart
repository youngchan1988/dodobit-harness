import 'dart:convert';
import 'dart:io';

import 'package:dodobit_harness_backend/dodobit_harness_backend.dart';
import 'package:test/test.dart';

HarnessBackend startBackend({String? dataDir, int mockDelayMs = 0}) {
  final dir = dataDir ?? Directory.systemTemp.createTempSync('dodobit-dart-test-').path;
  final backend = HarnessBackend.start(HarnessOptions(dataDir: dir, mockDelayMs: mockDelayMs));
  addTearDown(backend.close);
  return backend;
}

void main() {
  setUpAll(() async {
    await initHarnessRuntime();
  });

  test('boot and status', () {
    final backend = startBackend();
    final status = backend.status();
    expect(status.initialized, isTrue);
    expect(status.sessions, 0);
    expect(backend.lastStatus(), isNotNull);
  });

  test('echo turn streams events', () {
    final backend = startBackend(mockDelayMs: 10);
    final frames = <EmitFrame>[];
    final unsubscribe = backend.onEvent(frames.add);
    addTearDown(unsubscribe);

    final session = backend.createSession();
    final turn = backend.sendMessage(session.sessionId, '你好 harness');
    expect(turn.status, isNotEmpty);

    final events = backend.getSessionEvents(session.sessionId);
    final kinds = events.map((event) => event.type).toSet();
    for (final expected in ['turn/start', 'user/message', 'assistant/message', 'turn/end']) {
      expect(kinds, contains(expected));
    }
    final streamed = frames.any((frame) =>
        frame is AgentNotificationFrame && frame.notification.name == 'assistant-stream');
    expect(streamed, isTrue);
  });

  test('approval decision completes turn', () {
    final backend = startBackend();
    final unsubscribe = backend.onDecision((request) =>
        request.kind == 'approval' ? DecisionAnswer.allow() : DecisionAnswer.cancel());
    addTearDown(unsubscribe);

    final session = backend.createSession();
    backend.sendMessage(session.sessionId, '/run 你好 decision');
    final events = backend.getSessionEvents(session.sessionId);
    final kinds = events.map((event) => event.type).toSet();
    expect(kinds, contains('tool/call'));
    expect(kinds, contains('tool/result'));
  });

  test('sessions list rename delete', () {
    final backend = startBackend();
    final session = backend.createSession();
    backend.sendMessage(session.sessionId, 'first message');
    expect(backend.listSessions().single.id, session.sessionId);
    backend.renameSession(session.sessionId, '标题');
    expect(backend.listSessions().single.title, '标题');
    backend.deleteSession(session.sessionId);
    expect(backend.listSessions(), isEmpty);
  });

  test('fork and compact', () {
    final backend = startBackend();
    final session = backend.createSession();
    backend.sendMessage(session.sessionId, 'parent turn');
    final child = backend.forkSession(session.sessionId);
    expect(child.sessionId, isNot(session.sessionId));
    expect(child.forkedFrom, session.sessionId);
    expect(child.inheritedEvents, greaterThan(0));
    expect(backend.compactSession(session.sessionId), isNotNull);
  });

  test('persistence reopen', () {
    final dataDir = Directory.systemTemp.createTempSync('dodobit-dart-reopen-').path;
    final first = HarnessBackend.start(HarnessOptions(dataDir: dataDir));
    final session = first.createSession();
    first.sendMessage(session.sessionId, 'durable message');
    first.close();

    final second = HarnessBackend.start(HarnessOptions(dataDir: dataDir));
    addTearDown(second.close);
    final sessions = second.listSessions();
    expect(sessions.single.id, session.sessionId);
    expect(second.getSessionEvents(session.sessionId), isNotEmpty);
  });

  test('cancel ends the turn', () {
    final backend = startBackend();
    final session = backend.createSession();
    backend.cancel();
    backend.sendMessage(session.sessionId, 'cancel me');
    final events = backend.getSessionEvents(session.sessionId);
    final turnEnds = events.where((event) => event.type == 'turn/end').toList();
    expect(turnEnds, isNotEmpty);
    expect(jsonEncode(turnEnds.last.raw), contains('cancelled'));
  });

  test('set llm config', () {
    final backend = startBackend();
    backend.setLlmConfig({'provider': 'deepseek', 'model': 'mock-chat-2'});
    expect(backend.status().model, 'mock-chat-2');
    expect(backend.config['model'], 'mock-chat-2');
  });

  test('close rejects later calls', () {
    final backend = startBackend();
    backend.close();
    backend.close();
    expect(() => backend.status(), throwsA(isA<HarnessError>()));
  });

  test('envelope error is a HarnessError', () {
    final backend = startBackend();
    expect(() => backend.sendMessage('nope', 'hi'), throwsA(isA<HarnessError>()));
  });
}
