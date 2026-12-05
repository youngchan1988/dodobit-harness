// Local execution seam behind the wasm `host_exec` import: shell, file, and
// search operations for the bash/read/write/edit/glob/grep tools, plus the
// skill-walk ops, background jobs, and the file-reference walker (ported from
// the desktop host's local-exec.mjs). Caps and envelope marker semantics
// mirror the reference kernel contracts. The read-before-write observation
// policy lives in this worker instance, keyed by resolved absolute path, so
// relative/absolute spellings of the same file are one entry.
//
// Deviations from the reference: glob/grep walk the tree with JS RegExp
// instead of a bundled ripgrep binary (ripgrep-only regex constructs may
// differ); directory walking skips .git/node_modules/.venv/__pycache__/
// dist/target; read-backs cap at 50 KB / 2000 lines / 2000 chars per line,
// shell output at 64 KB per stream, shell timeout at 120 s default / 600 s
// cap (spawnSync timeout, SIGTERM kill). `ptc_run` and `mcp_tool` refuse
// (documented deviation — no PTC sandbox / MCP manager in this embedder).

import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { spawn, spawnSync, type ChildProcess } from 'node:child_process'
import { createHash, randomUUID } from 'node:crypto'

const SHELL_DEFAULT_TIMEOUT_MS = 120_000
const SHELL_MAX_TIMEOUT_MS = 600_000
const SHELL_MAX_STREAM_CHARS = 64 * 1024
const READ_MAX_BYTES = 51_200
const GLOB_MAX_RESULTS = 100
const GREP_MAX_MATCHES = 250
const GREP_MAX_LINE_CHARS = 2000
const GREP_MAX_FILE_BYTES = 1024 * 1024
const REFERENCE_MAX_RESULTS = 50
const SKIP_DIRS = new Set(['.git', 'node_modules', '.venv', '__pycache__', 'dist', 'target'])

// --- result-time diff (write/edit presentation payload) ------------------------

const DIFF_CONTEXT = 3
const DIFF_MAX_LINES = 600
const DIFF_REFINE_MAX = 300

type DiffOp = { kind: 'ctx' | 'del' | 'add'; text: string }

function lcsFlags(a: string[], b: string[]): DiffOp[] {
  const n = a.length
  const m = b.length
  const width = m + 1
  const dp = new Uint32Array((n + 1) * width)
  for (let i = n - 1; i >= 0; i -= 1) {
    for (let j = m - 1; j >= 0; j -= 1) {
      dp[i * width + j] =
        a[i] === b[j]
          ? dp[(i + 1) * width + j + 1] + 1
          : Math.max(dp[(i + 1) * width + j], dp[i * width + j + 1])
    }
  }
  const ops: DiffOp[] = []
  let i = 0
  let j = 0
  while (i < n && j < m) {
    if (a[i] === b[j]) {
      ops.push({ kind: 'ctx', text: a[i] })
      i += 1
      j += 1
    } else if (dp[(i + 1) * width + j] >= dp[i * width + j + 1]) {
      ops.push({ kind: 'del', text: a[i] })
      i += 1
    } else {
      ops.push({ kind: 'add', text: b[j] })
      j += 1
    }
  }
  while (i < n) {
    ops.push({ kind: 'del', text: a[i] })
    i += 1
  }
  while (j < m) {
    ops.push({ kind: 'add', text: b[j] })
    j += 1
  }
  return ops
}

function diffLineAt(ops: DiffOp[], index: number, offset: number): { before: number; after: number } {
  let before = offset
  let after = offset
  for (let k = 0; k < index; k += 1) {
    if (ops[k].kind === 'del') before += 1
    else if (ops[k].kind === 'add') after += 1
    else {
      before += 1
      after += 1
    }
  }
  return { before, after }
}

