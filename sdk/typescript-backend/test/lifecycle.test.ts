// Lifecycle tests: the behaviours an embedder relies on when things go wrong
// or end — close() during a running LLM request, crashed workers, rogue
// decision handlers, background jobs, boot failures — plus the option knobs.

import test, { type TestContext } from 'node:test'
import assert from 'node:assert/strict'
import fs from 'node:fs'
import http from 'node:http'
import net from 'node:net'
import os from 'node:os'
import path from 'node:path'
import type { Worker } from 'node:worker_threads'
import { HarnessBackendError, startHarness, type EmitFrame } from '../src/index.ts'
import { skillRootsFor } from '../src/runtime/skill-roots.ts'
import { bootHarness, spawnedJobId, tempDir, toolOutcomes } from './helpers.ts'

const SHORT = { timeout: 20_000 }
const shortTest = (name: string, fn: (t: TestContext) => Promise<void>) => test(name, SHORT, fn)

/** Either teardown error: "backend closed" for calls made after the fact, "worker exited" for calls that were pending. */
const teardownError = (error: unknown) =>
  error instanceof HarnessBackendError && ['backend closed', 'worker exit'].includes(error.code ?? '')

function isAlive(pid: number): boolean {
  try {
    process.kill(pid, 0)
    return true
  } catch {
    return false
  }
}

async function until(condition: () => boolean, timeoutMs: number, label: string): Promise<void> {
  const deadline = Date.now() + timeoutMs
  while (!condition()) {
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${label}`)
    await new Promise((resolve) => setTimeout(resolve, 25))
  }
}

/** A chat-completions endpoint that accepts the request and then never answers. */
async function startHangingStub(): Promise<{
  port: number
  requests: () => number
  openSockets: () => number
  close: () => Promise<void>
}> {
  const sockets = new Set<net.Socket>()
  let requests = 0
  const server = http.createServer(() => {
    requests += 1
  })
  server.on('connection', (socket) => {
    sockets.add(socket)
    socket.on('close', () => sockets.delete(socket))
  })
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve))
  return {
    port: (server.address() as { port: number }).port,
    requests: () => requests,
    openSockets: () => sockets.size,
    close: () => {
      for (const socket of sockets) socket.destroy()
      return new Promise((resolve) => server.close(() => resolve()))
    },
  }
}

shortTest('close: does not wait for a running turn; queued and in-flight calls reject', async (t) => {
  const backend = await bootHarness(t, { mockDelayMs: 30_000 })
  const { sessionId } = await backend.createSession()
  const inFlight = backend.sendMessage(sessionId, 'blocked in the mock LLM pause')
  const queued = backend.sendMessage(sessionId, 'queued behind it')
  // Let the worker pick up the first call before closing.
  await new Promise((resolve) => setTimeout(resolve, 150))

  const started = Date.now()
  await backend.close()
  const elapsed = Date.now() - started
  // A call is in flight, so close() must take the forced path (milliseconds),
  // not wait out the graceful-shutdown window.
  assert.ok(elapsed < 1_000, `close took ${elapsed}ms`)
  await assert.rejects(inFlight, teardownError)
  await assert.rejects(queued, teardownError)
  await assert.rejects(backend.status(), teardownError)
  // Idempotent.
  await backend.close()
})

shortTest('close: kills an in-flight LLM request instead of waiting for its deadline', async (t) => {
  const stub = await startHangingStub()
  t.after(() => stub.close())
  const logs: string[] = []
  const backend = await bootHarness(t, {
    logger: (line) => logs.push(line),
    config: { mode: 'openai', baseUrl: `http://127.0.0.1:${stub.port}`, apiKey: 'k', model: 'm' },
    llmTimeoutMs: 60_000,
  })
  const { sessionId } = await backend.createSession()
  const turn = backend.sendMessage(sessionId, 'this request never gets an answer')
  turn.catch(() => {})
  await until(() => stub.requests() > 0, 5_000, 'the stub to receive the request')

  const started = Date.now()
  await backend.close()
  const elapsed = Date.now() - started
  // Without the kill the worker would sit in readSync on the child's pipes
  // until the 60s request deadline; close() would give up on it after 5s.
  assert.ok(!logs.some((line) => line.includes('did not stop')), `worker had to be detached: ${logs.join(' | ')}`)
  assert.ok(elapsed < 1_000, `close took ${elapsed}ms`)
  await until(() => stub.openSockets() === 0, 3_000, 'the LLM child connection to close')
  await assert.rejects(turn, teardownError)
})

