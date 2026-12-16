// M3 integration tests: the openai dispatch path — streaming SSE → NDJSON
// records fed live into the wasm assembler, retry policy, error propagation,
// and attachment dataUrl resolution — against a local stub server.

import test from 'node:test'
import assert from 'node:assert/strict'
import http from 'node:http'
import { type EmitFrame } from '../src/index.ts'
import { bootHarness } from './helpers.ts'

interface StubRequest {
  method: string
  url: string
  headers: Record<string, string | string[] | undefined>
  body: {
    model?: string
    messages?: { role?: string; content?: unknown; tool_calls?: unknown }[]
    stream?: boolean
    tools?: unknown
  }
}

/** One stub server per test: SSE chat-completions with scripted responses. */
async function startStub(
  responses: Array<(request: StubRequest) => { status?: number; body?: string; sse?: unknown[] }>,
): Promise<{ port: number; requests: StubRequest[]; close: () => Promise<void> }> {
  const requests: StubRequest[] = []
  const server = http.createServer((req, res) => {
    const chunks: Buffer[] = []
    req.on('data', (chunk: Buffer) => chunks.push(chunk))
    req.on('end', () => {
      const record: StubRequest = {
        method: req.method ?? '',
        url: req.url ?? '',
        headers: req.headers,
        body: JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}'),
      }
      requests.push(record)
      const scripted = responses[Math.min(requests.length - 1, responses.length - 1)](record)
      if (scripted.sse) {
        res.writeHead(scripted.status ?? 200, { 'content-type': 'text/event-stream' })
        for (const event of scripted.sse) res.write(`data: ${JSON.stringify(event)}\n\n`)
        res.write('data: [DONE]\n\n')
        res.end()
      } else {
        res.writeHead(scripted.status ?? 500, { 'content-type': 'application/json' })
        res.end(scripted.body ?? '{}')
      }
    })
  })
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve))
  const port = (server.address() as { port: number }).port
  return {
    port,
    requests,
    close: () => new Promise((resolve) => server.close(() => resolve())),
  }
}

function sseChunk(delta: Record<string, unknown>, finish?: string, usage?: Record<string, unknown>): Record<string, unknown> {
  const payload: Record<string, unknown> = { choices: [{ delta, ...(finish ? { finish_reason: finish } : {}) }] }
  if (usage) payload.usage = usage
  return payload
}

test('openai: streaming turn consumes SSE deltas as assistant-stream chunks', async (t) => {
  const stub = await startStub([
    () => ({
      sse: [
        sseChunk({ reasoning_content: '思考中' }),
        sseChunk({ content: '你好' }),
        sseChunk({ content: '，来自 stub。' }),
        sseChunk({}, 'stop', { prompt_tokens: 9, completion_tokens: 7, total_tokens: 16 }),
      ],
    }),
  ])
  t.after(() => stub.close())

  const backend = await bootHarness(t, {
    config: { mode: 'openai', baseUrl: `http://127.0.0.1:${stub.port}`, apiKey: 'test-key', model: 'stub-model' },
  })

  const frames: EmitFrame[] = []
  backend.onEvent((frame) => frames.push(frame))
  const { sessionId } = await backend.createSession()
  const result = await backend.sendMessage(sessionId, '你好 stub')
  assert.equal(typeof result.status, 'string')

  // The request spoke the OpenAI dialect.
  assert.equal(stub.requests.length, 1)
  const request = stub.requests[0]
  assert.equal(request.url, '/chat/completions')
  assert.equal(request.body.stream, true)
  assert.equal(request.body.model, 'stub-model')
  assert.equal(request.headers.authorization, 'Bearer test-key')
  const lastUser = (request.body.messages ?? []).at(-1) as { role?: string; content?: string }
  assert.equal(lastUser?.role, 'user')
  assert.equal(lastUser?.content, '你好 stub')

  // The reply streams: multiple assistant-stream notifications, then the
  // durable assistant message carries the full text.
  const streamFrames = frames.filter(
    (frame): frame is Extract<EmitFrame, { type: 'agent-notification' }> =>
      frame.type === 'agent-notification' && frame.notification.name === 'assistant-stream',
  )
  assert.ok(streamFrames.length >= 4, `stream frames: ${streamFrames.length}`)
  const chunkKinds = streamFrames
    .map((frame) => frame.notification.frame)
    .filter((frame) => frame?.kind === 'chunk')
    .map((frame) => (frame as { chunk: { t: string } }).chunk.t)
  assert.ok(chunkKinds.includes('reasoning'))
  assert.ok(chunkKinds.includes('text'))
  assert.ok(chunkKinds.includes('usage'))
  assert.ok(chunkKinds.includes('finish'))

  const events = await backend.getSessionEvents(sessionId)
  const assistant = events.find((event) => event.type === 'assistant/message')
  assert.ok(JSON.stringify(assistant).includes('你好，来自 stub。'), 'assistant text missing')
})

