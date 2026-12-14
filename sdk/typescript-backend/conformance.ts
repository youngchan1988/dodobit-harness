// Conformance runner: drives the wasm harness core (mock LLM) through the
// full embedder scenario — the backend equivalent of the SDK conformance
// suite. Exit 0 = pass; failures listed on stderr with exit 1.

import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { startHarness, type EmitFrame, type HarnessBackend } from './src/index.ts'

const failures: string[] = []
let checks = 0
function ok(condition: boolean, label: string): void {
  checks += 1
  console.log(`ok: ${label}`)
  if (!condition) failures.push(label)
}
function assertTrue(condition: boolean, label: string): void {
  ok(condition, label)
  if (!condition) throw new Error(label)
}

const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dodobit-backend-conformance-'))
const backend: HarnessBackend = await startHarness({ dataDir, mockDelayMs: 400 })

try {
  // 1. Boot + diagnostics.
  const status = await backend.status()
  assertTrue(status.initialized === true, 'status: initialized')
  assertTrue(status.sessions === 0, 'status: no sessions at boot')

  // 2. Policy toggles; decisions later need the ask gate.
  assertTrue((await backend.setApprovalPolicy('never')).policy === 'never', 'policy: never')
  assertTrue((await backend.setApprovalPolicy('ask')).policy === 'ask', 'policy: back to ask')

  // 3. Config swap round-trips through status.
  assertTrue((await backend.setLlmConfig({ provider: 'default', model: 'mock-chat' })).model === 'mock-chat', 'config: model swap')
  assertTrue((await backend.status()).model === 'mock-chat', 'config: status reflects model')

  // 4. Session creation with a seeded cwd.
  const cwd = fs.mkdtempSync(path.join(os.tmpdir(), 'dodobit-conformance-cwd-'))
  fs.writeFileSync(path.join(cwd, 'notes.txt'), 'hello notes\n')
  const { sessionId } = await backend.createSession(cwd)
  assertTrue(sessionId.length > 0, 'session: created with id')

  // 5. Echo turn streams events live and settles after turn/end.
  const frames: EmitFrame[] = []
  const unsubscribe = backend.onEvent((frame) => frames.push(frame))
  const turn = await backend.sendMessage(sessionId, '你好 backend')
  assertTrue(typeof turn.status === 'string' && turn.status.length > 0, 'turn: settles with a status')
  const sessionTypes = frames
    .filter((frame): frame is Extract<EmitFrame, { type: 'session-event' }> => frame.type === 'session-event')
    .filter((frame) => frame.sessionId === sessionId)
    .map((frame) => frame.event.type)
  assertTrue(sessionTypes.includes('turn/start'), 'events: turn/start streamed')
  assertTrue(sessionTypes.includes('user/message'), 'events: user/message streamed')
  assertTrue(sessionTypes.includes('assistant/message'), 'events: assistant/message streamed')
  assertTrue(sessionTypes.includes('turn/end'), 'events: turn/end streamed')
  const assistantFrames = frames.filter(
    (frame): frame is Extract<EmitFrame, { type: 'agent-notification' }> =>
      frame.type === 'agent-notification' && frame.notification.name === 'assistant-stream',
  )
  assertTrue(assistantFrames.length > 0, 'stream: assistant-stream notifications seen mid-turn')
  const durable = await backend.getSessionEvents(sessionId)
  assertTrue(durable.some((event) => JSON.stringify(event).includes('echo: 你好 backend')), 'turn: assistant echo durable')

  // 6. Uploads + parts + attachment round-trip.
  const png = Buffer.from(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
    'base64',
  )
  const image = backend.uploadFile(png, 'dot.png', { mediaType: 'image/png' })
  const file = backend.uploadFile(Buffer.from('notes body'), 'notes.txt')
  assertTrue(image.receiptId.length > 0 && file.receiptId.length > 0, 'upload: receipts issued')
  const partsTurn = await backend.sendMessageParts(sessionId, 'with attachments', [
    { type: 'image', receiptId: image.receiptId },
    { type: 'file', receiptId: file.receiptId },
  ])
  assertTrue(typeof partsTurn.status === 'string', 'parts: turn completes')
  const durable2 = await backend.getSessionEvents(sessionId)
  assertTrue(durable2.some((event) => JSON.stringify(event).includes('sha256:')), 'parts: durable event carries attachment refs')
  const roundTripped = backend.getAttachment(image.attachment.attachmentId)
  assertTrue(Buffer.from(roundTripped).equals(png), 'attachment: bytes round-trip')

  // 7. Rename.
  await backend.renameSession(sessionId, 'conformance 会话')
  assertTrue(
    (await backend.listSessions()).some((session) => session.id === sessionId && session.title === 'conformance 会话'),
    'rename: title in listing',
  )

  // 8. Tool mode: ptc on this session, native on a fresh one.
  await backend.setToolMode(sessionId, 'ptc')
  const fresh = await backend.createSession()
  await backend.setToolMode(fresh.sessionId, 'native')
  ok(true, 'tool mode: ptc + fresh native accepted')
  await assertRejects(backend.setToolMode(sessionId, 'native'), 'tool mode: same-session re-declare refuses')

  // 9. References.
  const references = await backend.listReferences(sessionId, '')
  assertTrue(references.some((reference) => reference.path === 'notes.txt'), 'references: seeded file listed')
  assertTrue(
    (await backend.listReferences(sessionId, 'notes')).every((reference) => reference.path.includes('notes')),
    'references: query narrows',
  )

  // 10. Skills (writable root). The wasm skill catalog mounts at boot, so the
  // fixture written here is asserted after the reboot in step 17.
  const skillRoot = path.join(dataDir, 'skills', 'greeter')
  fs.mkdirSync(skillRoot, { recursive: true })
  fs.writeFileSync(
    path.join(skillRoot, 'SKILL.md'),
    '---\nname: greeter\ndescription: says hello\nwhenToUse: greetings\nuser-invocable: true\n---\n\nSay hello warmly.\n',
  )

  // 11. Fork.
  const fork = await backend.forkSession(sessionId)
  assertTrue(fork.sessionId !== sessionId && fork.forkedFrom === sessionId, 'fork: child references source')
  assertTrue(
    (await backend.getSessionEvents(fork.sessionId)).some((event) => event.type === 'user/message'),
    'fork: child inherits prefix',
  )

  // 12. Decisions: approval allow, then reject (fresh native-mode sessions).
  const decisionIds: string[] = []
  const unsubscribeDecisions = backend.onDecision((request) => {
    decisionIds.push(`${request.kind}:${request.body.toolName ?? ''}`)
    if (request.kind === 'questions') return { answers: [{ id: 'q1', selected: ['选项A'] }] }
    return { action: allowNext ? 'allow' : 'reject' }
  })
  let allowNext = true
  const allowSession = await backend.createSession()
  await backend.sendMessage(allowSession.sessionId, '/run 你好 allow')
  assertTrue(decisionIds.some((id) => id === 'approval:host_echo'), 'decision: approval request for host_echo')
  assertTrue(
    (await backend.getSessionEvents(allowSession.sessionId)).some((event) => event.type === 'tool/result'),
    'decision allow: tool executed',
  )
  allowNext = false
  const rejectSession = await backend.createSession()
  await backend.sendMessage(rejectSession.sessionId, '/run 你好 reject')
  assertTrue(
    (await backend.getSessionEvents(rejectSession.sessionId)).some((event) => event.type === 'turn/end'),
    'decision reject: turn completes',
  )
  unsubscribeDecisions()

  // 13. Questions flow.
  const questionIds: string[] = []
  const unsubscribeQuestions = backend.onDecision((request) => {
    questionIds.push(request.kind)
    return { answers: [{ id: 'q1', selected: ['选项A'] }] }
  })
  const questionSession = await backend.createSession()
  await backend.sendMessage(questionSession.sessionId, '/ask 选一个')
  assertTrue(questionIds.includes('questions'), 'questions: decision request seen')
  unsubscribeQuestions()

  // 14. Cancel mid-turn.
  const cancelFrames: EmitFrame[] = []
  const unsubscribeCancel = backend.onEvent((frame) => cancelFrames.push(frame))
  const cancelSession = await backend.createSession()
  const cancelPromise = backend.sendMessage(cancelSession.sessionId, 'cancel me')
  await new Promise((resolve) => setTimeout(resolve, 200))
  backend.cancel()
  await cancelPromise
  unsubscribeCancel()
  const lastTurnEnd = cancelFrames
    .filter(
      (frame): frame is Extract<EmitFrame, { type: 'session-event' }> =>
        frame.type === 'session-event' && frame.sessionId === cancelSession.sessionId && frame.event.type === 'turn/end',
    )
    .at(-1)
  assertTrue(lastTurnEnd !== undefined && JSON.stringify(lastTurnEnd).includes('cancelled'), 'cancel: turn ends cancelled')

  // 15. Delete.
  await backend.deleteSession(fresh.sessionId)
  assertTrue(!(await backend.listSessions()).some((session) => session.id === fresh.sessionId), 'delete: session gone')

  // 16. Compact.
  const compactSession = await backend.createSession()
  await backend.sendMessage(compactSession.sessionId, 'before compaction')
  await backend.compactSession(compactSession.sessionId)
  ok(true, 'compact: completes')

  unsubscribe()

  // 17. Persistence: reopen the data dir; skills and sessions restore.
  await backend.close()
  const reopened = await startHarness({ dataDir })
  try {
    assertTrue((await reopened.status()).sessions >= 3, 'restore: sessions restored')
    const catalog = await reopened.listSkills()
    assertTrue(catalog.some((skill) => skill.name === 'greeter'), 'skills: catalog lists the fixture after reboot')
    assertTrue(
      (await reopened.getSessionEvents(sessionId)).some((event) => event.type === 'user/message'),
      'restore: events intact',
    )
  } finally {
    await reopened.close()
  }
} catch (error) {
  failures.push(`runner crashed: ${String((error as Error)?.message ?? error)}`)
}

console.log(`\n[conformance] ${checks} checks, ${failures.length} failures`)
for (const failure of failures) console.error(`FAIL: ${failure}`)
process.exit(failures.length === 0 ? 0 : 1)

// --- helpers -----------------------------------------------------------------

async function assertRejects(promise: Promise<unknown>, label: string): Promise<void> {
  try {
    await promise
    ok(false, label)
  } catch {
    ok(true, label)
  }
}
