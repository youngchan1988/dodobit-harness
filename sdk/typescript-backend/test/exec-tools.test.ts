// M2 integration tests: tool ops through the exec seam (bash/read/write/edit/
// glob/grep, observation policy, jobs), uploads, multi-part turns, skills, and
// the file-reference walker.

import test, { type TestContext } from 'node:test'
import assert from 'node:assert/strict'
import fs from 'node:fs'
import path from 'node:path'
import { type EmitFrame, type HarnessBackend } from '../src/index.ts'
import { bootHarness, spawnedJobId, tempDir, toolOutcomes } from './helpers.ts'

// Tool flows here run approval-free; the approval channel is covered in
// backend.test.ts via the decision handler.
async function startTestHarness(t: TestContext): Promise<HarnessBackend> {
  const backend = await bootHarness(t)
  await backend.setApprovalPolicy('never')
  return backend
}

const tempCwd = () => tempDir('dodobit-cwd-')

// Run a scripted tool turn and return the tool/result event payloads.
async function toolTurn(backend: HarnessBackend, sessionId: string, text: string): Promise<string> {
  const frames: EmitFrame[] = []
  const unsubscribe = backend.onEvent((frame) => frames.push(frame))
  try {
    await backend.sendMessage(sessionId, text)
  } finally {
    unsubscribe()
  }
  const results = frames
    .filter(
      (frame): frame is Extract<EmitFrame, { type: 'session-event' }> =>
        frame.type === 'session-event' && frame.event.type === 'tool/result',
    )
    .map((frame) => JSON.stringify(frame.event.data))
  return results.join('\n')
}

test('shell: /sh runs a command in the session cwd', async (t) => {
  const backend = await startTestHarness(t)
  const cwd = tempCwd()
  fs.writeFileSync(path.join(cwd, 'marker.txt'), 'from-shell')
  const { sessionId } = await backend.createSession(cwd)
  const toolResults = await toolTurn(backend, sessionId, '/sh cat marker.txt')
  assert.ok(toolResults.includes('from-shell'), `stdout missing in ${toolResults.slice(0, 400)}`)
})

test('read: /read returns numbered lines with totals', async (t) => {
  const backend = await startTestHarness(t)
  const cwd = tempCwd()
  fs.writeFileSync(path.join(cwd, 'notes.txt'), 'alpha\nbeta\ngamma\n')
  const { sessionId } = await backend.createSession(cwd)
  const toolResults = await toolTurn(backend, sessionId, '/read notes.txt')
  assert.ok(toolResults.includes('1: alpha'), toolResults.slice(0, 300))
  assert.ok(toolResults.includes('"totalLines":3'))
})

test('write+edit: observation policy gates modification', async (t) => {
  const backend = await startTestHarness(t)
  const cwd = tempCwd()
  fs.writeFileSync(path.join(cwd, 'doc.txt'), 'hello world\n')
  fs.writeFileSync(path.join(cwd, 'tampered.txt'), 'observed version\n')
  const { sessionId } = await backend.createSession(cwd)

  // Edit without a prior read refuses.
  const refused = await toolTurn(backend, sessionId, '/edit doc.txt :: hello :: hi')
  assert.ok(refused.includes('file has not been read'), `refusal missing in ${refused.slice(0, 300)}`)

  // Read then edit succeeds; the result announces the update (diff rides the meta).
  await toolTurn(backend, sessionId, '/read doc.txt')
  const edited = await toolTurn(backend, sessionId, '/edit doc.txt :: hello :: hi')
  assert.ok(edited.includes('has been updated successfully'), edited.slice(0, 300))
  assert.equal(fs.readFileSync(path.join(cwd, 'doc.txt'), 'utf8'), 'hi world\n')

  // The edit refreshed the observation, so writing doc.txt is allowed.
  await toolTurn(backend, sessionId, '/write doc.txt :: fresh')
  assert.equal(fs.readFileSync(path.join(cwd, 'doc.txt'), 'utf8'), 'fresh')

  // A file read but changed behind the seam's back refuses the write.
  await toolTurn(backend, sessionId, '/read tampered.txt')
  fs.writeFileSync(path.join(cwd, 'tampered.txt'), 'changed externally\n')
  const stale = await toolTurn(backend, sessionId, '/write tampered.txt :: overwritten')
  assert.ok(stale.includes('changed since it was read'), `stale refusal missing in ${stale.slice(0, 300)}`)
  assert.equal(fs.readFileSync(path.join(cwd, 'tampered.txt'), 'utf8'), 'changed externally\n')

  // Creating a brand-new file needs no observation.
  await toolTurn(backend, sessionId, '/write created.txt :: brand new')
  assert.equal(fs.readFileSync(path.join(cwd, 'created.txt'), 'utf8'), 'brand new')
})

