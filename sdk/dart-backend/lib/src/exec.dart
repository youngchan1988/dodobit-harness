/// Local execution seam, ported from the TypeScript backend.
///
/// One JSON request in (`{op, cwd, ...}`), one envelope out. wasm_run host
/// callbacks are synchronous, so every operation uses `dart:io`'s synchronous
/// APIs (`Process.runSync`, `File.*Sync`). Background jobs are started as a
/// detached bash child with file-redirected output, then read/killed by pid.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'types.dart';

const _shellDefaultTimeoutMs = 120000;
const _shellMaxTimeoutMs = 600000;
const _shellMaxStreamBytes = 64 * 1024;
const _readMaxBytes = 51200;
const _readMaxLines = 2000;
const _readMaxLineLength = 2000;
const _globMaxResults = 100;
const _grepMaxMatches = 250;
const _grepMaxLineChars = 2000;
const _grepMaxFileBytes = 1024 * 1024;
const _jobLiveBytes = 256 * 1024;

const _skipDirs = {
  '.git',
  'node_modules',
  '.venv',
  '__pycache__',
  'dist',
  'target',
};

class _Job {
  final int pid;
  final String stdoutPath;
  final String stderrPath;
  int stdoutOffset = 0;
  int stderrOffset = 0;
  bool exited = false;
  int? exitCode;

  _Job(this.pid, this.stdoutPath, this.stderrPath);
}

class ExecSeam {
  final String dataDir;
  late final List<Json> skillRoots;
  final Map<String, String> _observed = {};
  final Map<String, _Job> _jobs = {};
  int _nextJob = 0;

  ExecSeam(this.dataDir) {
    final home = Platform.environment['HOME'] ?? '';
    skillRoots = [
      {'path': '$dataDir/skills', 'source': 'custom', 'rank': 300, 'writable': true},
      {'path': '$home/.dsh/skills', 'source': 'user', 'rank': 400, 'writable': false},
      {'path': '$home/.agents/skills', 'source': 'user', 'rank': 500, 'writable': false},
    ];
  }

  String exec(String requestJson) {
    Json request;
    try {
      request = jsonDecode(requestJson) as Json;
    } catch (error) {
      return _error('invalid exec request: $error');
    }
    final op = request['op'] as String? ?? '';
    final base = (request['cwd'] as String?)?.isNotEmpty == true
        ? request['cwd'] as String
        : Platform.environment['HOME'] ?? '';
    try {
      switch (op) {
        case 'shell':
          return _ok(_shell(request, base));
        case 'read':
          return _ok(_read(request, base));
        case 'write':
          return _ok(_write(request, base));
        case 'edit':
          return _ok(_edit(request, base));
        case 'glob':
          return _ok(_glob(request, base));
        case 'grep':
          return _ok(_grep(request, base));
        case 'job_spawn':
          return _ok(_jobSpawn(request, base));
        case 'job_read':
          return _ok(_jobRead(request));
        case 'job_kill':
          return _ok(_jobKill(request));
        case 'skill_roots':
          return _ok({'roots': skillRoots});
        case 'skill_list_dir':
          return _ok(_skillListDir(request));
        case 'skill_read_text':
          return _ok(_skillReadText(request));
        case 'plugin_tool':
          return _error('no plugin handler for ${request['entryId'] ?? ''}');
        case 'ptc_run':
          return _error('ptc sandbox is not available in this backend build');
        case 'mcp_tool':
          return _error('mcp proxy tools are not available in this backend build');
        default:
          return _error('unknown op: $op');
      }
    } catch (error) {
      return _error('$error');
    }
  }

  void dispose() {
    for (final job in _jobs.values) {
      _signalGroup(job.pid, 'TERM');
    }
    sleep(const Duration(milliseconds: 200));
    for (final job in _jobs.values) {
      _signalGroup(job.pid, 'KILL');
    }
    _jobs.clear();
  }

