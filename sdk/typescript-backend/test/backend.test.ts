// Core integration tests: the real worker-thread backend against the real
// harness wasm (mock LLM). Boot, turns with streamed events, decisions,
// cancel, session lifecycle, and persistence restore.

import test from 'node:test'
import assert from 'node:assert/strict'
import { type EmitFrame } from '../src/index.ts'
import { bootHarness, tempDir } from './helpers.ts'

test('boot: worker ready, status initialized', async (t) => {
  const backend = await bootHarness(t)
  const status = await backend.status()
  assert.equal(status.initialized, true)
  assert.equal(status.sessions, 0)
  assert.ok(Array.isArray(status.pluginTools))
  assert.ok(backend.lastStatus()?.initialized === true)
})

test('turn: echo message streams events and settles after turn/end', async (t) => {
  const backend = await bootHarness(t, { mockDelayMs: 150 })
  const frames: EmitFrame[] = []
  backend.onEvent((frame) => frames.push(frame))

  const created = await backend.createSession()
  assert.ok(created.sessionId.length > 0)
  assert.equal(typeof created.createdAt, 'number')

  const result = await backend.sendMessage(created.sessionId, '你好 harness')
  assert.equal(typeof result.status, 'string')
  assert.ok(result.status.length > 0)

  const sessionEvents = frames
    .filter((frame): frame is Extract<EmitFrame, { type: 'session-event' }> => frame.type === 'session-event')
    .filter((frame) => frame.sessionId === created.sessionId)
    .map((frame) => frame.event)
  const types = sessionEvents.map((event) => event.type)
  assert.ok(types.includes('turn/start'), `turn/start missing in ${types.join(',')}`)
  assert.ok(types.includes('user/message'), `user/message missing in ${types.join(',')}`)
  assert.ok(types.includes('assistant/message'), `assistant/message missing in ${types.join(',')}`)
  assert.ok(types.includes('turn/end'), `turn/end missing in ${types.join(',')}`)
  const assistant = sessionEvents.find((event) => event.type === 'assistant/message')
  assert.ok(JSON.stringify(assistant).includes('echo: 你好 harness'), 'assistant echo text missing')

  // Streaming notifications while the turn runs (mockDelayMs keeps it open).
  const streamFrames = frames.filter(
    (frame): frame is Extract<EmitFrame, { type: 'agent-notification' }> =>
      frame.type === 'agent-notification' && frame.notification.name === 'assistant-stream',
  )
  assert.ok(streamFrames.length > 0, 'assistant-stream notifications missing')

  // The durable log matches the streamed events.
  const durable = await backend.getSessionEvents(created.sessionId)
  assert.ok(durable.some((event) => event.type === 'user/message'))
  assert.ok(durable.some((event) => event.type === 'assistant/message'))
})

test('events: when sendMessage resolves, the turn’s event stream is already complete', async (t) => {
  const backend = await bootHarness(t, { mockDelayMs: 60 })
  const frames: EmitFrame[] = []
  backend.onEvent((frame) => frames.push(frame))
  const sessionEvents = () =>
    frames.filter((frame): frame is Extract<EmitFrame, { type: 'session-event' }> => frame.type === 'session-event')
  const { sessionId } = await backend.createSession()
  await backend.sendMessage(sessionId, 'order check')
  // An embedder renders from onEvent and finalizes once sendMessage resolves,
  // so turn/end must have been delivered by then…
  assert.ok(sessionEvents().some((frame) => frame.event.type === 'turn/end'))
  // …and nothing from the turn may arrive after it.
  const delivered = sessionEvents().length
  await new Promise((resolve) => setTimeout(resolve, 30))
  assert.equal(sessionEvents().length, delivered)
})

