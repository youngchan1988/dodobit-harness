// Adapter unit tests: envelope handling, error mapping, and per-method HTTP
// shapes against an in-process mock (sdk/CONTRACT.md §1–2).

import 'dart:convert';

import 'package:dodobit_harness_client/dodobit_harness_client.dart';
import 'package:test/test.dart';

import 'mock.dart';

MockReply envelope(Object data) =>
    MockReply(status: 200, json: {'ok': true, 'data': data});

Future<void> withMock(
  MockReply? Function(String method, String path) route,
  Future<void> Function(HarnessClient client, MockServer mock) run,
) async {
  final mock = await startMock(route);
  final client = HarnessClient(mock.baseUrl);
  try {
    await run(client, mock);
  } finally {
    client.close();
    await mock.close();
  }
}

MockRequest lastRequest(MockServer mock) => mock.requests.last;

Map<String, dynamic> jsonBody(MockServer mock) =>
    jsonDecode(utf8.decode(mock.requests.last.body)) as Map<String, dynamic>;

TypeMatcher<HarnessError> harnessError(
    {int? status, String? code, String? message}) {
  var matcher = isA<HarnessError>();
  if (status != null)
    matcher = matcher.having((e) => e.status, 'status', status);
  if (code != null) matcher = matcher.having((e) => e.code, 'code', code);
  if (message != null)
    matcher = matcher.having((e) => e.message, 'message', message);
  return matcher;
}