shortTest('close: an idle worker stops cleanly and reaps the background jobs it spawned', async (t) => {
  const cwd = tempDir('dodobit-lifecycle-cwd-')
  const pidFile = path.join(cwd, 'job.pid')
  const backend = await bootHarness(t)
  await backend.setApprovalPolicy('never')
  const { sessionId } = await backend.createSession(cwd)
  await backend.sendMessage(sessionId, `/shb sleep 120 & echo $! > ${pidFile}; wait`)
  const pid = Number(fs.readFileSync(pidFile, 'utf8'))
  assert.ok(pid > 0 && isAlive(pid), 'the background job did not start')

  const started = Date.now()
  await backend.close()
  assert.ok(Date.now() - started < 5_000, 'close took too long')
  await until(() => !isAlive(pid), 3_000, 'the background job to be reaped')
})

shortTest('job_kill: signals the whole process group, not just the shell', async (t) => {
  const cwd = tempDir('dodobit-lifecycle-cwd-')
  const pidFile = path.join(cwd, 'job.pid')
  const backend = await bootHarness(t)
  await backend.setApprovalPolicy('never')
  const frames: EmitFrame[] = []
  const unsubscribe = backend.onEvent((frame) => frames.push(frame))
  const { sessionId } = await backend.createSession(cwd)
  const run = async (text: string) => {
    frames.length = 0
    await backend.sendMessage(sessionId, text)
    return toolOutcomes(frames)
  }

  const [spawned] = await run(`/shb sleep 120 & echo $! > ${pidFile}; wait`)
  assert.equal(spawned.isError, false, spawned.text)
  const jobId = spawnedJobId(spawned)
  const pid = Number(fs.readFileSync(pidFile, 'utf8'))
  assert.ok(pid > 0 && isAlive(pid), 'the background job did not start')

  const [killed] = await run(`/jobkill ${jobId}`)
  unsubscribe()
  assert.equal(killed.isError, false, killed.text)
  assert.equal(killed.text, `requested cancellation of job ${jobId}`)
  // SIGTERM to the shell alone would orphan `sleep`; the group signal reaches it.
  await until(() => !isAlive(pid), 3_000, 'the job process tree to die')
})

shortTest('decisions: an answer that cannot serialize degrades to cancel instead of parking the turn', async (t) => {
  const backend = await bootHarness(t)
  backend.onDecision(() => ({ action: 'allow', trace: 1n }))
  const { sessionId } = await backend.createSession()
  const result = await backend.sendMessage(sessionId, '/run must not execute')
  assert.equal(typeof result.status, 'string')
  const events = await backend.getSessionEvents(sessionId)
  const toolResults = events.filter((event) => event.type === 'tool/result')
  assert.equal(toolResults.length, 1, 'the tool was not consulted exactly once')
  assert.ok(JSON.stringify(toolResults).includes('cancelled'), 'the approval did not degrade to cancel')
})

shortTest('crash: after the worker dies, calls reject instead of hanging forever', async (t) => {
  const backend = await bootHarness(t)
  assert.equal((await backend.status()).initialized, true)
  // Simulate the thread dying under us (the embedder has no handle on it).
  await ((backend as unknown as { worker: Worker }).worker).terminate()

  // Before the fix these never settled: the calls were posted to a dead worker.
  await assert.rejects(backend.status(), teardownError)
  await assert.rejects(backend.sendMessage('s1', 'anyone there?'), teardownError)
  await backend.close()
})

shortTest('boot: a wasm module without the abi exports rejects startHarness', async () => {
  const stringfix = path.resolve(import.meta.dirname, '../vendor/stringfix.wasm')
  await assert.rejects(
    startHarness({ dataDir: tempDir('dodobit-boot-'), wasmPath: stringfix }),
    /worker crashed/,
  )
})

shortTest('boot: a core that never signals ready rejects once bootTimeoutMs elapses', async () => {
  await assert.rejects(
    startHarness({ dataDir: tempDir('dodobit-boot-'), bootTimeoutMs: 1 }),
    (error: unknown) => error instanceof HarnessBackendError && error.code === 'boot timeout',
  )
})

