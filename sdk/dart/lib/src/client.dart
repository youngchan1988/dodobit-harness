// HarnessClient — the Dart interface adapter for the harness host service
// (sdk/CONTRACT.md §2). Thin, faithful HTTP client: every method maps one
// service route, payloads stay JSON-native.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'errors.dart';

/// HarnessClient — one Dart method per service route (sdk/CONTRACT.md §2).
///
/// Methods return JSON-native payloads (`dynamic`: [Map] / [List] /
/// [String] / [num] / [bool] / null). Any failure throws [HarnessError].
class HarnessClient {
  /// Base URL with trailing slashes stripped.
  final String baseUrl;

  /// Per-request timeout in milliseconds (default 120000 — a turn can run
  /// long).
  final int timeoutMs;

  final HttpClient _http;

  HarnessClient(String baseUrl, {int? timeoutMs, HttpClient? httpClient})
      : baseUrl = baseUrl.replaceAll(RegExp(r'/+$'), ''),
        timeoutMs = timeoutMs ?? 120000,
        _http = httpClient ?? HttpClient();

  /// Close the underlying HTTP client (idle sockets included).
  void close() {
    _http.close(force: true);
  }

  // --- core request ---------------------------------------------------------

  Uri _buildUri(String path, Map<String, String>? query) {
    final queryPart = (query == null || query.isEmpty)
        ? ''
        : Uri(queryParameters: query).query;
    return Uri.parse('$baseUrl$path${queryPart.isEmpty ? '' : '?$queryPart'}');
  }