  List<ReferenceCandidate> listReferences(String cwd, String query, int max) {
    final needle = query.toLowerCase();
    final out = <ReferenceCandidate>[];
    void walk(String dir, String prefix) {
      if (out.length >= max) return;
      final entries = Directory(dir).listSync()..sort((a, b) => a.path.compareTo(b.path));
      for (final entry in entries) {
        if (out.length >= max) return;
        final name = entry.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
        if (entry is Directory && _skipDirs.contains(name)) continue;
        final relative = prefix.isEmpty ? name : '$prefix/$name';
        if (relative.toLowerCase().contains(needle)) {
          out.add(ReferenceCandidate(
            path: entry is Directory ? '$relative/' : relative,
            kind: entry is Directory ? 'folder' : 'file',
          ));
        }
        if (entry is Directory) walk(entry.path, relative);
      }
    }

    walk(cwd, '');
    return out;
  }

  // --- shell -------------------------------------------------------------

  Json _shell(Json request, String base) {
    final command = _stringField(request, 'command');
    var timeoutMs = _intField(request, 'timeoutMs', _shellDefaultTimeoutMs);
    if (timeoutMs > _shellMaxTimeoutMs) timeoutMs = _shellMaxTimeoutMs;
    final workdir = _resolve(base, request['workdir'] as String? ?? base);
    final script = '''
set +e
( $command ) &
pid=\$!
( sleep ${(timeoutMs / 1000).ceil()}; kill -TERM \$pid 2>/dev/null ) &
watchdog=\$!
wait \$pid
code=\$?
kill \$watchdog 2>/dev/null
exit \$code
''';
    final result = Process.runSync('/bin/bash', ['-c', script],
        workingDirectory: workdir,
        environment: {...Platform.environment, 'NO_COLOR': '1', 'TERM': 'dumb'});
    final timedOut = result.exitCode == 143;
    return {
      'stdout': _truncateBytes(result.stdout.toString(), _shellMaxStreamBytes).$1,
      'stdoutTruncated': _truncateBytes(result.stdout.toString(), _shellMaxStreamBytes).$2,
      'stderr': _truncateBytes(result.stderr.toString(), _shellMaxStreamBytes).$1,
      'stderrTruncated': _truncateBytes(result.stderr.toString(), _shellMaxStreamBytes).$2,
      'exitCode': timedOut ? null : result.exitCode,
      'signal': timedOut ? 'SIGTERM' : null,
      'timedOut': timedOut,
      'timeoutMs': timeoutMs,
    };
  }

  // --- filesystem --------------------------------------------------------

  Json _read(Json request, String base) {
    final path = _resolve(base, _stringField(request, 'path'));
    final content = File(path).readAsStringSync();
    final hash = _sha256(content);
    final offset = _intField(request, 'offset', 0);
    final limit = _intField(request, 'limit', _readMaxLines).clamp(0, _readMaxLines);
    final maxLine = _intField(request, 'maxLineLength', _readMaxLineLength);
    final allLines = _splitLines(content);
    final lines = <String>[];
    var bytes = 0;
    var truncated = false;
    for (var index = offset; index < allLines.length && index < offset + limit; index++) {
      final clipped = _truncateChars(allLines[index], maxLine);
      bytes += clipped.length + 1;
      if (bytes > _readMaxBytes) {
        truncated = true;
        break;
      }
      lines.add(clipped);
    }
    _observed[_canonical(path)] = hash;
    return {
      'path': path,
      'lines': lines,
      'startLine': offset + 1,
      'totalLines': allLines.length,
      'bytesTruncated': truncated,
      'hash': hash,
    };
  }

  Json _write(Json request, String base) {
    final path = _resolve(base, _stringField(request, 'path'));
    final content = _stringField(request, 'content');
    final file = File(path);
    final existed = file.existsSync();
    final old = existed ? file.readAsStringSync() : '';
    if (existed) _requireObserved(path, old);
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
    final hash = _sha256(content);
    _observed[_canonical(path)] = hash;
    return {'path': path, 'created': !existed, 'hash': hash, 'diff': _diff(old, content)};
  }

