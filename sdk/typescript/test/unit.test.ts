// Adapter unit tests: envelope handling, error mapping, and per-method HTTP
// shapes against an in-process mock (sdk/CONTRACT.md §1–2).

import assert from 'node:assert/strict'
import test from 'node:test'
import { HarnessClient } from '../src/client.ts'
import { HarnessError } from '../src/errors.ts'
import { startMock, type MockReply, type MockServer } from './mock.ts'

const envelope = (data: unknown) => ({ status: 200, json: { ok: true, data } })

async function withMock(
  route: (method: string, path: string, request: ReturnType<typeof lastRequest>) => MockReply | undefined,
  run: (client: HarnessClient, mock: MockServer) => Promise<void>,
): Promise<void> {
  const mock = await startMock(route)
  try {
    await run(new HarnessClient(mock.baseUrl), mock)
  } finally {
    await mock.close()
  }
}

function lastRequest(mock: MockServer) {
  return mock.requests[mock.requests.length - 1]
}

function jsonBody(request: { body: Buffer }): Record<string, unknown> {
  return JSON.parse(request.body.toString('utf8'))
}

test('health returns data and surfaces the 503 not-ready refusal', async () => {
  let healthCalls = 0
  await withMock(
    (method, path) => {
      if (method === 'GET' && path === '/healthz') {
        healthCalls += 1
        return healthCalls === 1
          ? envelope({ uptime_s: 3, mode: 'mock' })
          : { status: 503, json: { ok: false, error: 'harness worker not ready' } }
      }
      return undefined
    },
    async (client) => {
      const health = await client.health()
      assert.equal(health.mode, 'mock')
      await assert.rejects(() => client.health(), (error: HarnessError) => {
        assert.equal(error.status, 503)
        assert.equal(error.code, 'harness worker not ready')
        return true
      })
    },
  )
})

test('ok:false with HTTP 200 maps to an adapter error carrying the code', async () => {
  await withMock(
    (method, path) => {
      if (method === 'GET' && path === '/api/sessions') {
        return { status: 200, json: { ok: false, error: 'session/unknown' } }
      }
      return undefined
    },
    async (client) => {
      await assert.rejects(() => client.listSessions(), (error: HarnessError) => {
        assert.equal(error.status, 200)
        assert.equal(error.code, 'session/unknown')
        return true
      })
    },
  )
})

test('non-envelope 500 body falls back to the status line', async () => {
  await withMock(
    () => ({ status: 500, json: { dead: 'beef' } }),
    async (client) => {
      await assert.rejects(() => client.status(), (error: HarnessError) => {
        assert.equal(error.status, 500)
        assert.match(error.message, /http 500/)
        return true
      })
    },
  )
})

test('session methods hit their routes with the right bodies', async () => {
  await withMock(
    (method, path) => {
      if (method === 'GET' && path === '/api/sessions') return envelope([{ id: 's1' }])
      if (method === 'POST' && path === '/api/sessions') return envelope({ sessionId: 's-new' })
      if (method === 'GET' && path === '/api/sessions/a%20b%2Fc/events') return envelope([])
      if (method === 'POST' && path === '/api/sessions/s1/messages') return envelope({ status: 'completed' })
      if (method === 'POST' && path === '/api/sessions/s1/rename') return envelope({})
      if (method === 'POST' && path === '/api/sessions/s1/fork') return envelope({ sessionId: 's-child' })
      if (method === 'POST' && path === '/api/sessions/s1/tool-mode') return envelope({})
      if (method === 'POST' && path === '/api/sessions/s1/cancel') return envelope({ cancelling: true })
      if (method === 'POST' && path === '/api/sessions/s1/pin') return envelope({})
      if (method === 'DELETE' && path === '/api/sessions/s1') return envelope({})
      return undefined
    },
    async (client, mock) => {
      assert.deepEqual(await client.listSessions(), [{ id: 's1' }])
      assert.deepEqual(await client.createSession('/tmp/w'), { sessionId: 's-new' })
      assert.deepEqual(jsonBody(lastRequest(mock)), { cwd: '/tmp/w' })
      assert.deepEqual(await client.getSessionEvents('a b/c'), [])
      assert.equal(mock.requests[mock.requests.length - 1].path, '/api/sessions/a%20b%2Fc/events')
      assert.deepEqual(await client.sendMessage('s1', '你好'), { status: 'completed' })
      assert.deepEqual(jsonBody(lastRequest(mock)), { text: '你好' })
      await client.renameSession('s1', '标题')
      assert.deepEqual(jsonBody(lastRequest(mock)), { title: '标题' })
      assert.deepEqual(await client.forkSession('s1'), { sessionId: 's-child' })
      assert.deepEqual(jsonBody(lastRequest(mock)), {})
      await client.forkSession('s1', 7)
      assert.deepEqual(jsonBody(lastRequest(mock)), { atSeq: 7 })
      await client.setToolMode('s1', 'ptc')
      assert.deepEqual(jsonBody(lastRequest(mock)), { mode: 'ptc' })
      assert.deepEqual(await client.cancelSession('s1'), { cancelling: true })
      await client.sessionLedgerOp('s1', 'pin')
      assert.equal(lastRequest(mock).path, '/api/sessions/s1/pin')
      await client.deleteSession('s1')
      assert.equal(lastRequest(mock).method, 'DELETE')
    },
  )
})