test('glob/grep: search the session tree', async (t) => {
  const backend = await startTestHarness(t)
  const cwd = tempCwd()
  fs.mkdirSync(path.join(cwd, 'src'))
  fs.writeFileSync(path.join(cwd, 'src', 'main.mbt'), 'fn main() { println("TODO marker") }')
  fs.writeFileSync(path.join(cwd, 'notes.txt'), 'plain text')
  const { sessionId } = await backend.createSession(cwd)

  const globbed = await toolTurn(backend, sessionId, '/glob *.mbt')
  assert.ok(globbed.includes('src/main.mbt'), `glob results: ${globbed.slice(0, 300)}`)

  const grepped = await toolTurn(backend, sessionId, '/grep TODO')
  assert.ok(grepped.includes('TODO marker'), `grep results: ${grepped.slice(0, 300)}`)
  assert.ok(grepped.includes('Line 1'), grepped.slice(0, 300))
})

test('jobs: /shb spawns, /joblist and /jobout see it, /jobkill kills it', async (t) => {
  const backend = await startTestHarness(t)
  const { sessionId } = await backend.createSession()
  const frames: EmitFrame[] = []
  const unsubscribe = backend.onEvent((frame) => frames.push(frame))
  // One scripted tool turn → the tool's own result text.
  const run = async (text: string) => {
    frames.length = 0
    await backend.sendMessage(sessionId, text)
    return toolOutcomes(frames)
  }

  const [spawned] = await run('/shb sleep 60')
  assert.equal(spawned.isError, false, spawned.text)
  const jobId = spawnedJobId(spawned)

  const [listed] = await run('/joblist')
  assert.ok(listed.text.includes(`${jobId} [bash] running`), listed.text)

  const [output] = await run(`/jobout ${jobId}`)
  assert.equal(output.isError, false, output.text)

  const [killed] = await run(`/jobkill ${jobId}`)
  assert.equal(killed.isError, false, killed.text)
  assert.equal(killed.text, `requested cancellation of job ${jobId}`)

  const [afterKill] = await run('/joblist')
  unsubscribe()
  assert.ok(afterKill.text.includes(`${jobId} [bash] killed`), afterKill.text)
})

