// One-shot LLM dispatch child. The worker spawns this per `LlmSeam.stream`
// call (wasm runs the agent loop synchronously) and reads stdout
// synchronously while the wasm loop blocks in the import, so the protocol is:
// argv[2] = request JSON file, argv[3] = config JSON file, stdout = one
// NDJSON record per chunk as the SSE stream produces it (`{"t":...}` line
// format understood by abi/llm_seam.mbt, or a single `{"error":...}` line).
// Emitting per delta is the whole point — the worker feeds every line back
// into wasm immediately, which is what makes embedders stream in real time.
//
// Speaks the OpenAI-compatible chat-completions streaming dialect
// (DeepSeek, OpenAI, Moonshot, vLLM, ...).

import fs from 'node:fs'

interface FetchMessage {
  role?: string
  content?: { type?: string; text?: string; id?: string; name?: string; arguments?: string; dataUrl?: string; handleText?: string; attachment?: { name?: string } }[]
  toolCallId?: string
  tool_call_id?: string
}

interface FetchRequest {
  model?: string
  messages?: FetchMessage[]
  tools?: { name?: string; description?: string; parameters?: unknown }[]
}

interface FetchConfig {
  baseUrl?: string
  apiKey?: string
  model?: string
  headers?: Record<string, string>
  sessionId?: string
  /** Request deadline; the embedder's `llmTimeoutMs` option, else DODOBIT_LLM_TIMEOUT_MS. */
  timeoutMs?: number
}

function fail(message: string): never {
  process.stdout.write(`${JSON.stringify({ error: message })}\n`)
  process.exit(0)
}

const [, , requestPath, configPath] = process.argv
if (!requestPath || !configPath) fail('usage: llm-fetch.ts <request.json> <config.json>')

let request: FetchRequest
let config: FetchConfig
try {
  request = JSON.parse(fs.readFileSync(requestPath, 'utf8')) as FetchRequest
  config = JSON.parse(fs.readFileSync(configPath, 'utf8')) as FetchConfig
} catch (error) {
  fail(`bad inputs: ${String((error as Error)?.message ?? error)}`)
}

const baseUrl = (config.baseUrl ?? 'https://api.deepseek.com').replace(/\/+$/, '')
const apiKey = config.apiKey ?? ''
const model = config.model || request.model || 'deepseek-chat'
const requestedTimeout = Number(config.timeoutMs ?? process.env.DODOBIT_LLM_TIMEOUT_MS ?? 300_000)
const timeoutMs = Number.isFinite(requestedTimeout) && requestedTimeout > 0 ? requestedTimeout : 300_000

// Managed headers (dsh endpoint contract): caller/profile headers may set
// anything except accept/authorization — those two stay owned here so the
// Bearer wiring cannot be broken by a profile header. A `{session}` value is
// a placeholder the dispatch fills with the current conversation id (dropped
// when dispatching outside a turn, e.g. compaction probes).
const customHeaders: Record<string, string> = {}
if (config.headers && typeof config.headers === 'object' && !Array.isArray(config.headers)) {
  for (const [name, value] of Object.entries(config.headers)) {
    if (!name || typeof value !== 'string') continue
    const lower = name.toLowerCase()
    if (lower === 'accept' || lower === 'authorization' || lower === 'content-type') continue
    if (value === '{session}') {
      if (typeof config.sessionId === 'string' && config.sessionId) customHeaders[name] = config.sessionId
      continue
    }
    customHeaders[name] = value
  }
}

function textOf(message?: FetchMessage): string {
  if (!message || !Array.isArray(message.content)) return ''
  return message.content
    .filter((block) => block.type === 'text' || block.type === 'reasoning')
    .map((block) => block.text ?? '')
    .join('')
}

