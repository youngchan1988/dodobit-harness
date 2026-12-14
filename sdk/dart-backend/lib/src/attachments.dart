/// Attachment store, ported from the TypeScript backend: content-addressed
/// immutable objects under `<dataDir>/attachments/v1`.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'types.dart';

const _maxImageBytes = 50 * 1024 * 1024;
const _maxFileBytes = 200 * 1024 * 1024;

String _root(String dataDir) => '$dataDir/attachments/v1';

String sniffImageMediaType(Uint8List buffer) {
  bool startsWith(List<int> magic, [int offset = 0]) {
    if (buffer.length < offset + magic.length) return false;
    for (var i = 0; i < magic.length; i++) {
      if (buffer[offset + i] != magic[i]) return false;
    }
    return true;
  }

  if (startsWith([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) return 'image/png';
  if (startsWith(ascii.encode('GIF87a')) || startsWith(ascii.encode('GIF89a'))) return 'image/gif';
  if (startsWith([0xff, 0xd8, 0xff])) return 'image/jpeg';
  if (startsWith(ascii.encode('RIFF')) && startsWith(ascii.encode('WEBP'), 8)) return 'image/webp';
  return '';
}

(int, int)? sniffImageDimensions(Uint8List buffer, String mediaType) {
  int be16(int offset) => (buffer[offset] << 8) | buffer[offset + 1];
  int be32(int offset) =>
      (buffer[offset] << 24) | (buffer[offset + 1] << 16) | (buffer[offset + 2] << 8) | buffer[offset + 3];
  int le16(int offset) => buffer[offset] | (buffer[offset + 1] << 8);

  switch (mediaType) {
    case 'image/png':
      if (buffer.length >= 24 && ascii.decode(buffer.sublist(12, 16)) == 'IHDR') {
        return (be32(16), be32(20));
      }
    case 'image/gif':
      if (buffer.length >= 10) return (le16(6), le16(8));
    case 'image/webp':
      if (buffer.length >= 30) {
        final format = ascii.decode(buffer.sublist(12, 16));
        if (format == 'VP8X') {
          return (
            1 + (buffer[24] | buffer[25] << 8 | buffer[26] << 16),
            1 + (buffer[27] | buffer[28] << 8 | buffer[29] << 16),
          );
        }
        if (format == 'VP8 ') {
          return (le16(26) & 0x3fff, le16(28) & 0x3fff);
        }
      }
    case 'image/jpeg':
      var offset = 2;
      while (offset + 9 < buffer.length) {
        if (buffer[offset] != 0xff) break;
        final marker = buffer[offset + 1];
        final length = be16(offset + 2);
        if (marker >= 0xc0 &&
            marker <= 0xcf &&
            marker != 0xc4 &&
            marker != 0xc8 &&
            marker != 0xcc) {
          return (be16(offset + 7), be16(offset + 5));
        }
        offset += 2 + length;
      }
  }
  return null;
}

String fileLeafName(String name) {
  final base = name.split(RegExp(r'[/\\]')).last;
  final cleaned = base
      .replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '')
      .trim();
  if (cleaned.isEmpty) return 'file';
  return cleaned.length > 180 ? cleaned.substring(0, 180) : cleaned;
}

void _writeAtomic(String target, Uint8List buffer) {
  File(target).parent.createSync(recursive: true);
  final tmp = '$target.tmp-${DateTime.now().microsecondsSinceEpoch}';
  File(tmp)
    ..writeAsBytesSync(buffer)
    ..renameSync(target);
}

AttachmentRef storeImage(String dataDir, Uint8List buffer, String name, String? mediaType) {
  if (buffer.isEmpty) throw 'image is empty';
  if (buffer.length > _maxImageBytes) throw 'image exceeds $_maxImageBytes bytes';
  final type = mediaType ?? sniffImageMediaType(buffer);
  if (type.isEmpty) throw 'unsupported image media type';
  final dimensions = sniffImageDimensions(buffer, type);
  if (dimensions == null || dimensions.$1 == 0 || dimensions.$2 == 0) {
    throw 'cannot read image dimensions for $type';
  }
  final digest = _sha256(buffer);
  _writeAtomic('${_root(dataDir)}/objects/${digest.substring(0, 2)}/$digest', buffer);
  return AttachmentRef(
    attachmentId: 'sha256:$digest',
    mediaType: type,
    bytes: buffer.length,
    width: dimensions.$1,
    height: dimensions.$2,
    name: name,
  );
}

(AttachmentRef, String) storeFile(String dataDir, Uint8List buffer, String name) {
  if (buffer.length > _maxFileBytes) throw 'file exceeds $_maxFileBytes bytes';
  final leaf = fileLeafName(name);
  final digest = _sha256(buffer);
  final path = '${_root(dataDir)}/files/${digest.substring(0, 2)}/$digest/$leaf';
  _writeAtomic(path, buffer);
  return (AttachmentRef(attachmentId: 'sha256:$digest', bytes: buffer.length, name: leaf), path);
}

String? _digestOf(String attachmentId) {
  if (!attachmentId.startsWith('sha256:')) return null;
  final digest = attachmentId.substring(7);
  if (digest.length != 64 || !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) return null;
  return digest;
}

String? attachmentPath(String dataDir, String attachmentId, String? name) {
  final digest = _digestOf(attachmentId);
  if (digest == null) return null;
  if (name != null) {
    return '${_root(dataDir)}/files/${digest.substring(0, 2)}/$digest/${fileLeafName(name)}';
  }
  return '${_root(dataDir)}/objects/${digest.substring(0, 2)}/$digest';
}

String? resolveAttachmentPath(String dataDir, String attachmentId, String? name) {
  final objects = attachmentPath(dataDir, attachmentId, null);
  if (objects == null) return null;
  if (File(objects).existsSync()) return objects;
  if (name != null) {
    final named = attachmentPath(dataDir, attachmentId, name);
    if (named != null && File(named).existsSync()) return named;
  }
  final digest = _digestOf(attachmentId)!;
  final dir = Directory('${_root(dataDir)}/files/${digest.substring(0, 2)}/$digest');
  if (!dir.existsSync()) return null;
  final leaves = dir.listSync().whereType<File>().toList();
  return leaves.length == 1 ? leaves.first.path : null;
}

Json? resolveForRequest(String dataDir, AttachmentRef ref) {
  final resolved = <String, dynamic>{
    'attachmentId': ref.attachmentId,
    'bytes': ref.bytes,
  };
  if (ref.mediaType != null) {
    final path = attachmentPath(dataDir, ref.attachmentId, null);
    if (path == null || !File(path).existsSync()) return null;
    final encoded = base64.encode(File(path).readAsBytesSync());
    resolved['mediaType'] = ref.mediaType;
    resolved['dataUrl'] = 'data:${ref.mediaType};base64,$encoded';
    return resolved;
  }
  final path = attachmentPath(dataDir, ref.attachmentId, ref.name);
  if (path == null || !File(path).existsSync()) return null;
  resolved['name'] = ref.name;
  resolved['path'] = path;
  return resolved;
}

String resolveRequestAttachments(String requestJson, String dataDir) {
  Json parsed;
  try {
    parsed = jsonDecode(requestJson) as Json;
  } catch (_) {
    return requestJson;
  }
  final messages = (parsed['messages'] as List?) ?? const [];
  for (final messageEntry in messages) {
    if (messageEntry is! Map) continue;
    final message = messageEntry.cast<String, dynamic>();
    final blocks = message['content'];
    if (blocks is! List) continue;
    for (final blockEntry in blocks) {
      if (blockEntry is! Map) continue;
      final block = blockEntry.cast<String, dynamic>();
      final rawRef = block['attachment'];
      if (rawRef is! Map) continue;
      final ref = AttachmentRef.fromJson(rawRef.cast<String, dynamic>());
      switch (block['type']) {
        case 'image':
          final resolved = resolveForRequest(dataDir, ref);
          if (resolved != null) {
            block['dataUrl'] = resolved['dataUrl'];
          } else {
            block['offloaded'] = true;
          }
        case 'file':
          final resolved = resolveForRequest(dataDir, ref);
          block['handleText'] = resolved != null
              ? '[File "${ref.name}" (${ref.bytes} bytes, ${ref.attachmentId}): verbatim read-only copy saved at "${resolved['path']}". Read that path with your file tools when its contents are needed.]'
              : '[File "${ref.name}": unavailable]';
      }
    }
  }
  return jsonEncode(parsed);
}

String _sha256(Uint8List bytes) => sha256.convert(bytes).toString();