function computeDiff(before: string, after: string): {
  hunks: { beforeStart: number; afterStart: number; lines: DiffOp[] }[]
  additions: number
  deletions: number
  truncated: boolean
} {
  if (before === after) return { hunks: [], additions: 0, deletions: 0, truncated: false }
  const a = before.split('\n')
  const b = after.split('\n')
  let start = 0
  const common = Math.min(a.length, b.length)
  while (start < common && a[start] === b[start]) start += 1
  let endA = a.length
  let endB = b.length
  while (endA > start && endB > start && a[endA - 1] === b[endB - 1]) {
    endA -= 1
    endB -= 1
  }
  const midA = a.slice(start, endA)
  const midB = b.slice(start, endB)
  const ops: DiffOp[] =
    midA.length <= DIFF_REFINE_MAX && midB.length <= DIFF_REFINE_MAX
      ? lcsFlags(midA, midB)
      : [...midA.map((text) => ({ kind: 'del' as const, text })), ...midB.map((text) => ({ kind: 'add' as const, text }))]
  const additions = ops.filter((op) => op.kind === 'add').length
  const deletions = ops.filter((op) => op.kind === 'del').length
  const changeIdx: number[] = []
  for (let k = 0; k < ops.length; k += 1) {
    if (ops[k].kind !== 'ctx') changeIdx.push(k)
  }
  const clusters: number[][] = []
  let cluster: number[] = changeIdx.length > 0 ? [changeIdx[0]] : []
  for (let k = 1; k < changeIdx.length; k += 1) {
    if (changeIdx[k] - changeIdx[k - 1] <= DIFF_CONTEXT * 2 + 1) cluster.push(changeIdx[k])
    else {
      clusters.push(cluster)
      cluster = [changeIdx[k]]
    }
  }
  if (cluster.length > 0) clusters.push(cluster)
  const hunks: { beforeStart: number; afterStart: number; lines: DiffOp[] }[] = []
  let emitted = 0
  let truncated = false
  for (const idxs of clusters) {
    const from = Math.max(0, idxs[0] - DIFF_CONTEXT)
    const to = Math.min(ops.length, idxs[idxs.length - 1] + DIFF_CONTEXT + 1)
    const { before: beforeStart, after: afterStart } = diffLineAt(ops, from, start)
    if (emitted + (to - from) > DIFF_MAX_LINES) {
      truncated = true
      break
    }
    hunks.push({ beforeStart, afterStart, lines: ops.slice(from, to).map((op) => ({ kind: op.kind, text: op.text })) })
    emitted += to - from
  }
  return { hunks, additions, deletions, truncated }
}

// --- background jobs -------------------------------------------------------------

const JOB_LIVE_BYTES = 256 * 1024

interface JobStream {
  segments: { at: number; text: string }[]
  total: number
  earliest: number
}

interface BackgroundJob {
  id: string
  command: string
  cwd: string
  child: ChildProcess
  stdout: JobStream
  stderr: JobStream
  exit: { code: number; signal: string } | null
}

function jobStream(): JobStream {
  return { segments: [], total: 0, earliest: 0 }
}

function byteLength(text: string): number {
  return Buffer.byteLength(text, 'utf8')
}

function jobAppend(stream: JobStream, text: string): void {
  if (!text) return
  stream.segments.push({ at: stream.total, text })
  stream.total += byteLength(text)
  while (stream.total - stream.earliest > JOB_LIVE_BYTES && stream.segments.length > 1) {
    const first = stream.segments[0]
    stream.earliest = first.at + byteLength(first.text)
    stream.segments.shift()
  }
}

function jobReadStream(stream: JobStream, from: number): { text: string; nextOffset: number; lossy: boolean } {
  let start = from
  const lossy = start < stream.earliest
  if (lossy) start = stream.earliest
  let text = ''
  for (const segment of stream.segments) {
    const end = segment.at + byteLength(segment.text)
    if (end <= start) continue
    if (segment.at >= start) {
      text += segment.text
    } else {
      text += Buffer.from(segment.text, 'utf8').subarray(start - segment.at).toString('utf8')
    }
  }
  return { text, nextOffset: stream.total, lossy }
}

// --- the seam ----------------------------------------------------------------------

export interface ExecSeamOptions {
  /** Skill roots for the skill walk (see runtime/skill-roots.ts). */
  skillRoots?: () => { path: string; source: string; rank: number; writable: boolean }[]
  /** Plugin tool handlers pre-imported by the embedder: entryId -> (args) => result. */
  pluginHandlers?: Map<string, (args: Record<string, unknown>) => unknown>
  log?: (...parts: unknown[]) => void
}

