// The mock LLM: deterministic records for E2E flows, keyed on slash commands
// in the latest user message (ported from the desktop host's mockLlm).
//
// The request is one LoopRequest JSON (`llm_seam.mbt`): `{purpose?, messages?
// : [{role, content:[{type, text?}]}]}`. The return value is a JSON array of
// chunk records — the same `{"t": kind, "i": index, ...}` vocabulary
// `abi_llm_stream_feed` consumes.

import { workerSleep } from './seams.ts'

interface MockMessage {
  role?: string
  content?: { text?: string }[]
}

interface MockRequest {
  purpose?: string
  messages?: MockMessage[]
}

function textOf(message?: MockMessage): string {
  return (message?.content ?? []).map((block) => block.text ?? '').join('')
}

function lastUserText(request: MockRequest): string {
  const lastUser = [...(request.messages ?? [])].reverse().find((m) => m.role === 'user')
  return textOf(lastUser)
}

function toolCallChunks(name: string, args: string): string {
  return JSON.stringify([
    { t: 'start', i: 0, b: 'tool_call' },
    { t: 'toolcall', i: 0, id: 'call1', name, args },
    { t: 'end', i: 0, block: { type: 'tool_call', id: 'call1', name, arguments: args } },
    { t: 'usage', i: 0, in: 3, out: 5 },
    { t: 'finish', i: 0, r: 'tool_calls' },
  ])
}

export function cancelledChunks(): string {
  return JSON.stringify([
    { t: 'finish', i: 0, r: 'error', message: 'cancelled by user', code: 'cancelled' },
  ])
}

function replyChunks(reasoning: string, reply: string, input: number, output: number): string {
  return JSON.stringify([
    { t: 'start', i: 0, b: 'reasoning' },
    { t: 'reasoning', i: 0, d: reasoning },
    { t: 'end', i: 0, block: { type: 'reasoning', text: reasoning } },
    { t: 'start', i: 1, b: 'text' },
    { t: 'text', i: 1, d: reply },
    { t: 'end', i: 1, block: { type: 'text', text: reply } },
    { t: 'usage', i: 1, in: input, out: output },
    { t: 'finish', i: 1, r: 'stop' },
  ])
}

function textReplyChunks(reply: string, input: number, output: number): string {
  return JSON.stringify([
    { t: 'start', i: 0, b: 'text' },
    { t: 'text', i: 0, d: reply },
    { t: 'end', i: 0, block: { type: 'text', text: reply } },
    { t: 'usage', i: 0, in: input, out: output },
    { t: 'finish', i: 0, r: 'stop' },
  ])
}

export interface MockLlmOptions {
  /** Pause before answering so embedders can observe events mid-turn. */
  delayMs?: number
  /** Returns true when the turn was cancelled; the mock then answers cancelledChunks. */
  cancelled?: () => boolean
}

