// HarnessStream — websocket stream client for the harness service
// (sdk/CONTRACT.md §3). Works on Node ≥22 (native WebSocket) and browsers.

import { HarnessError } from './errors.ts'
import type { HarnessFrame } from './types.ts'

type Waiter = {
  predicate: (frame: HarnessFrame) => boolean
  resolve: (frame: HarnessFrame) => void
  reject: (error: HarnessError) => void
  timer: ReturnType<typeof setTimeout>
  fromIndex: number
}

export class HarnessStream {
  readonly url: string
  readonly #ws: WebSocket
  readonly #frames: HarnessFrame[] = []
  readonly #subscribers = new Set<(frame: HarnessFrame) => void>()
  readonly #waiters = new Set<Waiter>()
  #closed = false

  private constructor(url: string, ws: WebSocket) {
    this.url = url
    this.#ws = ws
  }

  /// Frames received so far (live array — re-read after awaits).
  get frames(): readonly HarnessFrame[] {
    return this.#frames
  }

  get isOpen(): boolean {
    return !this.#closed && this.#ws.readyState === this.#ws.OPEN
  }

  static connect(url: string, timeoutMs = 10_000): Promise<HarnessStream> {
    return new Promise((resolve, reject) => {
      let ws: WebSocket
      try {
        ws = new WebSocket(url)
      } catch (error) {
        reject(new HarnessError(`websocket url invalid: ${String(error)}`))
        return
      }
      const timer = setTimeout(() => {
        try { ws.close() } catch { /* already dead */ }
        reject(new HarnessError('websocket connect timeout'))
      }, timeoutMs)
      const stream = new HarnessStream(url, ws)
      ws.addEventListener('open', () => {
        clearTimeout(timer)
        resolve(stream)
      })
      ws.addEventListener('error', () => {
        clearTimeout(timer)
        reject(new HarnessError('websocket connect failed'))
      })
      ws.addEventListener('message', (event) => stream.#onMessage(event.data))
      ws.addEventListener('close', () => {
        stream.#closed = true
        for (const waiter of [...stream.#waiters]) {
          clearTimeout(waiter.timer)
          waiter.reject(new HarnessError('websocket closed'))
        }
        stream.#waiters.clear()
      })
    })
  }

  #onMessage(data: unknown): void {
    let text: string
    if (typeof data === 'string') text = data
    else if (data instanceof ArrayBuffer) text = new TextDecoder().decode(data)
    else if (ArrayBuffer.isView(data)) text = new TextDecoder().decode(data as Uint8Array)
    else return // Blob or unsupported binary — the service only sends text frames
    let frame: HarnessFrame
    try {
      frame = JSON.parse(text) as HarnessFrame
    } catch {
      return // ignore malformed frames, mirroring the host
    }
    this.#frames.push(frame)
    for (const subscriber of [...this.#subscribers]) subscriber(frame)
    for (const waiter of [...this.#waiters]) {
      if (waiter.predicate(frame)) {
        clearTimeout(waiter.timer)
        this.#waiters.delete(waiter)
        waiter.resolve(frame)
      }
    }
  }

  /// Subscribe to every frame (buffered history is NOT replayed); returns an
  /// unsubscribe function.
  onFrame(subscriber: (frame: HarnessFrame) => void): () => void {
    this.#subscribers.add(subscriber)
    return () => this.#subscribers.delete(subscriber)
  }

  /// Resolve with the first frame (from `fromIndex`, default 0) matching the
  /// predicate, scanning buffered frames first, or reject on timeout.
  waitFor(
    predicate: (frame: HarnessFrame) => boolean,
    timeoutMs = 10_000,
    fromIndex = 0,
  ): Promise<HarnessFrame> {
    for (let i = fromIndex; i < this.#frames.length; i += 1) {
      if (predicate(this.#frames[i])) return Promise.resolve(this.#frames[i])
    }
    return new Promise((resolve, reject) => {
      const waiter: Waiter = {
        predicate,
        resolve,
        reject,
        fromIndex,
        timer: setTimeout(() => {
          this.#waiters.delete(waiter)
          reject(new HarnessError(`waitFor timeout after ${timeoutMs}ms`))
        }, timeoutMs),
      }
      this.#waiters.add(waiter)
    })
  }

  /// Send `{"type":"ping"}` and resolve on the next pong.
  async ping(timeoutMs = 10_000): Promise<void> {
    const fromIndex = this.#frames.length
    this.#ws.send(JSON.stringify({ type: 'ping' }))
    await this.waitFor((frame) => frame.type === 'pong', timeoutMs, fromIndex)
  }

  close(): void {
    this.#closed = true
    try {
      this.#ws.close()
    } catch {
      // already dead
    }
  }
}