export function sha256(buffer: Buffer | Uint8Array): string {
  return createHash('sha256').update(buffer).digest('hex')
}

export interface ExecSeam {
  /** The `host_exec` import: one JSON request in, one `{ok, data | error}` envelope out. */
  exec(rawRequest: string): string
  /** Reap every background job; resolves once SIGKILL has been sent to the stragglers. */
  dispose(): Promise<void>
}

export function createExecSeam(options: ExecSeamOptions = {}): ExecSeam {
  const skillRootsProvider =
    options.skillRoots ??
    (() => [] as { path: string; source: string; rank: number; writable: boolean }[])
  const pluginHandlers = options.pluginHandlers ?? new Map()
  const log = options.log ?? (() => {})

  // Resolved absolute path -> sha256 of the content at the last `read` op.
  const observed = new Map<string, string>()
  const backgroundJobs = new Map<string, BackgroundJob>()
  let backgroundJobSeq = 0

  const ok = (data: unknown) => JSON.stringify({ ok: true, data })
  const fail = (error: unknown) => JSON.stringify({ ok: false, error: String(error) })

  const baseDir = (cwd: unknown) => (typeof cwd === 'string' && cwd !== '' ? cwd : os.homedir())

  const resolvePath = (p: unknown, base: string): string => {
    if (typeof p !== 'string' || p === '') throw new Error('path must be a non-empty string')
    return path.resolve(base, p)
  }

  function globToRegex(pattern: string): RegExp {
    let out = '^'
    for (let i = 0; i < pattern.length; i += 1) {
      const ch = pattern[i]
      if (ch === '*') {
        if (pattern[i + 1] === '*') {
          i += 1
          if (pattern[i + 1] === '/') {
            i += 1
            out += '(?:.*/)?'
          } else {
            out += '.*'
          }
        } else {
          out += '[^/]*'
        }
      } else if (ch === '?') {
        out += '[^/]'
      } else {
        out += ch.replace(/[.+^${}()|[\]\\]/g, '\\$&')
      }
    }
    return new RegExp(`${out}$`)
  }

  function* walk(root: string, rel = ''): Generator<{ rel: string; abs: string; mtimeMs: number }> {
    let entries: fs.Dirent[]
    try {
      entries = fs.readdirSync(root, { withFileTypes: true })
    } catch {
      return
    }
    for (const entry of entries) {
      if (entry.isDirectory()) {
        if (SKIP_DIRS.has(entry.name)) continue
        yield* walk(path.join(root, entry.name), rel ? `${rel}/${entry.name}` : entry.name)
      } else if (entry.isFile()) {
        const abs = path.join(root, entry.name)
        let mtimeMs = 0
        try {
          mtimeMs = fs.statSync(abs).mtimeMs
        } catch {
          // raced deletion — list without mtime ordering
        }
        yield { rel: rel ? `${rel}/${entry.name}` : entry.name, abs, mtimeMs }
      }
    }
  }

  function searchRoot(req: { path?: unknown }, base: string): { root: string; stat: fs.Stats; raw: unknown } {
    const raw = req.path ?? '.'
    const root = resolvePath(raw, base)
    let stat: fs.Stats
    try {
      stat = fs.statSync(root)
    } catch {
      throw new Error(`cannot search "${String(raw)}": not found`)
    }
    return { root, stat, raw }
  }

  function doShell(req: { command?: unknown; timeoutMs?: unknown; workdir?: unknown }, base: string) {
    const command = req.command
    if (typeof command !== 'string' || command === '') throw new Error('invalid command: expected a non-empty string')
    const requested = Number(req.timeoutMs ?? SHELL_DEFAULT_TIMEOUT_MS)
    const timeout = Math.min(
      Math.max(1, Number.isFinite(requested) && requested > 0 ? requested : SHELL_DEFAULT_TIMEOUT_MS),
      SHELL_MAX_TIMEOUT_MS,
    )
    const cwd = req.workdir ? resolvePath(req.workdir, base) : base
    const run = spawnSync('/bin/bash', ['-c', command], {
      cwd,
      timeout,
      encoding: 'buffer',
      maxBuffer: 16 * 1024 * 1024,
      env: { ...process.env, NO_COLOR: '1', TERM: 'dumb' },
    })
    if (run.error && run.status === null && !run.signal && !run.stdout && !run.stderr) {
      throw new Error(`spawn failed: ${run.error.message}`)
    }
    const cap = (buffer: Buffer | null): [string, boolean] => {
      const text = (buffer ?? Buffer.alloc(0)).toString('utf8')
      return [text.slice(0, SHELL_MAX_STREAM_CHARS), text.length > SHELL_MAX_STREAM_CHARS]
    }
    const [stdout, stdoutTruncated] = cap(run.stdout)
    const [stderr, stderrTruncated] = cap(run.stderr)
    return {
      stdout,
      stderr,
      stdoutTruncated,
      stderrTruncated,
      exitCode: run.status ?? -1,
      signal: run.signal ?? '',
      timedOut: run.signal === 'SIGTERM',
      timeoutMs: timeout,
    }
  }

  function doRead(req: { path?: unknown; offset?: unknown; limit?: unknown; maxLineLength?: unknown }, base: string) {
    const abs = resolvePath(req.path, base)
    let stat: fs.Stats
    try {
      stat = fs.statSync(abs)
    } catch {
      throw new Error(`cannot read "${String(req.path)}": not found`)
    }
    if (!stat.isFile()) throw new Error(`cannot read "${String(req.path)}": not a regular file`)
    let buffer = fs.readFileSync(abs)
    const hash = sha256(buffer)
    const bytesTruncated = buffer.length > READ_MAX_BYTES
    if (bytesTruncated) buffer = buffer.subarray(0, READ_MAX_BYTES)
    const allLines = buffer.toString('utf8').split('\n')
    if (allLines.length > 1 && allLines[allLines.length - 1] === '') allLines.pop()
    const totalLines = allLines.length
    const offset = Math.max(1, Number(req.offset ?? 1) || 1)
    const limit = Math.max(1, Math.min(Number(req.limit ?? 2000) || 2000, 2000))
    const maxLineLength = Math.max(1, Number(req.maxLineLength ?? 2000) || 2000)
    if (totalLines > 0 && offset > totalLines) {
      throw new Error(`offset ${offset} is out of range for "${String(req.path)}" (${totalLines} lines)`)
    }
    const lines = allLines
      .slice(offset - 1, offset - 1 + limit)
      .map((line) =>
        line.length > maxLineLength ? `${line.slice(0, maxLineLength)} ... (line truncated to ${maxLineLength} chars)` : line,
      )
    observed.set(abs, hash)
    return { path: abs, lines, startLine: offset, totalLines, bytesTruncated, hash }
  }

  function requireObserved(req: { path?: unknown }, abs: string): string {
    const seen = observed.get(abs)
    if (seen === undefined) {
      throw new Error(`cannot modify "${String(req.path)}": file has not been read — read the file, then retry`)
    }
    const current = sha256(fs.readFileSync(abs))
    if (seen !== current) {
      throw new Error(`cannot modify "${String(req.path)}": file changed since it was read — re-read the file, then retry`)
    }
    return current
  }

  function doWrite(req: { path?: unknown; content?: unknown }, base: string) {
    const abs = resolvePath(req.path, base)
    const content = typeof req.content === 'string' ? req.content : ''
    let existed = false
    try {
      if (!fs.statSync(abs).isFile()) throw new Error(`cannot write "${String(req.path)}": not a regular file`)
      existed = true
    } catch (error) {
      if (String((error as Error)?.message).startsWith('cannot write')) throw error
    }
    if (existed) requireObserved(req, abs)
    const before = existed ? fs.readFileSync(abs, 'utf8') : ''
    fs.mkdirSync(path.dirname(abs), { recursive: true })
    fs.writeFileSync(abs, content, { mode: 0o600 })
    const hash = sha256(Buffer.from(content, 'utf8'))
    observed.set(abs, hash)
    return { path: abs, created: !existed, hash, diff: computeDiff(before, content) }
  }

  function doEdit(
    req: { path?: unknown; oldString?: unknown; newString?: unknown; replaceAll?: unknown },
    base: string,
  ) {
    const abs = resolvePath(req.path, base)
    let stat: fs.Stats
    try {
      stat = fs.statSync(abs)
    } catch {
      throw new Error(`cannot edit "${String(req.path)}": not found`)
    }
    if (!stat.isFile()) throw new Error(`cannot edit "${String(req.path)}": not a regular file`)
    requireObserved(req, abs)
    const oldString = typeof req.oldString === 'string' ? req.oldString : ''
    const newString = typeof req.newString === 'string' ? req.newString : ''
    if (oldString === '') throw new Error('old_string must be a non-empty string')
    if (oldString === newString) throw new Error('old_string and new_string must differ')
    const text = fs.readFileSync(abs, 'utf8')
    let count = 0
    for (let index = text.indexOf(oldString); index !== -1; index = text.indexOf(oldString, index + oldString.length)) {
      count += 1
    }
    if (count === 0) throw new Error(`The old_string was not found in "${String(req.path)}".`)
    if (count > 1 && !req.replaceAll) {
      throw new Error(
        `Found ${count} occurrences of old_string in "${String(req.path)}". Provide a longer, unique string or set replace_all.`,
      )
    }
    const updated = req.replaceAll ? text.split(oldString).join(newString) : text.replace(oldString, newString)
    fs.writeFileSync(abs, updated, { mode: 0o600 })
    const hash = sha256(Buffer.from(updated, 'utf8'))
    observed.set(abs, hash)
    return { path: abs, count: req.replaceAll ? count : 1, hash, diff: computeDiff(text, updated) }
  }

  function doGlob(req: { pattern?: unknown; path?: unknown; maxResults?: unknown }, base: string) {
    const pattern = typeof req.pattern === 'string' ? req.pattern : ''
    if (pattern === '') throw new Error('invalid pattern: expected a non-empty string')
    const { root, stat, raw } = searchRoot(req, base)
    if (!stat.isDirectory()) throw new Error(`cannot search "${String(raw)}": not a directory`)
    const regex = globToRegex(pattern)
    const basenameMode = !pattern.includes('/')
    const max = Math.max(1, Number(req.maxResults ?? GLOB_MAX_RESULTS) || GLOB_MAX_RESULTS)
    const all: { rel: string; abs: string; mtimeMs: number }[] = []
    for (const file of walk(root)) {
      if (regex.test(basenameMode ? path.basename(file.abs) : file.rel)) all.push(file)
    }
    all.sort((a, b) => b.mtimeMs - a.mtimeMs)
    return {
      files: all.slice(0, max).map((file) => file.rel),
      total: all.length,
      truncated: all.length > max,
    }
  }

  function doGrep(req: { pattern?: unknown; path?: unknown; include?: unknown; maxMatches?: unknown }, base: string) {
    const pattern = typeof req.pattern === 'string' ? req.pattern : ''
    if (pattern === '') throw new Error('invalid pattern: expected a non-empty string')
    let regex: RegExp
    try {
      regex = new RegExp(pattern, 'g')
    } catch (error) {
      throw new Error(`invalid pattern: ${String((error as Error)?.message ?? error)}`)
    }
    const { root, stat } = searchRoot(req, base)
    const includeRegex = typeof req.include === 'string' ? globToRegex(req.include) : null
    const max = Math.max(1, Number(req.maxMatches ?? GREP_MAX_MATCHES) || GREP_MAX_MATCHES)
    const targets: { abs: string; rel: string }[] = []
    if (stat.isFile()) {
      targets.push({ abs: root, rel: path.basename(root) })
    } else {
      for (const file of walk(root)) targets.push(file)
    }
    const matches: { file: string; line: number; text: string }[] = []
    let filesSearched = 0
    for (const target of targets) {
      if (matches.length >= max) break
      if (includeRegex && !includeRegex.test(target.rel)) continue
      let size = 0
      try {
        size = fs.statSync(target.abs).size
      } catch {
        continue
      }
      if (size > GREP_MAX_FILE_BYTES) continue
      let text: string
      try {
        text = fs.readFileSync(target.abs, 'utf8')
      } catch {
        continue
      }
      if (text.includes('\u0000')) continue
      filesSearched += 1
      const lines = text.split('\n')
      for (let i = 0; i < lines.length; i += 1) {
        regex.lastIndex = 0
        if (regex.test(lines[i])) {
          matches.push({ file: target.rel, line: i + 1, text: lines[i].slice(0, GREP_MAX_LINE_CHARS) })
          if (matches.length >= max) break
        }
      }
    }
    return {
      matches,
      total: matches.length,
      truncated: matches.length >= max,
      filesSearched,
    }
  }

  function doJobSpawn(req: { command?: unknown; workdir?: unknown }, base: string) {
    const command = req.command
    if (typeof command !== 'string' || command === '') throw new Error('invalid command: expected a non-empty string')
    const cwd = req.workdir ? resolvePath(req.workdir, base) : base
    backgroundJobSeq += 1
    const id = `job-${backgroundJobSeq}`
    const child = spawn('/bin/bash', ['-c', command], {
      cwd,
      detached: true,
      stdio: ['ignore', 'pipe', 'pipe'],
    })
    const job: BackgroundJob = {
      id,
      command,
      cwd,
      child,
      stdout: jobStream(),
      stderr: jobStream(),
      exit: null,
    }
    child.stdout?.on('data', (chunk: Buffer) => jobAppend(job.stdout, chunk.toString('utf8')))
    child.stderr?.on('data', (chunk: Buffer) => jobAppend(job.stderr, chunk.toString('utf8')))
    child.on('exit', (code, signal) => {
      job.exit = { code: code ?? -1, signal: signal ?? '' }
    })
    backgroundJobs.set(id, job)
    return { jobId: id, cwd }
  }

  function doJobRead(req: { jobId?: unknown; channel?: unknown; from?: unknown }) {
    const job = backgroundJobs.get(String(req.jobId))
    if (!job) throw new Error(`unknown job: ${String(req.jobId)}`)
    const stream = req.channel === 'stderr' ? job.stderr : job.stdout
    const read = jobReadStream(stream, Math.max(0, Number(req.from ?? 0)))
    return {
      ...read,
      exited: job.exit !== null,
      exitCode: job.exit?.code ?? null,
      signal: job.exit?.signal ?? '',
    }
  }

  // Background jobs run detached (their own session and process group), so a
  // signal to `-pid` reaches the whole tree — the bash leader and whatever it
  // spawned — instead of orphaning grandchildren. Falls back to the leader
  // alone when the group is already gone.
  function signalJob(job: BackgroundJob, signal: NodeJS.Signals): void {
    const pid = job.child.pid
    if (pid === undefined) return
    try {
      process.kill(-pid, signal)
    } catch {
      try {
        job.child.kill(signal)
      } catch {
        // already gone
      }
    }
  }

  function doJobKill(req: { jobId?: unknown }) {
    const jobId = String(req.jobId)
    const job = backgroundJobs.get(jobId)
    if (!job) throw new Error(`unknown job: ${jobId}`)
    if (job.exit === null) {
      signalJob(job, 'SIGTERM')
      setTimeout(() => {
        if (job.exit === null) signalJob(job, 'SIGKILL')
      }, 3000).unref()
    }
    return { killed: true }
  }

  // Shutdown: reap every background job this seam spawned (SIGTERM, then
  // SIGKILL for whatever ignores it) so nothing outlives the harness.
  async function dispose(): Promise<void> {
    const live = [...backgroundJobs.values()].filter((job) => job.exit === null)
    for (const job of live) signalJob(job, 'SIGTERM')
    if (live.every((job) => job.exit !== null)) return
    await new Promise<void>((resolve) => setTimeout(resolve, 200))
    for (const job of live) {
      if (job.exit === null) signalJob(job, 'SIGKILL')
    }
  }

  function doSkillListDir(req: { path?: unknown }) {
    const target = req.path
    if (typeof target !== 'string' || target === '') return { entries: [] }
    let entries: fs.Dirent[]
    try {
      entries = fs.readdirSync(target, { withFileTypes: true })
    } catch {
      return { entries: [] }
    }
    return {
      entries: entries.map((entry) => ({
        name: entry.name,
        entryType: entry.isDirectory() ? 'directory' : entry.isFile() ? 'file' : 'other',
        path: path.join(target, entry.name),
      })),
    }
  }

  function doSkillReadText(req: { path?: unknown }) {
    const target = req.path
    if (typeof target !== 'string' || target === '') return { text: null }
    try {
      return { text: fs.readFileSync(target, 'utf8') }
    } catch {
      return { text: null }
    }
  }

  const hostExec = (rawRequest: string): string => {
    let req: Record<string, unknown>
    try {
      req = JSON.parse(rawRequest) as Record<string, unknown>
    } catch (error) {
      return fail(`invalid exec request: ${String((error as Error)?.message ?? error)}`)
    }
    const op = String(req.op ?? '')
    try {
      const base = baseDir(req.cwd)
      switch (op) {
        case 'shell':
          return ok(doShell(req, base))
        case 'read':
          return ok(doRead(req, base))
        case 'write':
          return ok(doWrite(req, base))
        case 'edit':
          return ok(doEdit(req, base))
        case 'glob':
          return ok(doGlob(req, base))
        case 'grep':
          return ok(doGrep(req, base))
        case 'job_spawn':
          return ok(doJobSpawn(req, base))
        case 'job_read':
          return ok(doJobRead(req))
        case 'job_kill':
          return ok(doJobKill(req))
        case 'skill_roots':
          return ok({ roots: skillRootsProvider() })
        case 'skill_list_dir':
          return ok(doSkillListDir(req))
        case 'skill_read_text':
          return ok(doSkillReadText(req))
        case 'plugin_tool': {
          // The embedder pre-imported every enabled plugin handler; a missing
          // entry means the manifest and the preload disagree.
          const handler = pluginHandlers.get(String(req.entryId ?? ''))
          if (typeof handler !== 'function') return fail(`no plugin handler for ${String(req.entryId)}`)
          const result = handler((req.args as Record<string, unknown>) ?? {})
          return ok(result === undefined ? {} : result)
        }
        case 'ptc_run':
          return fail('ptc sandbox is not available in this backend build (run_code is a documented deviation)')
        case 'mcp_tool':
          return fail('mcp proxy tools are not available in this backend build (no MCP manager)')
        default:
          return fail(`unknown op: ${op}`)
      }
    } catch (error) {
      log(`exec ${op} failed: ${String((error as Error)?.message ?? error)}`)
      return fail((error as Error)?.message ?? String(error))
    }
  }

  return { exec: hostExec, dispose }
}