test('openai: maxLlmRetries: 0 turns a retryable failure into a single attempt', async (t) => {
  let requests = 0
  const server = http.createServer((_req, res) => {
    requests += 1
    res.writeHead(503, { 'content-type': 'application/json' })
    res.end(JSON.stringify({ error: { message: 'overloaded' } }))
  })
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve))
  t.after(() => new Promise<void>((resolve) => server.close(() => resolve())))
  const backend = await bootHarness(t, {
    config: { mode: 'openai', baseUrl: `http://127.0.0.1:${(server.address() as { port: number }).port}`, apiKey: 'k', model: 'm' },
    maxLlmRetries: 0,
  })
  const { sessionId } = await backend.createSession()
  await backend.sendMessage(sessionId, 'no retries please')
  assert.equal(requests, 1)
})

shortTest('openai: llmTimeoutMs aborts a stalled request', async (t) => {
  const stub = await startHangingStub()
  t.after(() => stub.close())
  const backend = await bootHarness(t, {
    config: { mode: 'openai', baseUrl: `http://127.0.0.1:${stub.port}`, apiKey: 'k', model: 'm' },
    llmTimeoutMs: 200,
    maxLlmRetries: 1,
    llmRetryBaseMs: 10,
  })
  const { sessionId } = await backend.createSession()
  const started = Date.now()
  await backend.sendMessage(sessionId, 'will time out')
  const elapsed = Date.now() - started
  assert.ok(elapsed < 8_000, `turn took ${elapsed}ms`)
  assert.equal(stub.requests(), 2, 'expected the initial attempt plus one retry')
  const events = await backend.getSessionEvents(sessionId)
  assert.ok(JSON.stringify(events).toLowerCase().includes('abort'), 'the abort did not surface in the event log')
})

test('uploads: a file attachment reads back without its name when unambiguous', async (t) => {
  const backend = await bootHarness(t)
  const stored = backend.uploadFile(Buffer.from('nameless body'), 'report.txt')
  assert.equal(Buffer.from(backend.getAttachment(stored.attachment.attachmentId)).toString('utf8'), 'nameless body')
  assert.equal(
    Buffer.from(backend.getAttachment(stored.attachment.attachmentId, 'report.txt')).toString('utf8'),
    'nameless body',
  )

  // The same bytes under a second name make the nameless lookup ambiguous.
  const twin = backend.uploadFile(Buffer.from('nameless body'), 'copy.txt')
  assert.equal(twin.attachment.attachmentId, stored.attachment.attachmentId)
  assert.throws(() => backend.getAttachment(stored.attachment.attachmentId), /no such attachment/)
  assert.equal(Buffer.from(backend.getAttachment(stored.attachment.attachmentId, 'copy.txt')).toString('utf8'), 'nameless body')
})

test('tool mode: the wasm result carries the applied mode', async (t) => {
  const backend = await bootHarness(t)
  const { sessionId } = await backend.createSession()
  assert.deepEqual(await backend.setToolMode(sessionId, 'ptc'), { mode: 'ptc' })
})

test('skill roots: mirror the desktop host (custom 300, plugin 350, user 400/500)', () => {
  assert.deepEqual(skillRootsFor('/data', ['/plugins/a/skills', '/plugins/b/skills']), [
    { path: '/data/skills', source: 'custom', rank: 300, writable: true },
    { path: '/plugins/a/skills', source: 'plugin', rank: 350, writable: false },
    { path: '/plugins/b/skills', source: 'plugin', rank: 350, writable: false },
    { path: path.join(os.homedir(), '.dsh', 'skills'), source: 'user', rank: 400, writable: false },
    { path: path.join(os.homedir(), '.agents', 'skills'), source: 'user', rank: 500, writable: false },
  ])
})

test('config: setLlmConfig patches are visible through the config getter', async (t) => {
  const backend = await bootHarness(t, { config: { model: 'm0', provider: 'p0' } })
  await backend.setLlmConfig({ model: 'm1', headers: { 'x-test': '1' } })
  assert.deepEqual(backend.config, { model: 'm1', provider: 'p0', headers: { 'x-test': '1' } })
})