  Json _edit(Json request, String base) {
    final path = _resolve(base, _stringField(request, 'path'));
    final oldString = _stringField(request, 'oldString');
    final newString = _stringField(request, 'newString');
    final replaceAll = request['replaceAll'] == true;
    if (oldString.isEmpty) throw 'oldString must not be empty';
    if (oldString == newString) throw 'oldString and newString are identical';
    final file = File(path);
    final content = file.readAsStringSync();
    _requireObserved(path, content);
    final count = oldString.allMatches(content).length;
    if (count == 0) throw 'oldString not found in $path';
    if (count > 1 && !replaceAll) {
      throw 'oldString matches $count places in $path; pass replaceAll to replace them all';
    }
    final updated = replaceAll
        ? content.replaceAll(oldString, newString)
        : content.replaceFirst(oldString, newString);
    file.writeAsStringSync(updated);
    final hash = _sha256(updated);
    _observed[_canonical(path)] = hash;
    return {'path': path, 'count': count, 'hash': hash, 'diff': _diff(content, updated)};
  }

  void _requireObserved(String path, String current) {
    final observed = _observed[_canonical(path)];
    if (observed == null) throw 'file must be read before writing: $path';
    if (observed != _sha256(current)) throw 'file changed since it was read: $path';
  }

  Json _glob(Json request, String base) {
    final pattern = _stringField(request, 'pattern');
    final root = _resolve(base, request['path'] as String? ?? base);
    var max = _intField(request, 'maxResults', _globMaxResults);
    if (max > _globMaxResults) max = _globMaxResults;
    final matcher = _Glob(pattern, basenameOnly: !pattern.contains('/'));
    final matches = <MapEntry<String, DateTime>>[];
    _walkFiles(root, (full, relative) {
      final target = matcher.basenameOnly ? full.split('/').last : relative;
      if (matcher.regExp.hasMatch(target)) {
        matches.add(MapEntry(relative, File(full).statSync().modified));
      }
      return true;
    });
    matches.sort((a, b) => b.value.compareTo(a.value));
    final files = matches.take(max).map((entry) => entry.key).toList();
    return {'files': files, 'total': matches.length, 'truncated': matches.length > max};
  }

  Json _grep(Json request, String base) {
    final pattern = _stringField(request, 'pattern');
    final regExp = RegExp(pattern);
    final root = _resolve(base, request['path'] as String? ?? base);
    final include = request['include'] as String?;
    final includeMatcher = include == null ? null : _Glob(include, basenameOnly: true);
    var max = _intField(request, 'maxMatches', _grepMaxMatches);
    if (max > _grepMaxMatches) max = _grepMaxMatches;
    final matches = <Json>[];
    var filesSearched = 0;
    var truncated = false;
    _walkFiles(root, (full, relative) {
      if (matches.length >= max) {
        truncated = true;
        return false;
      }
      if (includeMatcher != null && !includeMatcher.regExp.hasMatch(full.split('/').last)) return true;
      final file = File(full);
      final stat = file.statSync();
      if (stat.type != FileSystemEntityType.file || stat.size > _grepMaxFileBytes) return true;
      final bytes = file.readAsBytesSync();
      if (bytes.take(8192).contains(0)) return true;
      filesSearched++;
      final lines = _splitLines(utf8.decode(bytes, allowMalformed: true));
      for (var index = 0; index < lines.length; index++) {
        if (regExp.hasMatch(lines[index])) {
          matches.add({
            'file': relative,
            'line': index + 1,
            'text': _truncateChars(lines[index], _grepMaxLineChars),
          });
          if (matches.length >= max) {
            truncated = true;
            return false;
          }
        }
      }
      return true;
    });
    return {
      'matches': matches,
      'total': filesSearched,
      'truncated': truncated,
      'filesSearched': filesSearched,
    };
  }