  Future<dynamic> _request(
    String method,
    String path, {
    Map<String, String>? query,
    Object? json,
    List<int>? body,
    String? contentType,
    bool bytes = false,
  }) async {
    final uri = _buildUri(path, query);
    final timeout = Duration(milliseconds: timeoutMs);
    HttpClientRequest request;
    HttpClientResponse response;
    try {
      request = await _http.openUrl(method, uri).timeout(timeout,
          onTimeout: () => throw TimeoutException('connect timed out'));
      if (json != null) {
        request.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
        request.add(utf8.encode(jsonEncode(json)));
      } else if (body != null) {
        request.headers.set(HttpHeaders.contentTypeHeader,
            contentType ?? 'application/octet-stream');
        request.add(body);
      }
      response = await request.close().timeout(timeout);
    } catch (error) {
      throw HarnessError('transport error: $error');
    }
    try {
      if (bytes) {
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw HarnessError('http ${response.statusCode}',
              status: response.statusCode);
        }
        final builder = BytesBuilder(copy: false);
        await for (final chunk in response.timeout(timeout, onTimeout: (sink) {
          sink.addError(TimeoutException('response body timed out'));
          sink.close();
        })) {
          builder.add(chunk);
        }
        return builder.takeBytes();
      }
      final text = await response.transform(utf8.decoder).timeout(timeout,
          onTimeout: (sink) {
        sink.addError(TimeoutException('response body timed out'));
        sink.close();
      }).join();
      Map<String, dynamic>? envelope;
      try {
        if (text.isNotEmpty) {
          final decoded = jsonDecode(text);
          if (decoded is Map<String, dynamic>) envelope = decoded;
        }
      } catch (_) {
        envelope = null;
      }
      final status = response.statusCode;
      final envelopeError = envelope != null && envelope['error'] is String
          ? envelope['error'] as String
          : null;
      if (status < 200 || status >= 300) {
        throw HarnessError(envelopeError ?? 'http $status',
            status: status, code: envelopeError);
      }
      if (envelope == null || envelope['ok'] != true) {
        throw HarnessError(envelopeError ?? 'missing envelope',
            status: status, code: envelopeError);
      }
      return envelope['data'];
    } on HarnessError {
      rethrow;
    } catch (error) {
      throw HarnessError('transport error: $error');
    }
  }

  // --- system ---------------------------------------------------------------

  /// `GET /healthz` — 200 data carries the unwrapped harness status fields
  /// (`initialized`, `sessions`, `provider`, `model`, …); 503 refuses while
  /// the worker is not ready.
  Future<Map<String, dynamic>> health() async =>
      (await _request('GET', '/healthz')) as Map<String, dynamic>;

  /// `GET /api/status` — ABI status envelope payload.
  Future<dynamic> status() => _request('GET', '/api/status');

  /// `PUT /api/policy` — `policy` is `"ask"` or `"never"`.
  Future<dynamic> setPolicy(String policy) =>
      _request('PUT', '/api/policy', json: {'policy': policy});

  /// `POST /api/decisions/:id` — answer a decision (`{action: allow|reject}`
  /// or `{answers: [...]}`); 410 when the id is stale.
  Future<dynamic> answerDecision(String id, Map<String, dynamic> payload) =>
      _request('POST', '/api/decisions/${Uri.encodeComponent(id)}',
          json: payload);

  /// `POST /api/service/restart` — 409 `service/busy` while a turn runs.
  Future<dynamic> restartService() => _request('POST', '/api/service/restart');

  /// `GET /api/config` — data omits secrets, has `hasApiKey`.
  Future<Map<String, dynamic>> getConfig() async =>
      (await _request('GET', '/api/config')) as Map<String, dynamic>;

  /// `PUT /api/config` — body is the patch (`mode`, `model`, `baseUrl`,
  /// `apiKey`, `headers`, `provider`).
  Future<dynamic> updateConfig(Map<String, dynamic> patch) =>
      _request('PUT', '/api/config', json: patch);

  // --- sessions ---------------------------------------------------------------

  /// `GET /api/sessions`.
  Future<List<dynamic>> listSessions() async =>
      (await _request('GET', '/api/sessions')) as List<dynamic>;

  /// `POST /api/sessions` — body `{ cwd }`; data carries `sessionId`.
  Future<Map<String, dynamic>> createSession([String cwd = '']) async =>
      (await _request('POST', '/api/sessions', json: {'cwd': cwd}))
          as Map<String, dynamic>;

  /// `GET /api/sessions/:id/events` — durable event list.
  Future<List<dynamic>> getSessionEvents(
          String sessionId) async =>
      (await _request(
              'GET', '/api/sessions/${Uri.encodeComponent(sessionId)}/events'))
          as List<dynamic>;

  /// `POST /api/sessions/:id/messages` — body `{ text }`; resolves when the
  /// whole turn completes.
  Future<Map<String, dynamic>> sendMessage(
          String sessionId, String text) async =>
      (await _request(
          'POST', '/api/sessions/${Uri.encodeComponent(sessionId)}/messages',
          json: {
            'text': text,
          })) as Map<String, dynamic>;

  /// Same path as [sendMessage], body `{ text, parts }`; parts are
  /// `{type:"text",text}` or `{type:"image"|"file", receiptId}`.
  Future<Map<String, dynamic>> sendMessageParts(
    String sessionId,
    String text,
    List<dynamic> parts,
  ) async =>
      (await _request(
          'POST', '/api/sessions/${Uri.encodeComponent(sessionId)}/messages',
          json: {
            'text': text,
            'parts': parts,
          })) as Map<String, dynamic>;

  /// `POST /api/sessions/:id/rename` — body `{ title }`.
  Future<dynamic> renameSession(String sessionId, String title) => _request(
        'POST',
        '/api/sessions/${Uri.encodeComponent(sessionId)}/rename',
        json: {'title': title},
      );

  /// `POST /api/sessions/:id/compact`.
  Future<dynamic> compactSession(String sessionId) => _request(
      'POST', '/api/sessions/${Uri.encodeComponent(sessionId)}/compact');

  /// `POST /api/sessions/:id/fork` — body `{ atSeq }` (omitted when null);
  /// data carries the child `sessionId`.
  Future<Map<String, dynamic>> forkSession(String sessionId,
          [int? atSeq]) async =>
      (await _request(
          'POST', '/api/sessions/${Uri.encodeComponent(sessionId)}/fork',
          json: atSeq == null
              ? {}
              : {
                  'atSeq': atSeq,
                })) as Map<String, dynamic>;

  /// `POST /api/sessions/:id/tool-mode` — body `{ mode }`. Re-declaring a
  /// different mode on the same session refuses (`ok:false`); toggle on a
  /// fresh session instead.
  Future<dynamic> setToolMode(String sessionId, String mode) => _request(
        'POST',
        '/api/sessions/${Uri.encodeComponent(sessionId)}/tool-mode',
        json: {'mode': mode},
      );

  /// `POST /api/sessions/:id/cancel` — body `{}`.
  Future<Map<String, dynamic>> cancelSession(String sessionId) async =>
      (await _request(
          'POST', '/api/sessions/${Uri.encodeComponent(sessionId)}/cancel',
          json: {})) as Map<String, dynamic>;

  /// `DELETE /api/sessions/:id`.
  Future<dynamic> deleteSession(String sessionId) =>
      _request('DELETE', '/api/sessions/${Uri.encodeComponent(sessionId)}');

  /// `POST /api/sessions/:id/:op` for op in `archive|unarchive|pin|unpin`.
  Future<dynamic> sessionLedgerOp(String sessionId, String op) => _request(
        'POST',
        '/api/sessions/${Uri.encodeComponent(sessionId)}/$op',
      );

  // --- uploads & references ---------------------------------------------------

  /// `POST /api/session/uploadFileBinary?name=&sessionId=&mediaType=` — raw
  /// octet-stream body; data is `{ receiptId, attachment }`.
  Future<Map<String, dynamic>> uploadFile(
    List<int> bytes,
    String name, {
    String? sessionId,
    String? mediaType,
  }) async =>
      (await _request(
        'POST',
        '/api/session/uploadFileBinary',
        query: {
          'name': name,
          if (sessionId != null) 'sessionId': sessionId,
          if (mediaType != null) 'mediaType': mediaType,
        },
        body: bytes,
      )) as Map<String, dynamic>;

  /// `GET /api/attachments/:id` — raw bytes.
  Future<Uint8List> getAttachment(String attachmentId) async => (await _request(
      'GET', '/api/attachments/${Uri.encodeComponent(attachmentId)}',
      bytes: true)) as Uint8List;

  /// `GET /api/references?sessionId=&q=` — data is `[{ path, kind }]`.
  Future<List<dynamic>> listReferences(
          [String? sessionId, String query = '']) async =>
      (await _request('GET', '/api/references', query: {
        if (sessionId != null) 'sessionId': sessionId,
        'q': query,
      })) as List<dynamic>;

  // --- skills -------------------------------------------------------------------

  /// `GET /api/skills?sessionId=`.
  Future<List<dynamic>> listSkills([String? sessionId]) async =>
      (await _request('GET', '/api/skills', query: {
        if (sessionId != null) 'sessionId': sessionId,
      })) as List<dynamic>;

  /// `GET /api/skills/manage`.
  Future<Map<String, dynamic>> listManagedSkills() async =>
      (await _request('GET', '/api/skills/manage')) as Map<String, dynamic>;

  /// `POST /api/skills/manage` — draft `{ name, description, whenToUse?,
  /// body? }` (nulls omitted).
  Future<Map<String, dynamic>> createSkill({
    required String name,
    required String description,
    String? whenToUse,
    String? body,
  }) async =>
      (await _request('POST', '/api/skills/manage', json: {
        'name': name,
        'description': description,
        if (whenToUse != null) 'whenToUse': whenToUse,
        if (body != null) 'body': body,
      })) as Map<String, dynamic>;

  /// `POST /api/skills/manage/import` — body `{ path }`.
  Future<dynamic> importSkill(String path) =>
      _request('POST', '/api/skills/manage/import', json: {'path': path});

  /// `DELETE /api/skills/manage/:name`.
  Future<dynamic> deleteSkill(String name) =>
      _request('DELETE', '/api/skills/manage/${Uri.encodeComponent(name)}');

  // --- workspaces ---------------------------------------------------------------

  /// `GET /api/workspaces`.
  Future<dynamic> listWorkspaces() => _request('GET', '/api/workspaces');

  /// `POST /api/workspaces` — body `{ path }`; data has `workspace.id`.
  Future<Map<String, dynamic>> createWorkspace(String path) async =>
      (await _request('POST', '/api/workspaces', json: {'path': path}))
          as Map<String, dynamic>;

  /// `POST /api/workspaces/initialize-default`.
  Future<Map<String, dynamic>> initializeDefaultWorkspaces() async =>
      (await _request('POST', '/api/workspaces/initialize-default'))
          as Map<String, dynamic>;

  /// `POST /api/workspaces/reorder` — body `{ id, beforeId? }` (omitted when
  /// null/empty).
  Future<dynamic> reorderWorkspace(String id, [String? beforeId]) => _request(
        'POST',
        '/api/workspaces/reorder',
        json: {
          'id': id,
          if (beforeId != null && beforeId.isNotEmpty) 'beforeId': beforeId
        },
      );

  /// `POST /api/workspaces/:id/rename` — body `{ title }`.
  Future<dynamic> renameWorkspace(String id, String title) => _request(
        'POST',
        '/api/workspaces/${Uri.encodeComponent(id)}/rename',
        json: {'title': title},
      );

  /// `POST /api/workspaces/:id/insert-session` — body `{ sessionId,
  /// beforeSessionId? }` (omitted when null/empty).
  Future<dynamic> insertSessionBefore(
    String workspaceId,
    String sessionId, [
    String? beforeSessionId,
  ]) =>
      _request(
        'POST',
        '/api/workspaces/${Uri.encodeComponent(workspaceId)}/insert-session',
        json: {
          'sessionId': sessionId,
          if (beforeSessionId != null && beforeSessionId.isNotEmpty)
            'beforeSessionId': beforeSessionId,
        },
      );

  /// `DELETE /api/workspaces/:id`.
  Future<dynamic> deleteWorkspace(String id) =>
      _request('DELETE', '/api/workspaces/${Uri.encodeComponent(id)}');

  // --- plugins & install jobs -----------------------------------------------------

  /// `GET /api/plugins?language=`.
  Future<List<dynamic>> listPlugins([String? language]) async =>
      (await _request('GET', '/api/plugins', query: {
        if (language != null) 'language': language,
      })) as List<dynamic>;

  /// `POST /api/plugins/install` — body `{ spec, enabled?, requestId? }`;
  /// data is `{ requestId, started }`.
  Future<Map<String, dynamic>> installPlugin(
    String spec, {
    bool? enabled,
    String? requestId,
  }) async =>
      (await _request('POST', '/api/plugins/install', json: {
        'spec': spec,
        if (enabled != null) 'enabled': enabled,
        if (requestId != null) 'requestId': requestId,
      })) as Map<String, dynamic>;

  /// `GET /api/plugins/install/:requestId`.
  Future<Map<String, dynamic>> installStatus(String requestId) async =>
      (await _request(
              'GET', '/api/plugins/install/${Uri.encodeComponent(requestId)}'))
          as Map<String, dynamic>;

  /// `POST /api/plugins/install/cancel` — body `{ requestId }`.
  Future<Map<String, dynamic>> cancelInstall(String requestId) async =>
      (await _request('POST', '/api/plugins/install/cancel',
          json: {'requestId': requestId})) as Map<String, dynamic>;

  /// `POST /api/plugins/install/inspect` — body `{ spec }`.
  Future<dynamic> inspectPlugin(String spec) =>
      _request('POST', '/api/plugins/install/inspect', json: {'spec': spec});

  /// `GET /api/plugins/versions?name=` — data.versions, or `[]` when absent.
  Future<List<dynamic>> listPluginVersions(String name) async {
    final data =
        (await _request('GET', '/api/plugins/versions', query: {'name': name}))
            as Map<String, dynamic>;
    final versions = data['versions'];
    return versions is List ? versions : [];
  }

  /// `POST /api/plugins/:name/enable|disable`.
  Future<dynamic> setPluginEnabled(String name, bool enabled) => _request(
        'POST',
        '/api/plugins/${Uri.encodeComponent(name)}/${enabled ? 'enable' : 'disable'}',
      );

  /// `POST /api/plugins/:name/entries/:entryId/enable|disable`.
  Future<dynamic> setPluginEntryEnabled(
          String name, String entryId, bool enabled) =>
      _request(
        'POST',
        '/api/plugins/${Uri.encodeComponent(name)}/entries/${Uri.encodeComponent(entryId)}/${enabled ? 'enable' : 'disable'}',
      );

  /// `GET /api/plugins/:name/detail?language=`.
  Future<dynamic> pluginDetail(String name, [String? language]) => _request(
        'GET',
        '/api/plugins/${Uri.encodeComponent(name)}/detail',
        query: {if (language != null) 'language': language},
      );

  /// `POST /api/plugins/:name/update` — body `{ version? }` (omitted when
  /// null).
  Future<dynamic> updatePlugin(String name, [String? version]) => _request(
        'POST',
        '/api/plugins/${Uri.encodeComponent(name)}/update',
        json: {if (version != null) 'version': version},
      );

  /// `DELETE /api/plugins/:name`.
  Future<dynamic> removePlugin(String name) =>
      _request('DELETE', '/api/plugins/${Uri.encodeComponent(name)}');

  // --- mcp ------------------------------------------------------------------------

  /// `GET /api/mcp` — data has `servers`.
  Future<Map<String, dynamic>> listMcpServers() async =>
      (await _request('GET', '/api/mcp')) as Map<String, dynamic>;

  /// `POST /api/mcp` — draft `{ name, command, args?, env?, cwd?, enabled? }`
  /// (nulls omitted).
  Future<Map<String, dynamic>> addMcpServer({
    required String name,
    required String command,
    List<String>? args,
    Map<String, String>? env,
    String? cwd,
    bool? enabled,
  }) async =>
      (await _request('POST', '/api/mcp', json: {
        'name': name,
        'command': command,
        if (args != null) 'args': args,
        if (env != null) 'env': env,
        if (cwd != null) 'cwd': cwd,
        if (enabled != null) 'enabled': enabled,
      })) as Map<String, dynamic>;

  /// `POST /api/mcp/:name/reconnect`.
  Future<dynamic> reconnectMcpServer(String name) =>
      _request('POST', '/api/mcp/${Uri.encodeComponent(name)}/reconnect');

  /// `DELETE /api/mcp/:name`.
  Future<dynamic> removeMcpServer(String name) =>
      _request('DELETE', '/api/mcp/${Uri.encodeComponent(name)}');

  // --- plugin market ----------------------------------------------------------------

  /// `GET /api/plugin-market/indexes?language=` — data has `indexes`.
  Future<Map<String, dynamic>> listMarketIndexes([String? language]) async =>
      (await _request('GET', '/api/plugin-market/indexes', query: {
        if (language != null) 'language': language,
      })) as Map<String, dynamic>;

  /// `POST /api/plugin-market/indexes` — body `{ urls }`.
  Future<dynamic> setMarketIndexes(List<String> urls) =>
      _request('POST', '/api/plugin-market/indexes', json: {'urls': urls});

  /// `POST /api/plugin-market/search` — body `{ url, query, language? }`.
  Future<dynamic> searchMarket(String url, String query, [String? language]) =>
      _request(
        'POST',
        '/api/plugin-market/search',
        json: {
          'url': url,
          'query': query,
          if (language != null) 'language': language
        },
      );

  /// `GET /api/plugin-market/detail?url=&name=&version=&language=`.
  Future<dynamic> marketEntryDetail(String url, String name,
          [String? version, String? language]) =>
      _request('GET', '/api/plugin-market/detail', query: {
        'url': url,
        'name': name,
        if (version != null) 'version': version,
        if (language != null) 'language': language,
      });

  // --- providers & endpoint probe -----------------------------------------------------

  /// `GET /api/providers` — data has `providers`.
  Future<Map<String, dynamic>> listProviders() async =>
      (await _request('GET', '/api/providers')) as Map<String, dynamic>;

  /// `PUT /api/providers` — body `{ ops }`, op in
  /// `set|unset|set-key|unset-key`.
  Future<Map<String, dynamic>> updateProviders(List<dynamic> ops) async =>
      (await _request('PUT', '/api/providers', json: {'ops': ops}))
          as Map<String, dynamic>;

  /// `POST /api/providers/activate` — body `{ route, model? }`.
  Future<Map<String, dynamic>> activateProvider(String route,
          [String? model]) async =>
      (await _request('POST', '/api/providers/activate', json: {
        'route': route,
        if (model != null) 'model': model,
      })) as Map<String, dynamic>;

  /// `GET /api/endpoint/models?baseURL=&apiKey=&route=&headers=<json>`.
  Future<Map<String, dynamic>> endpointModels({
    String? baseURL,
    String? apiKey,
    String? route,
    Map<String, String>? headers,
  }) async =>
      (await _request('GET', '/api/endpoint/models', query: {
        if (baseURL != null) 'baseURL': baseURL,
        if (apiKey != null) 'apiKey': apiKey,
        if (route != null) 'route': route,
        if (headers != null) 'headers': jsonEncode(headers),
      })) as Map<String, dynamic>;
}
