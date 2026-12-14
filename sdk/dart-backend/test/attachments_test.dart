import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dodobit_harness_backend/dodobit_harness_backend.dart';
import 'package:test/test.dart';

Uint8List png1x1() {
  const hex = '89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c489'
      '0000000d49444154789c62000100000500010d0a2db40000000049454e44ae426082';
  return Uint8List.fromList([
    for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)
  ]);
}

HarnessBackend startBackend() {
  final backend = HarnessBackend.start(HarnessOptions(
    dataDir: Directory.systemTemp.createTempSync('dodobit-dart-attach-').path,
  ));
  addTearDown(backend.close);
  return backend;
}

void main() {
  setUpAll(() async {
    await initHarnessRuntime();
  });

  test('upload image part turn and read back', () {
    final backend = startBackend();
    final png = png1x1();
    final upload = backend.uploadFile(png, 'pixel.png', mediaType: 'image/png');
    expect(upload.receiptId, 'r1');
    expect(upload.attachment.attachmentId, startsWith('sha256:'));
    expect(upload.attachment.width, 1);
    expect(upload.attachment.height, 1);

    final session = backend.createSession();
    final turn = backend.sendMessageParts(session.sessionId, 'look', [Part.image(upload.receiptId)]);
    expect(turn.status, isNotEmpty);
    final durable = jsonEncode(backend.getSessionEvents(session.sessionId).map((event) => event.raw).toList());
    expect(durable, contains('sha256:'));
    expect(backend.getAttachment(upload.attachment.attachmentId), png);
  });

  test('upload file by name and alone', () {
    final backend = startBackend();
    final upload = backend.uploadFile(Uint8List.fromList(utf8.encode('hello file')), 'dir/notes.txt');
    expect(upload.attachment.name, 'notes.txt');
    expect(backend.getAttachment(upload.attachment.attachmentId, name: 'notes.txt'),
        utf8.encode('hello file'));
    expect(backend.getAttachment(upload.attachment.attachmentId), utf8.encode('hello file'));
  });

  test('unknown receipt rejected', () {
    final backend = startBackend();
    final session = backend.createSession();
    expect(
      () => backend.sendMessageParts(session.sessionId, '', [Part.image('r99')]),
      throwsA(isA<HarnessError>()),
    );
  });

  test('references list session cwd', () {
    final project = Directory.systemTemp.createTempSync('dodobit-dart-project-');
    Directory('${project.path}/src').createSync();
    File('${project.path}/README.md').writeAsStringSync('docs');
    File('${project.path}/src/main.dart').writeAsStringSync('void main() {}');
    final backend = startBackend();
    final session = backend.createSession(cwd: project.path);
    final all = backend.listReferences(sessionId: session.sessionId).map((c) => c.path).toList();
    expect(all, contains('README.md'));
    expect(all, contains('src/main.dart'));
    final narrowed = backend.listReferences(sessionId: session.sessionId, query: 'main');
    expect(narrowed.single.path, 'src/main.dart');
  });
}