// Error bodies arrive in provider-specific shapes ({error:{message}} is the
// OpenAI dialect, {error:{type,message}} the Anthropic-ish one); surface the
// human text instead of a raw JSON dump in the chat timeline.
function httpErrorText(body: string): string {
  try {
    const parsed = JSON.parse(body) as { error?: { message?: string; type?: string }; message?: string }
    const inner = parsed?.error ?? parsed
    const message = inner?.message ?? parsed?.message
    if (typeof message === 'string' && message) return message.slice(0, 500)
  } catch {
    // not JSON — fall through to the raw body
  }
  return body.slice(0, 500)
}

// File blocks never reach the provider natively: the worker resolved each
// one to a `handleText` pointing at the read-only stored copy.
function fileHandleTexts(message?: FetchMessage): string[] {
  if (!message || !Array.isArray(message.content)) return []
  return message.content
    .filter((block) => block.type === 'file')
    .map((block) => block.handleText ?? `[File "${block.attachment?.name ?? 'file'}": unavailable]`)
}

// User content becomes the OpenAI multipart array when images are present:
// one text part (handles included) plus one image_url part per resolvable
// image (the worker pre-resolved bytes into `dataUrl`).
function userContentOf(message: FetchMessage): string | { type: string; text?: string; image_url?: { url: string } }[] {
  const images = (message.content ?? []).filter(
    (block): block is typeof block & { dataUrl: string } => block.type === 'image' && typeof block.dataUrl === 'string',
  )
  if (images.length === 0) return textOf(message)
  const parts: { type: string; text?: string; image_url?: { url: string } }[] = []
  const text = [textOf(message), ...fileHandleTexts(message)].filter(Boolean).join('\n')
  parts.push({ type: 'text', text })
  for (const block of images) {
    parts.push({ type: 'image_url', image_url: { url: block.dataUrl } })
  }
  return parts
}

function toolCallsOf(message: FetchMessage): { id: string; type: string; function: { name: string; arguments: string } }[] | undefined {
  if (!message || !Array.isArray(message.content)) return undefined
  const calls = message.content.filter((block) => block.type === 'tool_call')
  if (calls.length === 0) return undefined
  return calls.map((block) => ({
    id: block.id ?? '',
    type: 'function',
    function: { name: block.name ?? '', arguments: block.arguments ?? '' },
  }))
}

function toOpenAiMessages(messages: FetchMessage[]): Record<string, unknown>[] {
  const out: Record<string, unknown>[] = []
  for (const message of messages) {
    if (message.role === 'system') {
      out.push({ role: 'system', content: textOf(message) })
    } else if (message.role === 'user') {
      out.push({ role: 'user', content: userContentOf(message) })
    } else if (message.role === 'assistant') {
      const entry: Record<string, unknown> = { role: 'assistant', content: textOf(message) }
      const calls = toolCallsOf(message)
      if (calls) {
        entry.content = null
        entry.tool_calls = calls
      }
      out.push(entry)
    } else if (message.role === 'tool') {
      out.push({
        role: 'tool',
        tool_call_id: message.toolCallId ?? message.tool_call_id ?? '',
        content: textOf(message),
      })
    }
  }
  return out
}

function toOpenAiTools(tools?: FetchRequest['tools']): Record<string, unknown>[] | undefined {
  if (!Array.isArray(tools) || tools.length === 0) return undefined
  return tools.map((tool) => ({
    type: 'function',
    function: {
      name: tool.name ?? '',
      description: tool.description ?? '',
      parameters: tool.parameters ?? { type: 'object', properties: {} },
    },
  }))
}