test('openai: {session} header placeholder resolves to the session id', async (t) => {
  const stub = await startStub([
    () => ({ sse: [sseChunk({ content: 'ok' }), sseChunk({}, 'stop')] }),
  ])
  t.after(() => stub.close())
  const backend = await bootHarness(t, {
    config: {
      mode: 'openai',
      baseUrl: `http://127.0.0.1:${stub.port}`,
      apiKey: 'k',
      model: 'm',
      headers: { 'x-opencode-session': '{session}' },
    },
  })
  const { sessionId } = await backend.createSession()
  await backend.sendMessage(sessionId, 'hi')
  assert.equal(stub.requests[0].headers['x-opencode-session'], sessionId)
})

test('openai: retryable 5xx retries and then completes', async (t) => {
  const stub = await startStub([
    () => ({ status: 503, body: JSON.stringify({ error: { message: 'overloaded' } }) }),
    () => ({ sse: [sseChunk({ content: 'recovered' }), sseChunk({}, 'stop')] }),
  ])
  t.after(() => stub.close())
  const backend = await bootHarness(t, {
    config: { mode: 'openai', baseUrl: `http://127.0.0.1:${stub.port}`, apiKey: 'k', model: 'm' },
  })
  const { sessionId } = await backend.createSession()
  const result = await backend.sendMessage(sessionId, 'retry me')
  assert.equal(typeof result.status, 'string')
  assert.equal(stub.requests.length, 2, 'expected one retry')
  const events = await backend.getSessionEvents(sessionId)
  assert.ok(JSON.stringify(events).includes('recovered'))
})

test('openai: definitive 4xx fails the turn with the provider message', async (t) => {
  const stub = await startStub([
    () => ({ status: 401, body: JSON.stringify({ error: { message: 'bad api key' } }) }),
  ])
  t.after(() => stub.close())
  const backend = await bootHarness(t, {
    config: { mode: 'openai', baseUrl: `http://127.0.0.1:${stub.port}`, apiKey: 'wrong', model: 'm' },
  })
  const { sessionId } = await backend.createSession()
  await backend.sendMessage(sessionId, 'will fail')
  const events = await backend.getSessionEvents(sessionId)
  assert.ok(JSON.stringify(events).includes('bad api key'), 'provider error text missing from events')
  assert.equal(stub.requests.length, 1, '4xx must not retry')
})

test('openai: image attachments resolve to data URLs in the provider request', async (t) => {
  const stub = await startStub([
    () => ({ sse: [sseChunk({ content: 'saw the image' }), sseChunk({}, 'stop')] }),
  ])
  t.after(() => stub.close())
  const backend = await bootHarness(t, {
    config: { mode: 'openai', baseUrl: `http://127.0.0.1:${stub.port}`, apiKey: 'k', model: 'm' },
  })
  const png = Buffer.from(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
    'base64',
  )
  const image = backend.uploadFile(png, 'dot.png', { mediaType: 'image/png' })
  const { sessionId } = await backend.createSession()
  await backend.sendMessageParts(sessionId, 'what is this?', [{ type: 'image', receiptId: image.receiptId }])
  const lastUser = (stub.requests[0].body.messages ?? []).at(-1) as {
    content?: { type: string; text?: string; image_url?: { url: string } }[]
  }
  assert.ok(Array.isArray(lastUser?.content))
  assert.equal(lastUser.content[0].type, 'text')
  assert.equal(lastUser.content[0].text, 'what is this?')
  assert.equal(lastUser.content[1].type, 'image_url')
  assert.ok((lastUser.content[1].image_url?.url ?? '').startsWith('data:image/png;base64,'))
})