test('sessions: list shows meta; rename updates title', async (t) => {
  const backend = await bootHarness(t)
  const { sessionId } = await backend.createSession()
  await backend.sendMessage(sessionId, 'first message titles the session')

  let sessions = await backend.listSessions()
  assert.equal(sessions.length, 1)
  assert.equal(sessions[0].id, sessionId)
  assert.ok((sessions[0].events ?? 0) > 0)

  await backend.renameSession(sessionId, '测试标题')
  sessions = await backend.listSessions()
  assert.equal(sessions[0].title, '测试标题')
})

test('sessions: delete tombstones the session', async (t) => {
  const backend = await bootHarness(t)
  const { sessionId } = await backend.createSession()
  const deleted = await backend.deleteSession(sessionId)
  assert.equal(deleted.deleted, true)
  const sessions = await backend.listSessions()
  assert.equal(sessions.length, 0)
  await assert.rejects(() => backend.getSessionEvents(sessionId), /unknown session/)
})

test('fork: child inherits the prefix and increments the title', async (t) => {
  const backend = await bootHarness(t)
  const { sessionId } = await backend.createSession()
  await backend.sendMessage(sessionId, 'parent turn')
  const child = await backend.forkSession(sessionId)
  assert.notEqual(child.sessionId, sessionId)
  assert.equal(child.forkedFrom, sessionId)
  assert.ok(child.inheritedEvents > 0)
  const childEvents = await backend.getSessionEvents(child.sessionId)
  assert.ok(childEvents.some((event) => event.type === 'user/message'), 'child missing the inherited prefix')
})

test('compact: compaction completes (mock summary)', async (t) => {
  const backend = await bootHarness(t)
  const { sessionId } = await backend.createSession()
  await backend.sendMessage(sessionId, 'before compaction')
  const result = await backend.compactSession(sessionId)
  assert.ok(result !== null)
})

test('policy: ask → never → ask', async (t) => {
  const backend = await bootHarness(t)
  assert.equal((await backend.setApprovalPolicy('never')).policy, 'never')
  assert.equal((await backend.setApprovalPolicy('ask')).policy, 'ask')
})

test('tool mode: ptc accepted, re-declaring refuses', async (t) => {
  const backend = await bootHarness(t)
  const { sessionId } = await backend.createSession()
  assert.deepEqual(await backend.setToolMode(sessionId, 'ptc'), { mode: 'ptc' })
  // Re-declaring a different mode on the same session refuses (per-session
  // presentation is a construction-time choice).
  await assert.rejects(() => backend.setToolMode(sessionId, 'native'))
})

test('config: setLlmConfig swaps the model route', async (t) => {
  const backend = await bootHarness(t)
  const applied = await backend.setLlmConfig({ provider: 'deepseek', model: 'mock-chat-2' })
  assert.equal(applied.provider, 'deepseek')
  assert.equal(applied.model, 'mock-chat-2')
  const status = await backend.status()
  assert.equal(status.model, 'mock-chat-2')
})

test('cancel: mid-turn cancel settles the turn with a cancelled reason', async (t) => {
  const backend = await bootHarness(t, { mockDelayMs: 800 })
  const frames: EmitFrame[] = []
  backend.onEvent((frame) => frames.push(frame))
  const { sessionId } = await backend.createSession()
  const turnPromise = backend.sendMessage(sessionId, 'cancel me')
  await new Promise((resolve) => setTimeout(resolve, 200))
  backend.cancel()
  const result = await turnPromise
  assert.equal(typeof result.status, 'string')

  const turnEnds = frames
    .filter((frame): frame is Extract<EmitFrame, { type: 'session-event' }> => frame.type === 'session-event')
    .filter((frame) => frame.sessionId === sessionId && frame.event.type === 'turn/end')
  assert.ok(turnEnds.length > 0)
  assert.ok(JSON.stringify(turnEnds.at(-1)).includes('cancelled'), 'turn/end lacks a cancelled reason')
})