  // --- background jobs ---------------------------------------------------

  Json _jobSpawn(Json request, String base) {
    final command = _stringField(request, 'command');
    final workdir = _resolve(base, request['workdir'] as String? ?? base);
    _nextJob++;
    final id = 'job-$_nextJob';
    final tmp = Directory.systemTemp.createTempSync('dodobit-job-');
    final stdoutPath = '${tmp.path}/stdout';
    final stderrPath = '${tmp.path}/stderr';
    final result = Process.runSync(
      '/bin/bash',
      ['-c', 'cd ${_quote(workdir)} && ( $command ) >${_quote(stdoutPath)} 2>${_quote(stderrPath)} & echo \$!'],
    );
    final pid = int.tryParse(result.stdout.toString().trim()) ?? 0;
    _jobs[id] = _Job(pid, stdoutPath, stderrPath);
    return {'jobId': id, 'cwd': workdir};
  }

  Json _jobRead(Json request) {
    final id = _stringField(request, 'jobId');
    final job = _jobs[id];
    if (job == null) throw 'unknown job: $id';
    final channel = request['channel'] as String? ?? 'stdout';
    final path = channel == 'stderr' ? job.stderrPath : job.stdoutPath;
    final offset = channel == 'stderr' ? job.stderrOffset : job.stdoutOffset;
    final file = File(path);
    final bytes = file.existsSync() ? file.readAsBytesSync() : <int>[];
    var base = 0;
    var window = bytes;
    var lossy = false;
    if (bytes.length > _jobLiveBytes) {
      base = bytes.length - _jobLiveBytes;
      window = bytes.sublist(base);
      lossy = true;
    }
    final start = offset < base ? 0 : offset - base;
    final text = utf8.decode(window.sublist(start.clamp(0, window.length)), allowMalformed: true);
    final next = base + window.length;
    if (channel == 'stderr') {
      job.stderrOffset = next;
    } else {
      job.stdoutOffset = next;
    }
    if (!job.exited) {
      final probe = Process.runSync('kill', ['-0', '${job.pid}']);
      if (probe.exitCode != 0) job.exited = true;
    }
    return {
      'text': text,
      'nextOffset': next,
      'lossy': lossy || offset < base,
      'exited': job.exited,
      'exitCode': job.exitCode,
      'signal': null,
    };
  }

  Json _jobKill(Json request) {
    final id = _stringField(request, 'jobId');
    final job = _jobs[id];
    if (job == null) throw 'unknown job: $id';
    _signalGroup(job.pid, 'TERM');
    sleep(const Duration(milliseconds: 200));
    _signalGroup(job.pid, 'KILL');
    return {'killed': true};
  }

  void _signalGroup(int pid, String signal) {
    if (pid <= 0) return;
    Process.runSync('kill', ['-$signal', '-$pid']);
  }

  // --- skills ------------------------------------------------------------

  Json _skillListDir(Json request) {
    final dir = _stringField(request, 'path');
    final entries = <Json>[];
    final directory = Directory(dir);
    if (directory.existsSync()) {
      for (final entry in directory.listSync()) {
        final isDir = entry is Directory;
        entries.add({
          'name': entry.uri.pathSegments.lastWhere((s) => s.isNotEmpty),
          'entryType': isDir ? 'directory' : (entry is File ? 'file' : 'other'),
          'path': entry.path,
        });
      }
    }
    return {'entries': entries};
  }

  Json _skillReadText(Json request) {
    final path = _stringField(request, 'path');
    final file = File(path);
    return {'text': file.existsSync() ? file.readAsStringSync() : null};
  }
}

// --- helpers ---------------------------------------------------------------

String _ok(Object data) => jsonEncode({'ok': true, 'data': data});

String _error(String message) => jsonEncode({'ok': false, 'error': message});