test('sendMessageParts posts the resolved part list', async () => {
  await withMock(
    (method, path) =>
      method === 'POST' && path === '/api/sessions/s1/messages'
        ? envelope({ status: 'completed' })
        : undefined,
    async (client, mock) => {
      await client.sendMessageParts('s1', '看图', [
        { type: 'text', text: '看图' },
        { type: 'image', receiptId: 'r1' },
        { type: 'file', receiptId: 'r2' },
      ])
      assert.deepEqual(jsonBody(lastRequest(mock)), {
        text: '看图',
        parts: [
          { type: 'text', text: '看图' },
          { type: 'image', receiptId: 'r1' },
          { type: 'file', receiptId: 'r2' },
        ],
      })
    },
  )
})

test('uploadFile posts raw bytes with query params and returns the receipt', async () => {
  const payload = Buffer.from('attachment file body')
  await withMock(
    (method, path) =>
      method === 'POST' && path === '/api/session/uploadFileBinary'
        ? envelope({ receiptId: 'r9', attachment: { name: 'notes.txt', bytes: 20 } })
        : undefined,
    async (client, mock) => {
      const receipt = await client.uploadFile(payload, 'notes.txt', {
        sessionId: 's1',
        mediaType: 'text/plain',
      })
      assert.deepEqual(receipt, { receiptId: 'r9', attachment: { name: 'notes.txt', bytes: 20 } })
      const request = lastRequest(mock)
      assert.equal(request.query.get('name'), 'notes.txt')
      assert.equal(request.query.get('sessionId'), 's1')
      assert.equal(request.query.get('mediaType'), 'text/plain')
      assert.equal(request.headers['content-type'], 'application/octet-stream')
      assert.equal(request.body.toString('utf8'), 'attachment file body')
    },
  )
})

test('getAttachment returns the raw bytes and refuses 404', async () => {
  const png = Buffer.from('89504e47', 'hex')
  await withMock(
    (method, path) => {
      if (method === 'GET' && path === '/api/attachments/a1') return { status: 200, bytes: png }
      if (method === 'GET' && path === '/api/attachments/nope') {
        return { status: 404, json: { ok: false, error: 'no such attachment' } }
      }
      return undefined
    },
    async (client) => {
      const bytes = await client.getAttachment('a1')
      assert.ok(Buffer.from(bytes).equals(png))
      await assert.rejects(() => client.getAttachment('nope'), (error: HarnessError) => {
        assert.equal(error.status, 404)
        return true
      })
    },
  )
})

test('references and skills shape their queries and bodies', async () => {
  await withMock(
    (method, path) => {
      if (method === 'GET' && path === '/api/references') return envelope([{ path: 'a.ts', kind: 'file' }])
      if (method === 'GET' && path === '/api/skills') return envelope([])
      if (method === 'GET' && path === '/api/skills/manage') return envelope({ roots: [], skills: [] })
      if (method === 'POST' && path === '/api/skills/manage') return envelope({ name: 'greeter' })
      if (method === 'POST' && path === '/api/skills/manage/import') return envelope({})
      if (method === 'DELETE' && path === '/api/skills/manage/greeter') return envelope({})
      return undefined
    },
    async (client, mock) => {
      await client.listReferences('s1', 'nested')
      const request = lastRequest(mock)
      assert.equal(request.query.get('sessionId'), 's1')
      assert.equal(request.query.get('q'), 'nested')
      await client.listSkills('s2')
      assert.equal(lastRequest(mock).query.get('sessionId'), 's2')
      await client.listManagedSkills()
      await client.createSkill({ name: 'greeter', description: 'Says hello', body: '# Greeter' })
      assert.deepEqual(jsonBody(lastRequest(mock)), { name: 'greeter', description: 'Says hello', body: '# Greeter' })
      await client.importSkill('/tmp/skill')
      assert.deepEqual(jsonBody(lastRequest(mock)), { path: '/tmp/skill' })
      await client.deleteSkill('greeter')
      assert.equal(lastRequest(mock).method, 'DELETE')
    },
  )
})