export function mockLlm(requestJson: string, options: MockLlmOptions = {}): string {
  let request: MockRequest
  try {
    request = JSON.parse(requestJson) as MockRequest
  } catch {
    request = {}
  }

  // Compaction pass: the harness asks for a structured summary.
  if (request.purpose === 'compaction') {
    const summary = '## Primary Request and Intent\n(milestone-3 e2e compaction summary of the earlier span)'
    return JSON.stringify([
      { t: 'start', i: 0, b: 'text' },
      { t: 'text', i: 0, d: summary },
      { t: 'end', i: 0, block: { type: 'text', text: summary } },
      { t: 'usage', i: 0, in: 10, out: 20 },
      { t: 'finish', i: 0, r: 'stop' },
    ])
  }

  const text = lastUserText(request)
  // Step 2 of a scripted tool flow: the newest message is the tool result.
  const lastMessage = (request.messages ?? [])[ (request.messages ?? []).length - 1]
  if (lastMessage?.role === 'tool') {
    return replyChunks('工具结果已返回，整理输出。', `tool: ${textOf(lastMessage)}`, 3, 5)
  }

  // Scripted tool calls for the decision/cancel/local-tool flows.
  if (text.startsWith('/ask ')) {
    const args = JSON.stringify({
      questions: [
        { id: 'q1', question: text.slice(5), options: [{ label: '选项A' }, { label: '选项B' }], multiSelect: false },
      ],
    })
    return toolCallChunks('ask_user_question', args)
  }
  if (text.startsWith('/ptc ')) {
    return toolCallChunks('run_code', JSON.stringify({ description: 'run ptc program', code: text.slice(5) }))
  }
  if (text.startsWith('/run ')) {
    return toolCallChunks('host_echo', JSON.stringify({ message: text.slice(5) }))
  }
  if (text.startsWith('/subagent ')) {
    return toolCallChunks('subagent', JSON.stringify({ description: 'e2e delegation', prompt: text.slice(10) }))
  }
  if (text.startsWith('/skill ')) {
    return toolCallChunks('skill', JSON.stringify({ name: text.slice(7).trim() }))
  }
  if (text.startsWith('/jobout ')) {
    return toolCallChunks('job_output', JSON.stringify({ job_id: text.slice(8).trim() }))
  }
  if (text.startsWith('/jobkill ')) {
    return toolCallChunks('job_kill', JSON.stringify({ job_id: text.slice(9).trim(), reason: 'e2e kill' }))
  }
  if (text.startsWith('/joblist')) {
    return toolCallChunks('job_list', JSON.stringify({}))
  }
  // Generic tool trigger: `/tool <name> {json args}` calls any registered tool
  // by name (the harness validates against its schema).
  if (text.startsWith('/tool ')) {
    const rest = text.slice(6)
    const split = rest.indexOf(' ')
    const name = split > 0 ? rest.slice(0, split) : rest
    const rawArgs = split > 0 ? rest.slice(split + 1) : '{}'
    let args = '{}'
    try {
      args = JSON.stringify(JSON.parse(rawArgs))
    } catch {
      // Keep the literal; the tool's argument schema reports the violation.
    }
    return toolCallChunks(name, args)
  }
  // Prompt-section probe: report whether a marker string reached the assembled
  // system prompt.
  if (text.startsWith('/prompt ')) {
    const needle = text.slice(8).trim()
    const system = (request.messages ?? [])
      .filter((m) => m.role === 'system')
      .map((m) => textOf(m))
      .join('\n---\n')
    const reply = `prompt: ${system.includes(needle) ? 'present' : 'missing'}`
    return textReplyChunks(reply, 2, 3)
  }
  if (text.startsWith('/shb ')) {
    return toolCallChunks(
      'bash',
      JSON.stringify({ description: 'run background job', run_in_background: true, command: text.slice(5) }),
    )
  }
  if (text.startsWith('/sh ')) {
    return toolCallChunks('bash', JSON.stringify({ description: 'run e2e command', command: text.slice(4) }))
  }
  if (text.startsWith('/sht ')) {
    // timeoutMs variant: "/sht <ms> <command>"
    const rest = text.slice(5)
    const split = rest.indexOf(' ')
    const timeoutMs = Number(rest.slice(0, split))
    return toolCallChunks(
      'bash',
      JSON.stringify({ description: 'run timed command', timeoutMs, command: rest.slice(split + 1) }),
    )
  }
  if (text.startsWith('/readat ')) {
    // "/readat <path> <offset> [limit]"
    const parts = text.slice(8).split(' ')
    const args: Record<string, unknown> = { file_path: parts[0], offset: Number(parts[1]) }
    if (parts[2] !== undefined && parts[2] !== '') args.limit = Number(parts[2])
    return toolCallChunks('read', JSON.stringify(args))
  }
  if (text.startsWith('/read ')) {
    return toolCallChunks('read', JSON.stringify({ file_path: text.slice(6) }))
  }
  if (text.startsWith('/write ')) {
    const split = text.slice(7).indexOf(' :: ')
    const target = text.slice(7, 7 + split)
    return toolCallChunks('write', JSON.stringify({ file_path: target, content: text.slice(7 + split + 4) }))
  }
  if (text.startsWith('/edit ')) {
    const parts = text.slice(6).split(' :: ')
    return toolCallChunks('edit', JSON.stringify({ file_path: parts[0], old_string: parts[1], new_string: parts[2] }))
  }
  if (text.startsWith('/editall ')) {
    const parts = text.slice(9).split(' :: ')
    return toolCallChunks(
      'edit',
      JSON.stringify({ file_path: parts[0], old_string: parts[1], new_string: parts[2], replace_all: true }),
    )
  }
  if (text.startsWith('/glob ')) {
    return toolCallChunks('glob', JSON.stringify({ pattern: text.slice(6) }))
  }
  if (text.startsWith('/grep ')) {
    return toolCallChunks('grep', JSON.stringify({ pattern: text.slice(6) }))
  }

  const compacted = (request.messages ?? []).some((m) => JSON.stringify(m.content ?? []).includes('<compacted-summary>'))
  const reply = `${compacted ? 'compacted-echo' : 'echo'}: ${text}`
  // Optional pause so embedders can observe events streaming out mid-turn.
  if ((options.delayMs ?? 0) > 0) workerSleep(options.delayMs as number)
  if (options.cancelled?.()) return cancelledChunks()
  return replyChunks('解析请求并组织回答。', reply, 3, 5)
}
