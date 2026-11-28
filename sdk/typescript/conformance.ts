// Conformance runner (sdk/CONTRACT.md §4): drives a live harness host
// (mock LLM) through the shared scenario. Env: HARNESS_SERVICE_URL.

import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { HarnessClient } from './src/client.ts'
import { HarnessStream } from './src/stream.ts'
import type { HarnessFrame } from './src/types.ts'

const baseUrl = process.env.HARNESS_SERVICE_URL
if (!baseUrl) {
  console.error('HARNESS_SERVICE_URL is required (e.g. http://127.0.0.1:31080)')
  process.exit(2)
}

const failures: string[] = []
const client = new HarnessClient(baseUrl)

function assert(condition: unknown, message: string): asserts condition {
  if (condition) console.log(`ok: ${message}`)
  else {
    failures.push(message)
    console.error(`FAIL: ${message}`)
  }
}

function frameText(frame: HarnessFrame | undefined): string {
  return frame === undefined ? '' : JSON.stringify(frame)
}

function eventType(frame: HarnessFrame): string {
  const event = frame.event as Record<string, unknown> | undefined
  return String(event?.type ?? event?.eventType ?? '')
}

// 1. health + status (health() returns the unwrapped status fields)
const health = await client.health()
assert(health['initialized'] === true && Number(health['sessions']) >= 0,
  `health reports the harness status (${JSON.stringify(health)})`)
const status = await client.status()
assert(frameText(status).length > 0, 'status answers with payload')

// 2. config + policy
const config = await client.getConfig()
assert(config['mode'] === 'mock', `config reports mock mode (${String(config['mode'])})`)
// Toggle the policy and land on "ask" — the decision steps below rely on the
// approval gate being active.
await client.setPolicy('ask')
await client.setPolicy('never')
await client.setPolicy('ask')
console.log('ok: policy toggled ask → never → ask')