// File-reference candidates for the composer `@` menu: relative paths under
// the session cwd (files and drillable directories), substring-filtered by
// the query on the full relative path, capped. Folders render with a trailing
// slash.
export function listReferences(
  cwd: string,
  query: string,
  maxResults = REFERENCE_MAX_RESULTS,
): { path: string; kind: 'file' | 'folder' }[] {
  if (typeof cwd !== 'string' || cwd === '' || !fs.existsSync(cwd)) return []
  const q = typeof query === 'string' ? query.trim().toLowerCase() : ''
  const results: { path: string; kind: 'file' | 'folder' }[] = []
  const visit = (abs: string, rel: string): void => {
    if (results.length >= maxResults) return
    let entries: fs.Dirent[]
    try {
      entries = fs.readdirSync(abs, { withFileTypes: true })
    } catch {
      return
    }
    for (const entry of entries) {
      if (results.length >= maxResults) return
      const relPath = rel ? `${rel}/${entry.name}` : entry.name
      if (entry.isDirectory()) {
        if (SKIP_DIRS.has(entry.name)) continue
        if (!q || relPath.toLowerCase().includes(q)) results.push({ path: `${relPath}/`, kind: 'folder' })
        visit(path.join(abs, entry.name), relPath)
      } else if (entry.isFile()) {
        if (!q || relPath.toLowerCase().includes(q)) results.push({ path: relPath, kind: 'file' })
      }
    }
  }
  visit(cwd, '')
  return results
}
