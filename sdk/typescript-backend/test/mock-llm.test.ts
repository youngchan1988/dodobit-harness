// Fast unit tests for the mock LLM command language and the error envelope
// unwrapping — no wasm, no worker.

import test from 'node:test'
import assert from 'node:assert/strict'
import { mockLlm, cancelledChunks } from '../src/runtime/mock-llm.ts'
import { HarnessBackendError, unwrapEnvelope } from '../src/errors.ts'

function lastUserText(request: object): string {
  const parsed = request as { messages?: { role?: string; content?: { text?: string }[] }[] }
  const lastUser = [...(parsed.messages ?? [])].reverse().find((m) => m.role === 'user')
  return (lastUser?.content ?? []).map((b) => b.text ?? '').join('')
}

function parseChunks(records: string): Record<string, unknown>[] {
  const parsed: unknown = JSON.parse(records)
  assert.ok(Array.isArray(parsed))
  return parsed as Record<string, unknown>[]
}

function request(text: string): string {
  return JSON.stringify({ messages: [{ role: 'user', content: [{ type: 'text', text }] }] })
}

test('echo: plain text answers with an echo reply', () => {
  const chunks = parseChunks(mockLlm(request('你好')))
  const textChunk = chunks.find((chunk) => chunk.t === 'text') as { d?: string } | undefined
  assert.equal(textChunk?.d, 'echo: 你好')
})

test('compaction purpose returns the summary record set', () => {
  const chunks = parseChunks(mockLlm(JSON.stringify({ purpose: 'compaction' })))
  const textChunk = chunks.find((chunk) => chunk.t === 'text') as { d?: string } | undefined
  assert.ok(textChunk?.d?.includes('Primary Request and Intent'))
})

test('tool-result step 2 answers tool:', () => {
  const chunks = parseChunks(
    mockLlm(
      JSON.stringify({
        messages: [{ role: 'user', content: [{ type: 'text', text: 'hi' }] }, { role: 'tool', content: [{ type: 'text', text: 'echo: x' }] }],
      }),
    ),
  )
  const textChunk = chunks.find((chunk) => chunk.t === 'text') as { d?: string } | undefined
  assert.equal(textChunk?.d, 'tool: echo: x')
})

test('/run triggers host_echo with the message argument', () => {
  const chunks = parseChunks(mockLlm(request('/run 你好 e2e')))
  const call = chunks.find((chunk) => chunk.t === 'toolcall') as { name?: string; args?: string } | undefined
  assert.equal(call?.name, 'host_echo')
  assert.deepEqual(JSON.parse(call?.args ?? '{}'), { message: '你好 e2e' })
})

test('/ask triggers ask_user_question with two options', () => {
  const chunks = parseChunks(mockLlm(request('/ask 问题内容')))
  const call = chunks.find((chunk) => chunk.t === 'toolcall') as { name?: string; args?: string } | undefined
  assert.equal(call?.name, 'ask_user_question')
  const args = JSON.parse(call?.args ?? '{}') as { questions?: { id: string; options: unknown[] }[] }
  assert.equal(args.questions?.[0]?.id, 'q1')
  assert.equal(args.questions?.[0]?.options.length, 2)
})

test('/sh, /read, /write, /edit, /glob, /grep route to their tools', () => {
  const cases: [string, string, object][] = [
    ['/sh ls -la', 'bash', { description: 'run e2e command', command: 'ls -la' }],
    ['/read notes.txt', 'read', { file_path: 'notes.txt' }],
    ['/write a.txt :: hello', 'write', { file_path: 'a.txt', content: 'hello' }],
    ['/edit a.txt :: old :: new', 'edit', { file_path: 'a.txt', old_string: 'old', new_string: 'new' }],
    ['/editall a.txt :: old :: new', 'edit', { file_path: 'a.txt', old_string: 'old', new_string: 'new', replace_all: true }],
    ['/glob *.mbt', 'glob', { pattern: '*.mbt' }],
    ['/grep TODO', 'grep', { pattern: 'TODO' }],
  ]
  for (const [input, tool, expected] of cases) {
    const chunks = parseChunks(mockLlm(request(input)))
    const call = chunks.find((chunk) => chunk.t === 'toolcall') as { name?: string; args?: string } | undefined
    assert.equal(call?.name, tool, input)
    assert.deepEqual(JSON.parse(call?.args ?? '{}'), expected, input)
  }
})

test('/tool triggers an arbitrary tool with parsed args', () => {
  const chunks = parseChunks(mockLlm(request('/tool my_tool {"a":1}')))
  const call = chunks.find((chunk) => chunk.t === 'toolcall') as { name?: string; args?: string } | undefined
  assert.equal(call?.name, 'my_tool')
  assert.deepEqual(JSON.parse(call?.args ?? '{}'), { a: 1 })
})

test('/prompt reports present when the marker reached the system prompt', () => {
  const chunks = parseChunks(
    mockLlm(
      JSON.stringify({
        messages: [
          { role: 'system', content: [{ type: 'text', text: 'writing pack marker here' }] },
          { role: 'user', content: [{ type: 'text', text: '/prompt writing pack' }] },
        ],
      }),
    ),
  )
  const textChunk = chunks.find((chunk) => chunk.t === 'text') as { d?: string } | undefined
  assert.equal(textChunk?.d, 'prompt: present')
})

test('cancelled option answers with the cancelled finish record', () => {
  const chunks = parseChunks(mockLlm(request('hello'), { cancelled: () => true }))
  const finish = chunks.find((chunk) => chunk.t === 'finish') as { r?: string; e?: { code?: string } } | undefined
  assert.equal(finish?.r, 'error')
  assert.ok(JSON.stringify(chunks).includes('cancelled'))
  assert.ok(cancelledChunks().includes('cancelled'))
})

test('unwrapEnvelope throws HarnessBackendError carrying the error code', () => {
  assert.throws(() => unwrapEnvelope({ ok: false, error: 'unknown session: s1' }), (error: unknown) => {
    assert.ok(error instanceof HarnessBackendError)
    assert.equal((error as HarnessBackendError).message, 'unknown session: s1')
    assert.equal((error as HarnessBackendError).code, 'unknown session: s1')
    return true
  })
  assert.throws(() => unwrapEnvelope(null), HarnessBackendError)
  assert.equal(unwrapEnvelope<{ v: number }>({ ok: true, data: { v: 7 } }).v, 7)
})
