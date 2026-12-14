import 'dart:io';

import 'package:dodobit_harness_backend/dodobit_harness_backend.dart';
import 'package:test/test.dart';

class ToolFixture {
  final HarnessBackend backend;
  final List<EmitFrame> frames;
  final String sessionId;
  final String cwd;
  final void Function() _unsubscribe;

  ToolFixture(this.backend, this.sessionId, this.cwd, this.frames, this._unsubscribe);

  List<String> turn(String text) {
    final before = _toolTexts().length;
    backend.sendMessage(sessionId, text);
    return _toolTexts().sublist(before);
  }

  List<String> _toolTexts() => frames
      .whereType<SessionEventFrame>()
      .where((frame) => frame.event.type == 'tool/result')
      .map((frame) {
        final data = frame.event.data;
        if (data is! Map) return '';
        final message = data['message'];
        if (message is! Map) return '';
        final content = message['content'];
        if (content is! List) return '';
        return content
            .whereType<Map>()
            .map((block) => (block['text'] as String?) ?? '')
            .join();
      })
      .toList();

  void dispose() => _unsubscribe();
}

ToolFixture toolFixture() {
  final workDir = Directory.systemTemp.createTempSync('dodobit-dart-work-');
  File('${workDir.path}/notes.txt').writeAsStringSync('alpha\nbeta\n');
  final backend = HarnessBackend.start(HarnessOptions(
    dataDir: Directory.systemTemp.createTempSync('dodobit-dart-data-').path,
  ));
  addTearDown(backend.close);
  backend.setApprovalPolicy('never');
  final frames = <EmitFrame>[];
  final unsubscribe = backend.onEvent(frames.add);
  addTearDown(unsubscribe);
  final session = backend.createSession(cwd: workDir.path);
  return ToolFixture(backend, session.sessionId, workDir.path, frames, unsubscribe);
}

void main() {
  setUpAll(() async {
    await initHarnessRuntime();
  });

  test('shell runs command', () {
    final fixture = toolFixture();
    expect(fixture.turn('/sh echo hi').join('\n'), contains('hi'));
  });

  test('read returns lines', () {
    final fixture = toolFixture();
    final text = fixture.turn('/read notes.txt').join('\n');
    expect(text, contains('alpha'));
    expect(text, contains('beta'));
  });

  test('write edit and observation policy', () {
    final fixture = toolFixture();
    fixture.turn('/write fresh.txt :: hello world');
    expect(File('${fixture.cwd}/fresh.txt').readAsStringSync(), 'hello world');
    fixture.turn('/read fresh.txt');
    fixture.turn('/edit fresh.txt :: hello :: goodbye');
    expect(File('${fixture.cwd}/fresh.txt').readAsStringSync(), 'goodbye world');

    File('${fixture.cwd}/existing.txt').writeAsStringSync('old\n');
    final refused = fixture.turn('/write existing.txt :: new').join('\n');
    expect(refused.contains('read before writing') || refused.contains('must be read'), isTrue,
        reason: refused);
    fixture.turn('/read existing.txt');
    fixture.turn('/write existing.txt :: new');
    expect(File('${fixture.cwd}/existing.txt').readAsStringSync(), 'new');
  });

  test('glob and grep', () {
    final fixture = toolFixture();
    expect(fixture.turn('/glob *.txt').join('\n'), contains('notes.txt'));
    final grepped = fixture.turn('/grep alpha').join('\n');
    expect(grepped, contains('notes.txt'));
    expect(grepped, contains('alpha'));
  });

  test('background jobs spawn read kill', () {
    final fixture = toolFixture();
    final spawned = fixture.turn('/shb sleep 5').join('\n');
    final jobId = spawned.trim().split(RegExp(r'\s+')).last;
    expect(jobId, isNotEmpty);
    expect(fixture.turn('/joblist').join('\n'), contains(jobId));
    expect(fixture.turn('/jobkill $jobId').join('\n'), contains(jobId));
  });

  test('skills are discovered', () {
    final backend = HarnessBackend.start(HarnessOptions(
      dataDir: Directory.systemTemp.createTempSync('dodobit-dart-skills-').path,
    ));
    addTearDown(backend.close);
    final dir = Directory('${backend.dataDir}/skills/greeter')..createSync(recursive: true);
    File('${dir.path}/SKILL.md')
        .writeAsStringSync('---\nname: greeter\ndescription: Says hello\n---\nSay hello.\n');
    expect(backend.listSkills().map((skill) => skill.name), contains('greeter'));
  });
}
