// Host-seam building blocks: the session JSONL file store, the wall clock,
// and small worker-thread utilities shared by the seam implementations.
//
// Session persistence: one JSONL file per session under `<dataDir>/sessions/`,
// line 1 = stored header, every following line one event row (see
// `abi/host_wasm.mbt`). An empty `read` means "no such session".

import fs from 'node:fs'
import path from 'node:path'

export interface SessionFileStore {
  sessionsDir: string
  fileFor(id: string): string
  read(id: string): string
  write(id: string, content: string): void
  append(id: string, content: string): void
  list(): string[]
  remove(id: string): void
}

export function sessionFileStore(dataDir: string): SessionFileStore {
  const sessionsDir = path.join(dataDir, 'sessions')
  fs.mkdirSync(sessionsDir, { recursive: true })
  const fileFor = (id: string) => path.join(sessionsDir, `${id}.jsonl`)
  return {
    sessionsDir,
    fileFor,
    read(id: string): string {
      try {
        return fs.readFileSync(fileFor(id), 'utf8')
      } catch {
        return ''
      }
    },
    write(id: string, content: string): void {
      fs.writeFileSync(fileFor(id), content, { mode: 0o600 })
    },
    append(id: string, content: string): void {
      fs.appendFileSync(fileFor(id), content, { mode: 0o600 })
    },
    list(): string[] {
      if (!fs.existsSync(sessionsDir)) return []
      return fs
        .readdirSync(sessionsDir)
        .filter((name) => name.endsWith('.jsonl'))
        .map((name) => name.slice(0, -'.jsonl'.length))
    },
    remove(id: string): void {
      fs.rmSync(fileFor(id), { force: true })
    },
  }
}

/** Wall-clock milliseconds for the `now_ms` seam (BigInt across the i64 boundary). */
export function nowMs(): bigint {
  return BigInt(Date.now())
}

/**
 * Sleep inside a worker thread without touching the event loop: the thread is
 * parked inside a synchronous wasm import here, so blocking is exactly right.
 */
export function workerSleep(ms: number): void {
  if (ms > 0) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms)
}

/**
 * Read a pipe fd to EOF with synchronous reads. The worker thread is parked
 * inside the wasm llm_request import here, so blocking is exactly right —
 * there is nothing else this thread could do. The pipe fd may be
 * non-blocking on some platforms, where an empty read surfaces as EAGAIN;
 * back off briefly instead of spinning.
 */
export function drainFd(fd: number, onChunk: (chunk: Uint8Array) => void, sleep = workerSleep): void {
  const buffer = Buffer.allocUnsafe(256 * 1024)
  for (;;) {
    let read: number
    try {
      read = fs.readSync(fd, buffer, 0, buffer.length, null)
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === 'EAGAIN') {
        sleep(2)
        continue
      }
      throw error
    }
    if (read === 0) return
    onChunk(buffer.subarray(0, read))
  }
}

/** Parse one NDJSON record; non-objects become null. */
export function parseRecord(line: string): Record<string, unknown> | null {
  try {
    const parsed: unknown = JSON.parse(line)
    return parsed && typeof parsed === 'object' ? (parsed as Record<string, unknown>) : null
  } catch {
    return null
  }
}