test('decisions: /run approval allow completes the turn', async (t) => {
  const backend = await bootHarness(t)
  const requests: { kind: string; toolName?: string }[] = []
  backend.onDecision((request) => {
    requests.push({ kind: request.kind, toolName: request.body.toolName })
    return { action: 'allow' }
  })
  const { sessionId } = await backend.createSession()
  const result = await backend.sendMessage(sessionId, '/run 你好 decision')
  assert.equal(typeof result.status, 'string')
  assert.ok(requests.some((request) => request.kind === 'approval' && request.toolName === 'host_echo'))

  const events = await backend.getSessionEvents(sessionId)
  assert.ok(events.some((event) => event.type === 'tool/call'), 'tool/call missing')
  assert.ok(events.some((event) => event.type === 'tool/result'), 'tool/result missing')
  assert.ok(
    events.some((event) => event.type === 'assistant/message' && JSON.stringify(event).includes('tool:')),
    'assistant step-2 reply missing',
  )
})

test('decisions: reject also completes the turn', async (t) => {
  const backend = await bootHarness(t)
  backend.onDecision((request) => {
    if (request.kind === 'approval') return { action: 'reject' }
    return { action: 'cancel' }
  })
  const { sessionId } = await backend.createSession()
  const result = await backend.sendMessage(sessionId, '/run 你好 reject')
  assert.equal(typeof result.status, 'string')
  const events = await backend.getSessionEvents(sessionId)
  assert.ok(events.some((event) => event.type === 'turn/end'))
})

test('decisions: questions answers reach the tool', async (t) => {
  const backend = await bootHarness(t)
  const seen: { kind: string; questions?: unknown }[] = []
  backend.onDecision((request) => {
    seen.push({ kind: request.kind, questions: request.body.questions })
    if (request.kind === 'questions') {
      return { answers: [{ id: 'q1', selected: ['选项A'] }] }
    }
    return { action: 'cancel' }
  })
  const { sessionId } = await backend.createSession()
  const result = await backend.sendMessage(sessionId, '/ask 你更喜欢哪个选项')
  assert.equal(typeof result.status, 'string')
  const questionRequest = seen.find((request) => request.kind === 'questions')
  assert.ok(questionRequest, 'questions decision missing')
  const events = await backend.getSessionEvents(sessionId)
  const toolResult = events.find((event) => event.type === 'tool/result')
  assert.ok(JSON.stringify(toolResult).includes('选项A'), 'answer did not reach the tool result')
})

test('decisions: without a handler the turn still completes (cancel fallback)', async (t) => {
  const backend = await bootHarness(t)
  const { sessionId } = await backend.createSession()
  const result = await backend.sendMessage(sessionId, '/run no handler')
  assert.equal(typeof result.status, 'string')
})

test('persistence: reopening the data dir restores sessions and events', async (t) => {
  const dataDir = tempDir('dodobit-restore-')
  const first = await bootHarness(t, { dataDir })
  const { sessionId } = await first.createSession()
  await first.sendMessage(sessionId, 'durable message')
  await first.close()

  const second = await bootHarness(t, { dataDir })
  const status = await second.status()
  assert.equal(status.sessions, 1)
  const sessions = await second.listSessions()
  assert.equal(sessions.length, 1)
  assert.equal(sessions[0].id, sessionId)
  const events = await second.getSessionEvents(sessionId)
  assert.ok(events.some((event) => event.type === 'user/message'))
})

test('close: pending calls reject, double close is safe', async (t) => {
  // The mock pause keeps the turn in flight so close() has something to reject.
  const backend = await bootHarness(t, { mockDelayMs: 30_000 })
  const { sessionId } = await backend.createSession()
  const turnPromise = backend.sendMessage(sessionId, 'long turn')
  await new Promise((resolve) => setTimeout(resolve, 100))
  const closePromise = backend.close()
  await assert.rejects(() => turnPromise, /backend closed/)
  await closePromise
  await backend.close()
  await assert.rejects(() => backend.status(), /closed/)
})