String _stringField(Json request, String key) {
  final value = request[key];
  if (value is String) return value;
  throw 'missing field: $key';
}

int _intField(Json request, String key, int fallback) {
  final value = request[key];
  return value is num ? value.toInt() : fallback;
}

String _resolve(String base, String path) {
  if (path.startsWith('/')) return path;
  return '$base/$path';
}

String _canonical(String path) {
  try {
    return File(path).resolveSymbolicLinksSync();
  } catch (_) {
    return path;
  }
}

String _sha256(String text) => sha256.convert(utf8.encode(text)).toString();

List<String> _splitLines(String text) {
  if (text.isEmpty) return const [];
  final trimmed = text.endsWith('\n') ? text.substring(0, text.length - 1) : text;
  return trimmed.split('\n');
}

String _truncateChars(String text, int max) {
  if (text.runes.length <= max) return text;
  return String.fromCharCodes(text.runes.take(max));
}

(String, bool) _truncateBytes(String text, int max) {
  final bytes = utf8.encode(text);
  if (bytes.length <= max) return (text, false);
  return (utf8.decode(bytes.sublist(0, max), allowMalformed: true), true);
}

String _quote(String value) => "'${value.replaceAll("'", "'\\''")}'";

void _walkFiles(String root, bool Function(String full, String relative) visit) {
  bool walk(String dir, String prefix) {
    final directory = Directory(dir);
    if (!directory.existsSync()) return true;
    final entries = directory.listSync()..sort((a, b) => a.path.compareTo(b.path));
    for (final entry in entries) {
      final name = entry.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
      if (entry is Directory && _skipDirs.contains(name)) continue;
      final relative = prefix.isEmpty ? name : '$prefix/$name';
      if (entry is Directory) {
        if (!walk(entry.path, relative)) return false;
      } else if (!visit(entry.path, relative)) {
        return false;
      }
    }
    return true;
  }

  walk(root, '');
}

class _Glob {
  final RegExp regExp;
  final bool basenameOnly;

  _Glob(String pattern, {required this.basenameOnly})
      : regExp = RegExp(_globToRegExp(pattern));

  static String _globToRegExp(String pattern) {
    final out = StringBuffer('^');
    var i = 0;
    while (i < pattern.length) {
      final ch = pattern[i];
      switch (ch) {
        case '*':
          if (i + 1 < pattern.length && pattern[i + 1] == '*') {
            out.write('.*');
            i++;
          } else {
            out.write('[^/]*');
          }
        case '?':
          out.write('[^/]');
        case '[':
          out.write('[');
          i++;
          while (i < pattern.length) {
            out.write(pattern[i]);
            if (pattern[i] == ']') break;
            i++;
          }
        default:
          out.write(RegExp.escape(ch));
      }
      i++;
    }
    out.write(r'$');
    return out.toString();
  }
}

String _diff(String oldText, String newText) {
  if (oldText == newText) return '';
  final oldLines = _splitLines(oldText);
  final newLines = _splitLines(newText);
  var prefix = 0;
  while (prefix < oldLines.length &&
      prefix < newLines.length &&
      oldLines[prefix] == newLines[prefix]) {
    prefix++;
  }
  var suffix = 0;
  while (suffix < oldLines.length - prefix &&
      suffix < newLines.length - prefix &&
      oldLines[oldLines.length - 1 - suffix] == newLines[newLines.length - 1 - suffix]) {
    suffix++;
  }
  final out = StringBuffer(
    '@@ -${prefix + 1},${oldLines.length - prefix - suffix} '
    '+${prefix + 1},${newLines.length - prefix - suffix} @@\n',
  );
  for (final line in oldLines.sublist(prefix, oldLines.length - suffix)) {
    out.writeln('-$line');
  }
  for (final line in newLines.sublist(prefix, newLines.length - suffix)) {
    out.writeln('+$line');
  }
  return out.toString();
}