void main() {
  test('health returns data and surfaces the 503 not-ready refusal', () async {
    var healthCalls = 0;
    await withMock(
      (method, path) {
        if (method == 'GET' && path == '/healthz') {
          healthCalls += 1;
          return healthCalls == 1
              ? envelope({'uptime_s': 3, 'mode': 'mock'})
              : MockReply(
                  status: 503,
                  json: {'ok': false, 'error': 'harness worker not ready'});
        }
        return null;
      },
      (client, _) async {
        final health = await client.health();
        expect(health['mode'], equals('mock'));
        await expectLater(
          client.health(),
          throwsA(harnessError(status: 503, code: 'harness worker not ready')),
        );
      },
    );
  });

  test('ok:false with HTTP 200 maps to an adapter error carrying the code',
      () async {
    await withMock(
      (method, path) {
        if (method == 'GET' && path == '/api/sessions') {
          return MockReply(
              status: 200, json: {'ok': false, 'error': 'session/unknown'});
        }
        return null;
      },
      (client, _) async {
        await expectLater(
          client.listSessions(),
          throwsA(harnessError(status: 200, code: 'session/unknown')),
        );
      },
    );
  });

  test('non-envelope 500 body falls back to the status line', () async {
    await withMock(
      (_, __) => MockReply(status: 500, json: {'dead': 'beef'}),
      (client, _) async {
        await expectLater(
          client.status(),
          throwsA(isA<HarnessError>()
              .having((e) => e.status, 'status', 500)
              .having((e) => e.message, 'message', contains('http 500'))),
        );
      },
    );
  });

  test('session methods hit their routes with the right bodies', () async {
    await withMock(
      (method, path) {
        if (method == 'GET' && path == '/api/sessions')
          return envelope([
            {'id': 's1'}
          ]);
        if (method == 'POST' && path == '/api/sessions')
          return envelope({'sessionId': 's-new'});
        if (method == 'GET' && path == '/api/sessions/a%20b%2Fc/events')
          return envelope([]);
        if (method == 'POST' && path == '/api/sessions/s1/messages') {
          return envelope({'status': 'completed'});
        }
        if (method == 'POST' && path == '/api/sessions/s1/rename')
          return envelope({});
        if (method == 'POST' && path == '/api/sessions/s1/fork') {
          return envelope({'sessionId': 's-child'});
        }
        if (method == 'POST' && path == '/api/sessions/s1/tool-mode')
          return envelope({});
        if (method == 'POST' && path == '/api/sessions/s1/cancel') {
          return envelope({'cancelling': true});
        }
        if (method == 'POST' && path == '/api/sessions/s1/pin')
          return envelope({});
        if (method == 'DELETE' && path == '/api/sessions/s1')
          return envelope({});
        return null;
      },
      (client, mock) async {
        expect(
            await client.listSessions(),
            equals([
              {'id': 's1'}
            ]));
        expect(await client.createSession('/tmp/w'),
            equals({'sessionId': 's-new'}));
        expect(jsonBody(mock), equals({'cwd': '/tmp/w'}));
        expect(await client.getSessionEvents('a b/c'), equals([]));
        expect(
            lastRequest(mock).path, equals('/api/sessions/a%20b%2Fc/events'));
        expect(await client.sendMessage('s1', '你好'),
            equals({'status': 'completed'}));
        expect(jsonBody(mock), equals({'text': '你好'}));
        await client.renameSession('s1', '标题');
        expect(jsonBody(mock), equals({'title': '标题'}));
        expect(
            await client.forkSession('s1'), equals({'sessionId': 's-child'}));
        expect(jsonBody(mock), equals({}));
        await client.forkSession('s1', 7);
        expect(jsonBody(mock), equals({'atSeq': 7}));
        await client.setToolMode('s1', 'ptc');
        expect(jsonBody(mock), equals({'mode': 'ptc'}));
        expect(await client.cancelSession('s1'), equals({'cancelling': true}));
        await client.sessionLedgerOp('s1', 'pin');
        expect(lastRequest(mock).path, equals('/api/sessions/s1/pin'));
        await client.deleteSession('s1');
        expect(lastRequest(mock).method, equals('DELETE'));
      },
    );
  });

  test('sendMessageParts posts the resolved part list', () async {
    await withMock(
      (method, path) => method == 'POST' && path == '/api/sessions/s1/messages'
          ? envelope({'status': 'completed'})
          : null,
      (client, mock) async {
        await client.sendMessageParts('s1', '看图', [
          {'type': 'text', 'text': '看图'},
          {'type': 'image', 'receiptId': 'r1'},
          {'type': 'file', 'receiptId': 'r2'},
        ]);
        expect(
            jsonBody(mock),
            equals({
              'text': '看图',
              'parts': [
                {'type': 'text', 'text': '看图'},
                {'type': 'image', 'receiptId': 'r1'},
                {'type': 'file', 'receiptId': 'r2'},
              ],
            }));
      },
    );
  });

  test('uploadFile posts raw bytes with query params and returns the receipt',
      () async {
    final payload = utf8.encode('attachment file body');
    await withMock(
      (method, path) =>
          method == 'POST' && path == '/api/session/uploadFileBinary'
              ? envelope({
                  'receiptId': 'r9',
                  'attachment': {'name': 'notes.txt', 'bytes': 20},
                })
              : null,
      (client, mock) async {
        final receipt = await client.uploadFile(
          payload,
          'notes.txt',
          sessionId: 's1',
          mediaType: 'text/plain',
        );
        expect(
            receipt,
            equals({
              'receiptId': 'r9',
              'attachment': {'name': 'notes.txt', 'bytes': 20},
            }));
        final request = lastRequest(mock);
        expect(request.query['name'], equals('notes.txt'));
        expect(request.query['sessionId'], equals('s1'));
        expect(request.query['mediaType'], equals('text/plain'));
        expect(request.headers['content-type'],
            equals('application/octet-stream'));
        expect(utf8.decode(request.body), equals('attachment file body'));
      },
    );
  });

  test('getAttachment returns the raw bytes and refuses 404', () async {
    final png = [0x89, 0x50, 0x4e, 0x47];
    await withMock(
      (method, path) {
        if (method == 'GET' && path == '/api/attachments/a1') {
          return MockReply(status: 200, bytes: png);
        }
        if (method == 'GET' && path == '/api/attachments/nope') {
          return MockReply(
              status: 404, json: {'ok': false, 'error': 'no such attachment'});
        }
        return null;
      },
      (client, _) async {
        final bytes = await client.getAttachment('a1');
        expect(bytes, equals(png));
        await expectLater(
            client.getAttachment('nope'), throwsA(harnessError(status: 404)));
      },
    );
  });

  test('references and skills shape their queries and bodies', () async {
    await withMock(
      (method, path) {
        if (method == 'GET' && path == '/api/references') {
          return envelope([
            {'path': 'a.ts', 'kind': 'file'},
          ]);
        }
        if (method == 'GET' && path == '/api/skills') return envelope([]);
        if (method == 'GET' && path == '/api/skills/manage') {
          return envelope({'roots': [], 'skills': []});
        }
        if (method == 'POST' && path == '/api/skills/manage')
          return envelope({'name': 'greeter'});
        if (method == 'POST' && path == '/api/skills/manage/import')
          return envelope({});
        if (method == 'DELETE' && path == '/api/skills/manage/greeter')
          return envelope({});
        return null;
      },
      (client, mock) async {
        await client.listReferences('s1', 'nested');
        expect(lastRequest(mock).query['sessionId'], equals('s1'));
        expect(lastRequest(mock).query['q'], equals('nested'));
        await client.listSkills('s2');
        expect(lastRequest(mock).query['sessionId'], equals('s2'));
        await client.listManagedSkills();
        await client.createSkill(
            name: 'greeter', description: 'Says hello', body: '# Greeter');
        expect(
            jsonBody(mock),
            equals({
              'name': 'greeter',
              'description': 'Says hello',
              'body': '# Greeter',
            }));
        await client.importSkill('/tmp/skill');
        expect(jsonBody(mock), equals({'path': '/tmp/skill'}));
        await client.deleteSkill('greeter');
        expect(lastRequest(mock).method, equals('DELETE'));
      },
    );
  });

  test('workspace methods cover create/rename/insert/reorder/delete', () async {
    await withMock(
      (method, path) {
        if (method == 'GET' && path == '/api/workspaces') {
          return envelope({'accounts': [], 'archived': [], 'pinned': []});
        }
        if (method == 'POST' && path == '/api/workspaces') {
          return envelope({
            'workspace': {'id': 'w1'},
            'created': true,
          });
        }
        if (method == 'POST' && path == '/api/workspaces/initialize-default') {
          return envelope({'created': false});
        }
        if (method == 'POST' && path == '/api/workspaces/reorder')
          return envelope({});
        if (method == 'POST' && path == '/api/workspaces/w1/rename')
          return envelope({});
        if (method == 'POST' && path == '/api/workspaces/w1/insert-session')
          return envelope({});
        if (method == 'DELETE' && path == '/api/workspaces/w1')
          return envelope({});
        return null;
      },
      (client, mock) async {
        await client.listWorkspaces();
        await client.createWorkspace('/tmp/proj');
        expect(jsonBody(mock), equals({'path': '/tmp/proj'}));
        await client.initializeDefaultWorkspaces();
        await client.reorderWorkspace('w1', 'w0');
        expect(jsonBody(mock), equals({'id': 'w1', 'beforeId': 'w0'}));
        await client.reorderWorkspace('w1');
        expect(jsonBody(mock), equals({'id': 'w1'}));
        await client.renameWorkspace('w1', '项目');
        expect(jsonBody(mock), equals({'title': '项目'}));
        await client.insertSessionBefore('w1', 's2', 's1');
        expect(jsonBody(mock),
            equals({'sessionId': 's2', 'beforeSessionId': 's1'}));
        await client.insertSessionBefore('w1', 's2');
        expect(jsonBody(mock), equals({'sessionId': 's2'}));
        await client.deleteWorkspace('w1');
        expect(lastRequest(mock).method, equals('DELETE'));
      },
    );
  });

  test('plugin surfaces: install job, toggles, detail, update, remove',
      () async {
    await withMock(
      (method, path) {
        if (method == 'GET' && path == '/api/plugins') return envelope([]);
        if (method == 'POST' && path == '/api/plugins/install') {
          return envelope({'requestId': 'pi-1', 'started': true});
        }
        if (method == 'GET' && path == '/api/plugins/install/pi-1') {
          return envelope({'status': 'done'});
        }
        if (method == 'POST' && path == '/api/plugins/install/cancel') {
          return envelope({'status': 'not-running'});
        }
        if (method == 'POST' && path == '/api/plugins/install/inspect')
          return envelope({});
        if (method == 'GET' && path == '/api/plugins/versions') {
          return envelope({
            'versions': ['1.0.0']
          });
        }
        if (method == 'POST' && path == '/api/plugins/pack/enable')
          return envelope({});
        if (method == 'POST' && path == '/api/plugins/pack/entries/e1/disable')
          return envelope({});
        if (method == 'GET' && path == '/api/plugins/pack/detail')
          return envelope({});
        if (method == 'POST' && path == '/api/plugins/pack/update')
          return envelope({});
        if (method == 'DELETE' && path == '/api/plugins/pack')
          return envelope({});
        return null;
      },
      (client, mock) async {
        await client.listPlugins('go');
        expect(lastRequest(mock).query['language'], equals('go'));
        expect(
          await client.installPlugin('npm:dodobit-time',
              enabled: true, requestId: 'pi-1'),
          equals({'requestId': 'pi-1', 'started': true}),
        );
        expect(
            jsonBody(mock),
            equals({
              'spec': 'npm:dodobit-time',
              'enabled': true,
              'requestId': 'pi-1',
            }));
        await client.installStatus('pi-1');
        await client.cancelInstall('pi-1');
        expect(jsonBody(mock), equals({'requestId': 'pi-1'}));
        await client.inspectPlugin('npm:dodobit-time');
        expect(jsonBody(mock), equals({'spec': 'npm:dodobit-time'}));
        expect(await client.listPluginVersions('pack'), equals(['1.0.0']));
        expect(lastRequest(mock).query['name'], equals('pack'));
        await client.setPluginEnabled('pack', true);
        await client.setPluginEntryEnabled('pack', 'e1', false);
        expect(lastRequest(mock).path,
            equals('/api/plugins/pack/entries/e1/disable'));
        await client.pluginDetail('pack', 'rust');
        expect(lastRequest(mock).query['language'], equals('rust'));
        await client.updatePlugin('pack', '1.1.0');
        expect(jsonBody(mock), equals({'version': '1.1.0'}));
        await client.updatePlugin('pack');
        expect(jsonBody(mock), equals({}));
        await client.removePlugin('pack');
        expect(lastRequest(mock).method, equals('DELETE'));
      },
    );
  });

  test('mcp and plugin-market methods build their requests', () async {
    await withMock(
      (method, path) {
        if (method == 'GET' && path == '/api/mcp')
          return envelope({'servers': []});
        if (method == 'POST' && path == '/api/mcp') {
          return envelope({'name': 'fs', 'connected': false});
        }
        if (method == 'POST' && path == '/api/mcp/fs/reconnect')
          return envelope({});
        if (method == 'DELETE' && path == '/api/mcp/fs') return envelope({});
        if (method == 'GET' && path == '/api/plugin-market/indexes') {
          return envelope({'indexes': []});
        }
        if (method == 'POST' && path == '/api/plugin-market/indexes') {
          return envelope({'indexes': []});
        }
        if (method == 'POST' && path == '/api/plugin-market/search')
          return envelope({});
        if (method == 'GET' && path == '/api/plugin-market/detail')
          return envelope({});
        return null;
      },
      (client, mock) async {
        await client.listMcpServers();
        await client.addMcpServer(
            name: 'fs', command: 'npx', args: ['-y', 'fs-mcp'], enabled: false);
        expect(
            jsonBody(mock),
            equals({
              'name': 'fs',
              'command': 'npx',
              'args': ['-y', 'fs-mcp'],
              'enabled': false,
            }));
        await client.reconnectMcpServer('fs');
        await client.removeMcpServer('fs');
        expect(lastRequest(mock).method, equals('DELETE'));
        await client.listMarketIndexes();
        await client.setMarketIndexes(['https://example/index.json']);
        expect(
            jsonBody(mock),
            equals({
              'urls': ['https://example/index.json']
            }));
        await client.searchMarket('https://example/index.json', 'time', 'go');
        expect(
            jsonBody(mock),
            equals({
              'url': 'https://example/index.json',
              'query': 'time',
              'language': 'go',
            }));
        await client.marketEntryDetail(
            'https://example/index.json', 'time', '1.2.0', 'dart');
        final request = lastRequest(mock);
        expect(request.query['url'], equals('https://example/index.json'));
        expect(request.query['version'], equals('1.2.0'));
        expect(request.query['language'], equals('dart'));
      },
    );
  });

  test('providers, endpoint probe, config and policy build their payloads',
      () async {
    await withMock(
      (method, path) {
        if (method == 'GET' && path == '/api/providers') {
          return envelope({'providers': [], 'activeProvider': null});
        }
        if (method == 'PUT' && path == '/api/providers') return envelope({});
        if (method == 'POST' && path == '/api/providers/activate')
          return envelope({});
        if (method == 'GET' && path == '/api/endpoint/models') {
          return envelope({'url': 'http://x/models', 'models': []});
        }
        if (method == 'GET' && path == '/api/config') {
          return envelope({'mode': 'mock', 'hasApiKey': false});
        }
        if (method == 'PUT' && path == '/api/config') return envelope({});
        if (method == 'PUT' && path == '/api/policy') return envelope({});
        if (method == 'POST' && path == '/api/decisions/d1')
          return envelope({'delivered': true});
        if (method == 'POST' && path == '/api/service/restart')
          return envelope({'restarted': true});
        return null;
      },
      (client, mock) async {
        await client.listProviders();
        final ops = [
          {
            'op': 'set',
            'route': 'starter',
            'profile': {'baseUrl': 'https://starter.example/v1'},
          },
          {'op': 'set-key', 'route': 'starter', 'apiKey': 'sk-1'},
          {'op': 'unset-key', 'route': 'starter'},
          {'op': 'unset', 'route': 'starter'},
        ];
        await client.updateProviders(ops);
        expect(jsonBody(mock), equals({'ops': ops}));
        await client.activateProvider('starter', 'starter-chat');
        expect(jsonBody(mock),
            equals({'route': 'starter', 'model': 'starter-chat'}));
        await client.endpointModels(
          baseURL: 'http://x/v1',
          apiKey: 'k',
          headers: {'X-Lab': '1'},
        );
        final probe = lastRequest(mock);
        expect(probe.query['baseURL'], equals('http://x/v1'));
        expect(probe.query['apiKey'], equals('k'));
        expect(
            jsonDecode(probe.query['headers'] ?? '{}'), equals({'X-Lab': '1'}));
        final config = await client.getConfig();
        expect(config['mode'], equals('mock'));
        await client.updateConfig({'mode': 'openai', 'model': 'deepseek-chat'});
        expect(jsonBody(mock),
            equals({'mode': 'openai', 'model': 'deepseek-chat'}));
        await client.setPolicy('never');
        expect(jsonBody(mock), equals({'policy': 'never'}));
        await client.answerDecision('d1', {'action': 'allow'});
        expect(lastRequest(mock).path, equals('/api/decisions/d1'));
        await client.restartService();
        expect(lastRequest(mock).path, equals('/api/service/restart'));
      },
    );
  });
}