async function main(): Promise<void> {
  const body: Record<string, unknown> = {
    model,
    messages: toOpenAiMessages(request.messages ?? []),
    stream: true,
    stream_options: { include_usage: true },
  }
  const tools = toOpenAiTools(request.tools)
  if (tools) body.tools = tools

  const response = await fetch(`${baseUrl}/chat/completions`, {
    method: 'POST',
    headers: {
      'content-type': 'application/json',
      ...customHeaders,
      authorization: `Bearer ${apiKey}`,
    },
    body: JSON.stringify(body),
    // The deadline lives here (the worker reads stdout synchronously and
    // cannot time-box); the abort covers both the connect and a stalled body.
    signal: AbortSignal.timeout(timeoutMs),
  })

  if (!response.ok) {
    const text = await response.text().catch(() => '')
    fail(`HTTP ${response.status}: ${httpErrorText(text)}`)
  }
  if (!response.body) fail('empty response body')

  // One record per line, written as the SSE stream produces it — the worker
  // reads this pipe synchronously and feeds each record back into the wasm
  // assembler immediately, so buffering here would defeat streaming.
  const emit = (record: unknown) => process.stdout.write(`${JSON.stringify(record)}\n`)
  // Text and reasoning deltas must occupy separate block indices: the wasm
  // assembler keys blocks by index and fixes the type on first touch, so
  // sharing index 0 would append the answer into the reasoning block. Each
  // kind claims the next free index once; tool-call blocks continue after.
  let nextIndex = 0
  const kindIndex: Record<string, number> = {}
  const emitText = (kind: string, delta: string) => {
    if (!delta) return
    if (kindIndex[kind] === undefined) {
      kindIndex[kind] = nextIndex
      nextIndex += 1
    }
    emit({ t: kind, i: kindIndex[kind], d: delta })
  }
  const toolAcc = new Map<number, { id: string; name: string; args: string }>()

  const decoder = new TextDecoder()
  let buffer = ''
  for await (const part of response.body) {
    buffer += decoder.decode(part as Uint8Array, { stream: true })
    let newline: number
    while ((newline = buffer.indexOf('\n')) >= 0) {
      const line = buffer.slice(0, newline).trim()
      buffer = buffer.slice(newline + 1)
      if (!line.startsWith('data:')) continue
      const payload = line.slice(5).trim()
      if (payload === '[DONE]') continue
      let parsed: {
        choices?: { delta?: { reasoning_content?: string; content?: string; tool_calls?: { index?: number; id?: string; function?: { name?: string; arguments?: string } }[] }; finish_reason?: string }[]
        usage?: { prompt_tokens?: number; completion_tokens?: number; total_tokens?: number }
      }
      try {
        parsed = JSON.parse(payload)
      } catch {
        continue
      }
      const choice = parsed.choices?.[0]
      const delta = choice?.delta ?? {}
      if (typeof delta.reasoning_content === 'string' && delta.reasoning_content) {
        emitText('reasoning', delta.reasoning_content)
      }
      if (typeof delta.content === 'string' && delta.content) {
        emitText('text', delta.content)
      }
      if (Array.isArray(delta.tool_calls)) {
        for (const call of delta.tool_calls) {
          const slot = toolAcc.get(call.index ?? 0) ?? { id: '', name: '', args: '' }
          if (call.id) slot.id = call.id
          if (call.function?.name) slot.name += call.function.name
          if (call.function?.arguments) slot.args += call.function.arguments
          toolAcc.set(call.index ?? 0, slot)
        }
      }
      if (parsed.usage) {
        emit({
          t: 'usage',
          i: 0,
          in: parsed.usage.prompt_tokens ?? 0,
          out: parsed.usage.completion_tokens ?? 0,
          total: parsed.usage.total_tokens,
        })
      }
      if (choice?.finish_reason) {
        for (const [, slot] of toolAcc) {
          emit({ t: 'start', i: nextIndex, b: 'tool_call' })
          emit({
            t: 'toolcall',
            i: nextIndex,
            id: slot.id || `call_${nextIndex}`,
            name: slot.name,
            args: slot.args,
          })
          emit({
            t: 'end',
            i: nextIndex,
            block: {
              type: 'tool_call',
              id: slot.id || `call_${nextIndex}`,
              name: slot.name,
              arguments: slot.args,
            },
          })
          nextIndex += 1
        }
        toolAcc.clear()
        const reasonMap: Record<string, string> = {
          stop: 'stop',
          tool_calls: 'tool_calls',
          length: 'max_tokens',
        }
        emit({
          t: 'finish',
          i: 0,
          r: reasonMap[choice.finish_reason] ?? 'stop',
        })
      }
    }
  }
}

main().catch((error) => {
  fail(String((error as Error)?.message ?? error))
})