// 3. websocket: hello + ping/pong
const stream = await HarnessStream.connect(baseUrl.replace(/^http/, 'ws') + '/ws')
try {
  const hello = await stream.waitFor((frame) => frame.type === 'hello', 5000)
  assert(hello['mode'] === 'mock', `hello frame received (${frameText(hello)})`)
  await stream.ping(5000)
  console.log('ok: ping answered with pong')

  // 4. session on a seeded workspace
  const workspace = fs.mkdtempSync(path.join(os.tmpdir(), 'dodobit-sdk-'))
  fs.writeFileSync(path.join(workspace, 'notes.txt'), 'hello world\nsecond line\n')
  const created = await client.createSession(workspace)
  const sessionId = String(created['sessionId'] ?? '')
  assert(sessionId.length > 0, `session created (${sessionId})`)

  // 5. message turn with live WS streaming
  await client.sendMessage(sessionId, '你好 adapter')
  await stream.waitFor(
    (frame) => frame.type === 'session-event' && frame['sessionId'] === sessionId
      && eventType(frame) === 'turn/start',
    8000,
  )
  const assistant = await stream.waitFor(
    (frame) => frame.type === 'session-event' && frame['sessionId'] === sessionId
      && eventType(frame) === 'assistant/message' && frameText(frame).includes('echo: 你好 adapter'),
    8000,
  )
  assert(frameText(assistant).includes('你好 adapter'), 'assistant echo streamed over WS')
  await stream.waitFor(
    (frame) => frame.type === 'session-event' && frame['sessionId'] === sessionId
      && eventType(frame) === 'turn/end',
    8000,
  )
  console.log('ok: turn lifecycle streamed (turn/start → assistant/message → turn/end)')
  const events = await client.getSessionEvents(sessionId)
  const eventTypes = events.map((event) => String((event as Record<string, unknown>)['type'] ?? (event as Record<string, unknown>)['eventType']))
  assert(eventTypes.includes('user/message') && eventTypes.includes('assistant/message'),
    `durable events recorded (${eventTypes.join(',')})`)

  // 6. uploads + parts + attachment read-back
  const tinyPng = Buffer.from(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
    'base64',
  )
  const fileReceipt = await client.uploadFile(Buffer.from('attachment file body'), 'notes-upload.txt', { sessionId })
  const imageReceipt = await client.uploadFile(tinyPng, 'pixel.png', { sessionId, mediaType: 'image/png' })
  const fileRef = fileReceipt['attachment'] as Record<string, unknown>
  const imageRef = imageReceipt['attachment'] as Record<string, unknown>
  assert(typeof fileReceipt['receiptId'] === 'string' && fileRef['name'] === 'notes-upload.txt',
    `file upload receipt (${JSON.stringify(fileReceipt)})`)
  assert(imageRef['mediaType'] === 'image/png', `image upload staged as png (${JSON.stringify(imageReceipt)})`)
  await client.sendMessageParts(sessionId, '看这张图', [
    { type: 'text', text: '看这张图' },
    { type: 'image', receiptId: String(imageReceipt['receiptId']) },
    { type: 'file', receiptId: String(fileReceipt['receiptId']) },
  ])
  await stream.waitFor(
    (frame) => frame.type === 'session-event' && frame['sessionId'] === sessionId
      && eventType(frame) === 'turn/end',
    8000,
  )
  const partsEvents = await client.getSessionEvents(sessionId)
  const userParts = partsEvents.find((event) =>
    (event as Record<string, unknown>)['type'] === 'user/message'
    && JSON.stringify(event).includes(String(imageRef['attachmentId'])),
  )
  assert(userParts !== undefined && JSON.stringify(userParts).includes('notes-upload.txt'),
    'durable parts event carries both attachment refs')
  const roundTrip = await client.getAttachment(String(imageRef['attachmentId']))
  assert(Buffer.from(roundTrip).equals(tinyPng), 'attachment read-back round-trips the bytes')

  // 7. rename reflected in the listing + session/title frame
  await client.renameSession(sessionId, '适配器会话')
  const listed = await client.listSessions()
  const renamedRow = listed.find((session) => (session as Record<string, unknown>)['id'] === sessionId)
  assert(renamedRow !== undefined && (renamedRow as Record<string, unknown>)['title'] === '适配器会话',
    `listing shows the renamed title (${JSON.stringify(renamedRow)})`)
  await stream.waitFor(
    (frame) => frame.type === 'session-event' && eventType(frame) === 'session/title',
    8000,
  )
  console.log('ok: rename streamed as session/title')

  // 8. tool mode — the presentation is a per-session composition choice, so
  // switching back on the same session refuses; a fresh session takes native.
  await client.setToolMode(sessionId, 'ptc')
  const nativeSession = await client.createSession('')
  await client.setToolMode(String(nativeSession['sessionId']), 'native')
  console.log('ok: tool-mode ptc set; a fresh session takes native')

  // 9. references
  const allRefs = await client.listReferences(sessionId, '')
  const refPaths = allRefs.map((ref) => String((ref as Record<string, unknown>)['path']))
  assert(refPaths.includes('notes.txt'), `references list the seeded file (${refPaths.join(',')})`)
  const filtered = await client.listReferences(sessionId, 'notes')
  assert(filtered.length >= 1 && filtered.every((ref) => String((ref as Record<string, unknown>)['path']).includes('notes')),
    `reference query filters (${JSON.stringify(filtered)})`)

  // 10. skills: create → catalog → delete
  const createdSkill = await client.createSkill({ name: 'sdk-greeter', description: 'Says hello from the sdk conformance run' })
  assert(createdSkill['ok'] !== false, `skill created (${JSON.stringify(createdSkill)})`)
  const catalog = await client.listSkills(sessionId)
  assert(catalog.some((skill) => (skill as Record<string, unknown>)['name'] === 'sdk-greeter'),
    'created skill appears in the catalog')
  const managed = await client.listManagedSkills()
  assert(JSON.stringify(managed).includes('sdk-greeter'), 'managed browse list sees the skill')
  await client.deleteSkill('sdk-greeter')
  const catalogAfter = await client.listSkills(sessionId)
  assert(!catalogAfter.some((skill) => (skill as Record<string, unknown>)['name'] === 'sdk-greeter'),
    'deleted skill leaves the catalog')

  // 11. workspaces — a session joins a workspace account at creation time
  // (same cwd), so the workspace must exist before the member session.
  const workspaceCreated = await client.createWorkspace(workspace)
  const workspaceRow = workspaceCreated['workspace'] as Record<string, unknown>
  const workspaceId = String(workspaceRow['id'] ?? '')
  assert(workspaceId.length > 0, `workspace created (${JSON.stringify(workspaceCreated)})`)
  await client.renameWorkspace(workspaceId, 'SDK 工作区')
  const memberSession = await client.createSession(workspace)
  const memberSessionId = String(memberSession['sessionId'] ?? '')
  await client.insertSessionBefore(workspaceId, memberSessionId)
  await client.reorderWorkspace(workspaceId)
  const workspaces = (await client.listWorkspaces()) as Record<string, unknown>
  const workspacesJson = JSON.stringify(workspaces)
  assert(workspacesJson.includes('SDK 工作区') && workspacesJson.includes(memberSessionId),
    'workspace rename + session membership visible in the listing')
  await client.deleteWorkspace(workspaceId)
  console.log('ok: workspace lifecycle complete')

  // 12. fork
  const forked = await client.forkSession(sessionId)
  const childId = String(forked['sessionId'] ?? '')
  assert(childId.length > 0 && childId !== sessionId, `session forked (${childId})`)
  const childEvents = await client.getSessionEvents(childId)
  assert(childEvents.some((event) => (event as Record<string, unknown>)['type'] === 'user/message'),
    'forked child inherits the conversation prefix')

  // 13. decisions: approval allow + reject. Runs on a fresh native-mode
  // session (the ptc presentation from step 8 never reaches host_echo). Note
  // decision-request frames carry no usable sessionId (""), so no filtering.
  const decisionSession = await client.createSession('')
  const decisionId = String(decisionSession['sessionId'] ?? '')
  const decisionCursor = () => stream.frames.length
  async function nextDecision(fromIndex: number): Promise<HarnessFrame> {
    return stream.waitFor((frame) => frame.type === 'decision-request', 15000, fromIndex)
  }
  let cursor = decisionCursor()
  const allowRun = client.sendMessage(decisionId, '/run 审批回声')
  const approval = await nextDecision(cursor)
  assert(approval['kind'] === 'approval' && (approval['body'] as Record<string, unknown>)?.['toolName'] === 'host_echo',
    `approval decision requested (${frameText(approval)})`)
  await client.answerDecision(String(approval['id']), { action: 'allow' })
  const allowResult = await allowRun
  assert(allowResult['ok'] !== false, `approved turn completed (${JSON.stringify(allowResult)})`)
  await stream.waitFor(
    (frame) => frame.type === 'session-event' && frame['sessionId'] === decisionId
      && eventType(frame) === 'assistant/message' && frameText(frame).includes('审批回声'),
    8000,
  )
  console.log('ok: approval allow flow completed')
  cursor = decisionCursor()
  const rejectRun = client.sendMessage(decisionId, '/run 不要通过')
  const rejection = await nextDecision(cursor)
  assert(rejection['kind'] === 'approval', 'second approval requested')
  await client.answerDecision(String(rejection['id']), { action: 'reject' })
  assert((await rejectRun)['ok'] !== false, 'rejected turn still completes')
  await stream.waitFor(
    (frame) => frame.type === 'session-event' && frame['sessionId'] === decisionId
      && eventType(frame) === 'assistant/message' && frameText(frame).includes('tool:'),
    8000,
  )
  console.log('ok: approval reject flow completed')

  // 14. cancel mid-turn
  cursor = decisionCursor()
  const cancelledRun = client.sendMessage(decisionId, '别跑完')
  await stream.waitFor(
    (frame) => frame.type === 'session-event' && frame['sessionId'] === decisionId
      && eventType(frame) === 'turn/start',
    8000,
  )
  await client.cancelSession(decisionId)
  assert((await cancelledRun)['ok'] !== false, 'cancelled call returns ok')
  const cancelEvents = await client.getSessionEvents(decisionId)
  const lastTurnEnd = [...cancelEvents].reverse().find((event) =>
    eventType({ type: 'session-event', event } as HarnessFrame) === 'turn/end',
  )
  assert(lastTurnEnd !== undefined && JSON.stringify(lastTurnEnd).includes('cancelled'),
    `cancelled turn surfaces the abort (${JSON.stringify(lastTurnEnd)})`)

  // 15. delete
  await client.deleteSession(sessionId)
  const listedAfterDelete = await client.listSessions()
  assert(!listedAfterDelete.some((session) => (session as Record<string, unknown>)['id'] === sessionId),
    'deleted session gone from the listing')
  await stream.waitFor((frame) => frame.type === 'session-deleted' && frame['sessionId'] === sessionId, 5000)
  console.log('ok: delete broadcast received')

  // 16. remaining listings
  assert(Array.isArray(await client.listPlugins()), 'plugins listing ok')
  const mcp = await client.listMcpServers()
  assert(Array.isArray(mcp['servers']), 'mcp listing ok')
  const market = await client.listMarketIndexes()
  assert(Array.isArray(market['indexes']), 'market indexes listing ok')
  console.log('ok: plugin/mcp/market listings answer')

  // 17. providers + endpoint probe failure path
  const providers = await client.listProviders()
  assert(Array.isArray(providers['providers']), 'providers listing ok')
  await client.updateProviders([
    { op: 'set', route: 'sdk-conformance', profile: { baseUrl: 'https://sdk.example/v1' } },
  ])
  const providersAfterSet = await client.listProviders()
  assert(JSON.stringify(providersAfterSet).includes('sdk-conformance'), 'provider profile stored')
  await client.updateProviders([{ op: 'unset', route: 'sdk-conformance' }])
  const providersAfterUnset = await client.listProviders()
  assert(!JSON.stringify(providersAfterUnset).includes('sdk-conformance'), 'provider profile removed')
  let probeError = ''
  try {
    await client.endpointModels({ baseURL: 'http://127.0.0.1:1' })
  } catch (error) {
    probeError = String((error as HarnessError).message)
  }
  assert(probeError.includes('could not reach'), `unreachable endpoint probe fails (${probeError})`)
  console.log('ok: providers + endpoint probe behavior verified')
} finally {
  stream.close()
}

if (failures.length > 0) {
  console.error(`\n${failures.length} conformance failure(s):`)
  for (const failure of failures) console.error(` - ${failure}`)
  process.exit(1)
}
console.log('\nconformance: all checks passed')
