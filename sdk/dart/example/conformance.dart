// Conformance runner (sdk/CONTRACT.md §4): drives a live harness host
// (mock LLM) through the shared scenario. Env: HARNESS_SERVICE_URL.

import 'dart:convert';
import 'dart:io';

import 'package:dodobit_harness_client/dodobit_harness_client.dart';

Future<void> main() async {
  final baseUrl = Platform.environment['HARNESS_SERVICE_URL'];
  if (baseUrl == null || baseUrl.isEmpty) {
    stderr.writeln(
        'HARNESS_SERVICE_URL is required (e.g. http://127.0.0.1:31080)');
    exit(2);
  }

  final failures = <String>[];
  final client = HarnessClient(baseUrl);

  void assertCheck(bool condition, String message) {
    if (condition) {
      stdout.writeln('ok: $message');
    } else {
      failures.add(message);
      stderr.writeln('FAIL: $message');
    }
  }

  String frameText(Object? frame) => frame == null ? '' : jsonEncode(frame);

  String eventKind(Object? event) {
    if (event is Map) {
      final type = event['type'] ?? event['eventType'] ?? '';
      return '$type';
    }
    return '';
  }

  String eventType(HarnessFrame frame) => eventKind(frame['event']);

  // 1. health + status (health() returns the unwrapped status fields)
  final health = await client.health();
  final sessions = health['sessions'];
  assertCheck(
    health['initialized'] == true && sessions is num && sessions >= 0,
    'health reports the harness status (${jsonEncode(health)})',
  );
  final status = await client.status();
  assertCheck(frameText(status).isNotEmpty, 'status answers with payload');

  // 2. config + policy
  final config = await client.getConfig();
  assertCheck(
    config['mode'] == 'mock',
    'config reports mock mode (${config['mode']})',
  );
  // Toggle the policy and land on "ask" — the decision steps below rely on the
  // approval gate being active.
  await client.setPolicy('ask');
  await client.setPolicy('never');
  await client.setPolicy('ask');
  stdout.writeln('ok: policy toggled ask → never → ask');

  // 3. websocket: hello + ping/pong
  final stream = await HarnessStream.connect(
      '${baseUrl.replaceFirst(RegExp('^http'), 'ws')}/ws');
  try {
    final hello = await stream.waitFor((frame) => frame['type'] == 'hello',
        timeoutMs: 5000);
    assertCheck(
        hello['mode'] == 'mock', 'hello frame received (${frameText(hello)})');
    await stream.ping(timeoutMs: 5000);
    stdout.writeln('ok: ping answered with pong');

    // 4. session on a seeded workspace
    final workspaceDir = await Directory.systemTemp.createTemp('dodobit-sdk-');
    final workspace = workspaceDir.path;
    File('$workspace/notes.txt')
        .writeAsStringSync('hello world\nsecond line\n');
    final created = await client.createSession(workspace);
    final sessionId = '${created['sessionId'] ?? ''}';
    assertCheck(sessionId.isNotEmpty, 'session created ($sessionId)');

    // 5. message turn with live WS streaming
    await client.sendMessage(sessionId, '你好 adapter');
    await stream.waitFor(
      (frame) =>
          frame['type'] == 'session-event' &&
          frame['sessionId'] == sessionId &&
          eventType(frame) == 'turn/start',
      timeoutMs: 8000,
    );
    final assistant = await stream.waitFor(
      (frame) =>
          frame['type'] == 'session-event' &&
          frame['sessionId'] == sessionId &&
          eventType(frame) == 'assistant/message' &&
          frameText(frame).contains('echo: 你好 adapter'),
      timeoutMs: 8000,
    );
    assertCheck(
      frameText(assistant).contains('你好 adapter'),
      'assistant echo streamed over WS',
    );
    await stream.waitFor(
      (frame) =>
          frame['type'] == 'session-event' &&
          frame['sessionId'] == sessionId &&
          eventType(frame) == 'turn/end',
      timeoutMs: 8000,
    );
    stdout.writeln(
        'ok: turn lifecycle streamed (turn/start → assistant/message → turn/end)');
    final events = await client.getSessionEvents(sessionId);
    final eventTypes = events.map((event) => eventKind(event)).toList();
    assertCheck(
      eventTypes.contains('user/message') &&
          eventTypes.contains('assistant/message'),
      'durable events recorded (${eventTypes.join(',')})',
    );

    // 6. uploads + parts + attachment read-back
    final tinyPng = base64.decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
    );
    final fileReceipt = await client.uploadFile(
      utf8.encode('attachment file body'),
      'notes-upload.txt',
      sessionId: sessionId,
    );
    final imageReceipt = await client.uploadFile(
      tinyPng,
      'pixel.png',
      sessionId: sessionId,
      mediaType: 'image/png',
    );
    final fileRef = fileReceipt['attachment'] as Map<String, dynamic>;
    final imageRef = imageReceipt['attachment'] as Map<String, dynamic>;
    assertCheck(
      fileReceipt['receiptId'] is String &&
          fileRef['name'] == 'notes-upload.txt',
      'file upload receipt (${jsonEncode(fileReceipt)})',
    );
    assertCheck(
      imageRef['mediaType'] == 'image/png',
      'image upload staged as png (${jsonEncode(imageReceipt)})',
    );
    await client.sendMessageParts(sessionId, '看这张图', [
      {'type': 'text', 'text': '看这张图'},
      {'type': 'image', 'receiptId': '${imageReceipt['receiptId']}'},
      {'type': 'file', 'receiptId': '${fileReceipt['receiptId']}'},
    ]);
    await stream.waitFor(
      (frame) =>
          frame['type'] == 'session-event' &&
          frame['sessionId'] == sessionId &&
          eventType(frame) == 'turn/end',
      timeoutMs: 8000,
    );
    final partsEvents = await client.getSessionEvents(sessionId);
    Map<String, dynamic>? userParts;
    for (final event in partsEvents) {
      if (event is Map<String, dynamic> &&
          event['type'] == 'user/message' &&
          jsonEncode(event).contains('${imageRef['attachmentId']}')) {
        userParts = event;
      }
    }
    assertCheck(
      userParts != null && jsonEncode(userParts).contains('notes-upload.txt'),
      'durable parts event carries both attachment refs',
    );
    final roundTrip = await client.getAttachment('${imageRef['attachmentId']}');
    assertCheck(
      List<int>.from(roundTrip).join(',') == tinyPng.join(','),
      'attachment read-back round-trips the bytes',
    );

    // 7. rename reflected in the listing + session/title frame
    await client.renameSession(sessionId, '适配器会话');
    final listed = await client.listSessions();
    Map<String, dynamic>? renamedRow;
    for (final row in listed) {
      if (row is Map<String, dynamic> && row['id'] == sessionId)
        renamedRow = row;
    }
    assertCheck(
      renamedRow != null && renamedRow['title'] == '适配器会话',
      'listing shows the renamed title (${renamedRow == null ? 'missing' : jsonEncode(renamedRow)})',
    );
    await stream.waitFor(
      (frame) =>
          frame['type'] == 'session-event' &&
          eventType(frame) == 'session/title',
      timeoutMs: 8000,
    );
    stdout.writeln('ok: rename streamed as session/title');

    // 8. tool mode — the presentation is a per-session composition choice, so
    // switching back on the same session refuses; a fresh session takes native.
    await client.setToolMode(sessionId, 'ptc');
    final nativeSession = await client.createSession('');
    await client.setToolMode('${nativeSession['sessionId']}', 'native');
    stdout.writeln('ok: tool-mode ptc set; a fresh session takes native');

    // 9. references
    final allRefs = await client.listReferences(sessionId, '');
    final refPaths = allRefs.map((ref) => '${(ref as Map)['path']}').toList();
    assertCheck(
      refPaths.contains('notes.txt'),
      'references list the seeded file (${refPaths.join(',')})',
    );
    final filtered = await client.listReferences(sessionId, 'notes');
    assertCheck(
      filtered.length >= 1 &&
          filtered.every((ref) => '${(ref as Map)['path']}'.contains('notes')),
      'reference query filters (${jsonEncode(filtered)})',
    );

    // 10. skills: create → catalog → delete
    final createdSkill = await client.createSkill(
      name: 'sdk-greeter',
      description: 'Says hello from the sdk conformance run',
    );
    assertCheck(
      createdSkill['ok'] != false,
      'skill created (${jsonEncode(createdSkill)})',
    );
    final catalog = await client.listSkills(sessionId);
    assertCheck(
      catalog.any((skill) =>
          skill is Map<String, dynamic> && skill['name'] == 'sdk-greeter'),
      'created skill appears in the catalog',
    );
    final managed = await client.listManagedSkills();
    assertCheck(jsonEncode(managed).contains('sdk-greeter'),
        'managed browse list sees the skill');
    await client.deleteSkill('sdk-greeter');
    final catalogAfter = await client.listSkills(sessionId);
    assertCheck(
      !catalogAfter.any((skill) =>
          skill is Map<String, dynamic> && skill['name'] == 'sdk-greeter'),
      'deleted skill leaves the catalog',
    );

    // 11. workspaces — a session joins a workspace account at creation time
    // (same cwd), so the workspace must exist before the member session.
    final workspaceCreated = await client.createWorkspace(workspace);
    final workspaceRow = workspaceCreated['workspace'] as Map<String, dynamic>;
    final workspaceId = '${workspaceRow['id'] ?? ''}';
    assertCheck(
      workspaceId.isNotEmpty,
      'workspace created (${jsonEncode(workspaceCreated)})',
    );
    await client.renameWorkspace(workspaceId, 'SDK 工作区');
    final memberSession = await client.createSession(workspace);
    final memberSessionId = '${memberSession['sessionId'] ?? ''}';
    await client.insertSessionBefore(workspaceId, memberSessionId);
    await client.reorderWorkspace(workspaceId);
    final workspaces = await client.listWorkspaces();
    final workspacesJson = jsonEncode(workspaces);
    assertCheck(
      workspacesJson.contains('SDK 工作区') &&
          workspacesJson.contains(memberSessionId),
      'workspace rename + session membership visible in the listing',
    );
    await client.deleteWorkspace(workspaceId);
    stdout.writeln('ok: workspace lifecycle complete');

    // 12. fork
    final forked = await client.forkSession(sessionId);
    final childId = '${forked['sessionId'] ?? ''}';
    assertCheck(
      childId.isNotEmpty && childId != sessionId,
      'session forked ($childId)',
    );
    final childEvents = await client.getSessionEvents(childId);
    assertCheck(
      childEvents.any((event) =>
          event is Map<String, dynamic> && event['type'] == 'user/message'),
      'forked child inherits the conversation prefix',
    );

    // 13. decisions: approval allow + reject. Runs on a fresh native-mode
    // session (the ptc presentation from step 8 never reaches host_echo). Note
    // decision-request frames carry no usable sessionId (""), so no filtering.
    final decisionSession = await client.createSession('');
    final decisionId = '${decisionSession['sessionId'] ?? ''}';
    Future<HarnessFrame> nextDecision(int fromIndex) => stream.waitFor(
          (frame) => frame['type'] == 'decision-request',
          timeoutMs: 15000,
          fromIndex: fromIndex,
        );
    var cursor = stream.frames.length;
    final allowRun = client.sendMessage(decisionId, '/run 审批回声');
    final approval = await nextDecision(cursor);
    final approvalBody = approval['body'];
    assertCheck(
      approval['kind'] == 'approval' &&
          approvalBody is Map &&
          approvalBody['toolName'] == 'host_echo',
      'approval decision requested (${frameText(approval)})',
    );
    await client.answerDecision('${approval['id']}', {'action': 'allow'});
    final allowResult = await allowRun;
    assertCheck(
      allowResult['ok'] != false,
      'approved turn completed (${jsonEncode(allowResult)})',
    );
    await stream.waitFor(
      (frame) =>
          frame['type'] == 'session-event' &&
          frame['sessionId'] == decisionId &&
          eventType(frame) == 'assistant/message' &&
          frameText(frame).contains('审批回声'),
      timeoutMs: 8000,
    );
    stdout.writeln('ok: approval allow flow completed');
    cursor = stream.frames.length;
    final rejectRun = client.sendMessage(decisionId, '/run 不要通过');
    final rejection = await nextDecision(cursor);
    assertCheck(rejection['kind'] == 'approval', 'second approval requested');
    await client.answerDecision('${rejection['id']}', {'action': 'reject'});
    final rejectResult = await rejectRun;
    assertCheck(rejectResult['ok'] != false, 'rejected turn still completes');
    await stream.waitFor(
      (frame) =>
          frame['type'] == 'session-event' &&
          frame['sessionId'] == decisionId &&
          eventType(frame) == 'assistant/message' &&
          frameText(frame).contains('tool:'),
      timeoutMs: 8000,
    );
    stdout.writeln('ok: approval reject flow completed');

    // 14. cancel mid-turn
    cursor = stream.frames.length;
    final cancelledRun = client.sendMessage(decisionId, '别跑完');
    await stream.waitFor(
      (frame) =>
          frame['type'] == 'session-event' &&
          frame['sessionId'] == decisionId &&
          eventType(frame) == 'turn/start',
      timeoutMs: 8000,
    );
    await client.cancelSession(decisionId);
    final cancelledResult = await cancelledRun;
    assertCheck(cancelledResult['ok'] != false, 'cancelled call returns ok');
    final cancelEvents = await client.getSessionEvents(decisionId);
    Map<String, dynamic>? lastTurnEnd;
    for (final event in cancelEvents.reversed) {
      if (event is Map<String, dynamic> && eventKind(event) == 'turn/end') {
        lastTurnEnd = event;
        break;
      }
    }
    assertCheck(
      lastTurnEnd != null && jsonEncode(lastTurnEnd).contains('cancelled'),
      'cancelled turn surfaces the abort (${lastTurnEnd == null ? 'none' : jsonEncode(lastTurnEnd)})',
    );

    // 15. delete
    await client.deleteSession(sessionId);
    final listedAfterDelete = await client.listSessions();
    assertCheck(
      !listedAfterDelete
          .any((row) => row is Map<String, dynamic> && row['id'] == sessionId),
      'deleted session gone from the listing',
    );
    await stream.waitFor(
      (frame) =>
          frame['type'] == 'session-deleted' && frame['sessionId'] == sessionId,
      timeoutMs: 5000,
    );
    stdout.writeln('ok: delete broadcast received');

    // 16. remaining listings
    final dynamic plugins = await client.listPlugins();
    assertCheck(plugins is List, 'plugins listing ok');
    final mcp = await client.listMcpServers();
    assertCheck(mcp['servers'] is List, 'mcp listing ok');
    final market = await client.listMarketIndexes();
    assertCheck(market['indexes'] is List, 'market indexes listing ok');
    stdout.writeln('ok: plugin/mcp/market listings answer');

    // 17. providers + endpoint probe failure path
    final providers = await client.listProviders();
    assertCheck(providers['providers'] is List, 'providers listing ok');
    await client.updateProviders([
      {
        'op': 'set',
        'route': 'sdk-conformance',
        'profile': {'baseUrl': 'https://sdk.example/v1'},
      },
    ]);
    final providersAfterSet = await client.listProviders();
    assertCheck(
      jsonEncode(providersAfterSet).contains('sdk-conformance'),
      'provider profile stored',
    );
    await client.updateProviders([
      {'op': 'unset', 'route': 'sdk-conformance'},
    ]);
    final providersAfterUnset = await client.listProviders();
    assertCheck(
      !jsonEncode(providersAfterUnset).contains('sdk-conformance'),
      'provider profile removed',
    );
    var probeError = '';
    try {
      await client.endpointModels(baseURL: 'http://127.0.0.1:1');
    } on HarnessError catch (error) {
      probeError = error.message;
    }
    assertCheck(
      probeError.contains('could not reach'),
      'unreachable endpoint probe fails ($probeError)',
    );
    stdout.writeln('ok: providers + endpoint probe behavior verified');
  } finally {
    stream.close();
    await stdout.flush();
    await stderr.flush();
  }

  if (failures.isNotEmpty) {
    stderr.writeln('');
    stderr.writeln('${failures.length} conformance failure(s):');
    for (final failure in failures) {
      stderr.writeln(' - $failure');
    }
    await stderr.flush();
    exit(1);
  }
  stdout.writeln('');
  stdout.writeln('conformance: all checks passed');
}