test('workspace methods cover create/rename/insert/reorder/delete', async () => {
  await withMock(
    (method, path) => {
      if (method === 'GET' && path === '/api/workspaces') return envelope({ accounts: [], archived: [], pinned: [] })
      if (method === 'POST' && path === '/api/workspaces') return envelope({ workspace: { id: 'w1' }, created: true })
      if (method === 'POST' && path === '/api/workspaces/initialize-default') return envelope({ created: false })
      if (method === 'POST' && path === '/api/workspaces/reorder') return envelope({})
      if (method === 'POST' && path === '/api/workspaces/w1/rename') return envelope({})
      if (method === 'POST' && path === '/api/workspaces/w1/insert-session') return envelope({})
      if (method === 'DELETE' && path === '/api/workspaces/w1') return envelope({})
      return undefined
    },
    async (client, mock) => {
      await client.listWorkspaces()
      await client.createWorkspace('/tmp/proj')
      assert.deepEqual(jsonBody(lastRequest(mock)), { path: '/tmp/proj' })
      await client.initializeDefaultWorkspaces()
      await client.reorderWorkspace('w1', 'w0')
      assert.deepEqual(jsonBody(lastRequest(mock)), { id: 'w1', beforeId: 'w0' })
      await client.reorderWorkspace('w1')
      assert.deepEqual(jsonBody(lastRequest(mock)), { id: 'w1' })
      await client.renameWorkspace('w1', '项目')
      assert.deepEqual(jsonBody(lastRequest(mock)), { title: '项目' })
      await client.insertSessionBefore('w1', 's2', 's1')
      assert.deepEqual(jsonBody(lastRequest(mock)), { sessionId: 's2', beforeSessionId: 's1' })
      await client.insertSessionBefore('w1', 's2')
      assert.deepEqual(jsonBody(lastRequest(mock)), { sessionId: 's2' })
      await client.deleteWorkspace('w1')
      assert.equal(lastRequest(mock).method, 'DELETE')
    },
  )
})

test('plugin surfaces: install job, toggles, detail, update, remove', async () => {
  await withMock(
    (method, path) => {
      if (method === 'GET' && path === '/api/plugins') return envelope([])
      if (method === 'POST' && path === '/api/plugins/install') return envelope({ requestId: 'pi-1', started: true })
      if (method === 'GET' && path === '/api/plugins/install/pi-1') return envelope({ status: 'done' })
      if (method === 'POST' && path === '/api/plugins/install/cancel') return envelope({ status: 'not-running' })
      if (method === 'POST' && path === '/api/plugins/install/inspect') return envelope({})
      if (method === 'GET' && path === '/api/plugins/versions') return envelope({ versions: ['1.0.0'] })
      if (method === 'POST' && path === '/api/plugins/pack/enable') return envelope({})
      if (method === 'POST' && path === '/api/plugins/pack/entries/e1/disable') return envelope({})
      if (method === 'GET' && path === '/api/plugins/pack/detail') return envelope({})
      if (method === 'POST' && path === '/api/plugins/pack/update') return envelope({})
      if (method === 'DELETE' && path === '/api/plugins/pack') return envelope({})
      return undefined
    },
    async (client, mock) => {
      await client.listPlugins('go')
      assert.equal(lastRequest(mock).query.get('language'), 'go')
      assert.deepEqual(await client.installPlugin('npm:dodobit-time', { enabled: true, requestId: 'pi-1' }), {
        requestId: 'pi-1',
        started: true,
      })
      assert.deepEqual(jsonBody(lastRequest(mock)), { spec: 'npm:dodobit-time', enabled: true, requestId: 'pi-1' })
      await client.installStatus('pi-1')
      await client.cancelInstall('pi-1')
      assert.deepEqual(jsonBody(lastRequest(mock)), { requestId: 'pi-1' })
      await client.inspectPlugin('npm:dodobit-time')
      assert.deepEqual(jsonBody(lastRequest(mock)), { spec: 'npm:dodobit-time' })
      assert.deepEqual(await client.listPluginVersions('pack'), ['1.0.0'])
      assert.equal(lastRequest(mock).query.get('name'), 'pack')
      await client.setPluginEnabled('pack', true)
      await client.setPluginEntryEnabled('pack', 'e1', false)
      assert.equal(lastRequest(mock).path, '/api/plugins/pack/entries/e1/disable')
      await client.pluginDetail('pack', 'rust')
      assert.equal(lastRequest(mock).query.get('language'), 'rust')
      await client.updatePlugin('pack', '1.1.0')
      assert.deepEqual(jsonBody(lastRequest(mock)), { version: '1.1.0' })
      await client.updatePlugin('pack')
      assert.deepEqual(jsonBody(lastRequest(mock)), {})
      await client.removePlugin('pack')
      assert.equal(lastRequest(mock).method, 'DELETE')
    },
  )
})