test('uploads + parts: image and file receipts ride a parts turn', async (t) => {
  const backend = await startTestHarness(t)
  // 1×1 PNG (67 bytes).
  const png = Buffer.from(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
    'base64',
  )
  const image = backend.uploadFile(png, 'dot.png', { mediaType: 'image/png' })
  assert.ok(image.receiptId.length > 0)
  assert.equal(image.attachment.mediaType, 'image/png')
  assert.equal(image.attachment.width, 1)

  const file = backend.uploadFile(Buffer.from('file body'), 'notes.txt')
  assert.equal(file.attachment.name, 'notes.txt')

  const frames: EmitFrame[] = []
  backend.onEvent((frame) => frames.push(frame))
  const { sessionId } = await backend.createSession()
  const result = await backend.sendMessageParts(sessionId, 'look at these', [
    { type: 'image', receiptId: image.receiptId },
    { type: 'file', receiptId: file.receiptId },
  ])
  assert.equal(typeof result.status, 'string')

  const userEvent = frames
    .filter((frame): frame is Extract<EmitFrame, { type: 'session-event' }> => frame.type === 'session-event')
    .find((frame) => frame.event.type === 'user/message')
  assert.ok(userEvent, 'user/message missing')
  const userJson = JSON.stringify(userEvent)
  assert.ok(userJson.includes('sha256:'), 'attachment ref missing')
  assert.ok(userJson.includes('dot.png') || userJson.includes('notes.txt'), 'attachment name missing')

  // Unknown receipts refuse.
  await assert.rejects(
    () => backend.sendMessageParts(sessionId, '', [{ type: 'file', receiptId: 'r999' }]),
    /unknown receipt/,
  )
})

test('attachment bytes round-trip', async (t) => {
  const backend = await startTestHarness(t)
  const png = Buffer.from(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
    'base64',
  )
  const { attachment } = backend.uploadFile(png, 'dot.png', { mediaType: 'image/png' })
  const roundTripped = backend.getAttachment(attachment.attachmentId)
  assert.deepEqual(Buffer.from(roundTripped).equals(png), true)

  const file = backend.uploadFile(Buffer.from('file body'), 'notes.txt')
  const roundTrippedFile = backend.getAttachment(file.attachment.attachmentId, file.attachment.name)
  assert.equal(Buffer.from(roundTrippedFile).toString('utf8'), 'file body')
  assert.throws(() => backend.getAttachment('sha256:' + '0'.repeat(64)))
})

test('skills: a skill in the writable root is cataloged and `/name` injects its body', async (t) => {
  // The skill catalog mounts at boot, so the skill exists before the backend starts.
  const dataDir = tempDir('dodobit-skills-')
  const root = path.join(dataDir, 'skills')
  fs.mkdirSync(path.join(root, 'greeter'), { recursive: true })
  fs.writeFileSync(
    path.join(root, 'greeter', 'SKILL.md'),
    '---\nname: greeter\ndescription: says hello\nwhenToUse: when the user wants a greeting\nuser-invocable: true\n---\n\nSay hello warmly.\n',
  )
  const backend = await bootHarness(t, { dataDir })
  await backend.setApprovalPolicy('never')

  const catalog = await backend.listSkills()
  assert.ok(catalog.some((skill) => skill.name === 'greeter'), `catalog: ${JSON.stringify(catalog)}`)

  const { sessionId } = await backend.createSession()
  const frames: EmitFrame[] = []
  backend.onEvent((frame) => frames.push(frame))
  await backend.sendMessage(sessionId, '/greeter please')
  const developer = frames
    .filter((frame): frame is Extract<EmitFrame, { type: 'session-event' }> => frame.type === 'session-event')
    .find((frame) => frame.event.type === 'developer/message')
  assert.ok(developer, 'skill body not injected as developer instructions')
  assert.ok(JSON.stringify(developer).includes('Say hello warmly.'))
})

test('references: listReferences walks the session cwd', async (t) => {
  const backend = await startTestHarness(t)
  const cwd = tempCwd()
  fs.writeFileSync(path.join(cwd, 'notes.txt'), 'x')
  fs.mkdirSync(path.join(cwd, 'sub'))
  fs.writeFileSync(path.join(cwd, 'sub', 'deep.txt'), 'y')
  const { sessionId } = await backend.createSession(cwd)
  const references = await backend.listReferences(sessionId, '')
  assert.ok(references.some((reference) => reference.path === 'notes.txt' && reference.kind === 'file'))
  assert.ok(references.some((reference) => reference.path === 'sub/' && reference.kind === 'folder'))
  const filtered = await backend.listReferences(sessionId, 'notes')
  assert.ok(filtered.every((reference) => reference.path.includes('notes')))
})