test('mcp and plugin-market methods build their requests', async () => {
  await withMock(
    (method, path) => {
      if (method === 'GET' && path === '/api/mcp') return envelope({ servers: [] })
      if (method === 'POST' && path === '/api/mcp') return envelope({ name: 'fs', connected: false })
      if (method === 'POST' && path === '/api/mcp/fs/reconnect') return envelope({})
      if (method === 'DELETE' && path === '/api/mcp/fs') return envelope({})
      if (method === 'GET' && path === '/api/plugin-market/indexes') return envelope({ indexes: [] })
      if (method === 'POST' && path === '/api/plugin-market/indexes') return envelope({ indexes: [] })
      if (method === 'POST' && path === '/api/plugin-market/search') return envelope({})
      if (method === 'GET' && path === '/api/plugin-market/detail') return envelope({})
      return undefined
    },
    async (client, mock) => {
      await client.listMcpServers()
      await client.addMcpServer({ name: 'fs', command: 'npx', args: ['-y', 'fs-mcp'], enabled: false })
      assert.deepEqual(jsonBody(lastRequest(mock)), {
        name: 'fs',
        command: 'npx',
        args: ['-y', 'fs-mcp'],
        enabled: false,
      })
      await client.reconnectMcpServer('fs')
      await client.removeMcpServer('fs')
      assert.equal(lastRequest(mock).method, 'DELETE')
      await client.listMarketIndexes()
      await client.setMarketIndexes(['https://example/index.json'])
      assert.deepEqual(jsonBody(lastRequest(mock)), { urls: ['https://example/index.json'] })
      await client.searchMarket('https://example/index.json', 'time', 'go')
      assert.deepEqual(jsonBody(lastRequest(mock)), { url: 'https://example/index.json', query: 'time', language: 'go' })
      await client.marketEntryDetail('https://example/index.json', 'time', '1.2.0', 'dart')
      const request = lastRequest(mock)
      assert.equal(request.query.get('url'), 'https://example/index.json')
      assert.equal(request.query.get('version'), '1.2.0')
      assert.equal(request.query.get('language'), 'dart')
    },
  )
})

test('providers, endpoint probe, config and policy build their payloads', async () => {
  await withMock(
    (method, path) => {
      if (method === 'GET' && path === '/api/providers') return envelope({ providers: [], activeProvider: null })
      if (method === 'PUT' && path === '/api/providers') return envelope({})
      if (method === 'POST' && path === '/api/providers/activate') return envelope({})
      if (method === 'GET' && path === '/api/endpoint/models') return envelope({ url: 'http://x/models', models: [] })
      if (method === 'GET' && path === '/api/config') return envelope({ mode: 'mock', hasApiKey: false })
      if (method === 'PUT' && path === '/api/config') return envelope({})
      if (method === 'PUT' && path === '/api/policy') return envelope({})
      if (method === 'POST' && path === '/api/decisions/d1') return envelope({ delivered: true })
      if (method === 'POST' && path === '/api/service/restart') return envelope({ restarted: true })
      return undefined
    },
    async (client, mock) => {
      await client.listProviders()
      await client.updateProviders([
        { op: 'set', route: 'starter', profile: { baseUrl: 'https://starter.example/v1' } },
        { op: 'set-key', route: 'starter', apiKey: 'sk-1' },
        { op: 'unset-key', route: 'starter' },
        { op: 'unset', route: 'starter' },
      ])
      assert.deepEqual(jsonBody(lastRequest(mock)), {
        ops: [
          { op: 'set', route: 'starter', profile: { baseUrl: 'https://starter.example/v1' } },
          { op: 'set-key', route: 'starter', apiKey: 'sk-1' },
          { op: 'unset-key', route: 'starter' },
          { op: 'unset', route: 'starter' },
        ],
      })
      await client.activateProvider('starter', 'starter-chat')
      assert.deepEqual(jsonBody(lastRequest(mock)), { route: 'starter', model: 'starter-chat' })
      await client.endpointModels({ baseURL: 'http://x/v1', apiKey: 'k', headers: { 'X-Lab': '1' } })
      const probe = lastRequest(mock)
      assert.equal(probe.query.get('baseURL'), 'http://x/v1')
      assert.equal(probe.query.get('apiKey'), 'k')
      assert.deepEqual(JSON.parse(probe.query.get('headers') ?? '{}'), { 'X-Lab': '1' })
      assert.equal((await client.getConfig()).mode, 'mock')
      await client.updateConfig({ mode: 'openai', model: 'deepseek-chat' })
      assert.deepEqual(jsonBody(lastRequest(mock)), { mode: 'openai', model: 'deepseek-chat' })
      await client.setPolicy('never')
      assert.deepEqual(jsonBody(lastRequest(mock)), { policy: 'never' })
      await client.answerDecision('d1', { action: 'allow' })
      assert.equal(lastRequest(mock).path, '/api/decisions/d1')
      await client.restartService()
      assert.equal(lastRequest(mock).path, '/api/service/restart')
    },
  )
})
