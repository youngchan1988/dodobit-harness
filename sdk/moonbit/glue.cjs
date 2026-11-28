// Node preload glue for the MoonBit adapter (js target): provides the
// synchronous transport surface MoonBit's extern "js" bindings call.
//
// CRITICAL DESIGN CONSTRAINT: MoonBit's control flow is fully synchronous —
// once its main() starts, the host event loop never gets a turn (the adapter
// parks in Atomics.wait). Every Worker therefore MUST be spawned at glue load
// time (while the Node bootstrap is still pumping the loop); afterwards we
// only exchange messages with already-running workers and SAB mailboxes.
// This mirrors the harness-worker/host SAB architecture.
//
//   globalThis.__mbHttpRequest(method, url, bodyBase64) -> JSON string
//     {status, base64} on an HTTP response, {status: 0, error} on transport
//     failure. (Worker owns the fetch; caller parks in Atomics.wait.)
//
//   globalThis.__mbWsConnect(url) -> 1|0        (tells the WS worker to open)
//   globalThis.__mbWsSend(text)
//   globalThis.__mbWsDrain() -> JSON array of frame strings since last drain
//   globalThis.__mbWsWait(expected, ms) -> 1|0  (parks until writeCount moves)
//   globalThis.__mbWsWriteCount() -> Int
//   globalThis.__mbWsClose()
//
//   globalThis.__mbTurnStart(id, base, sessionId, textBase64)
//   globalThis.__mbTurnReady(id) -> 1|0
//   globalThis.__mbTurnWait(ms) -> 1|0          (parks until a result lands)
//   globalThis.__mbTurnResult(id) -> JSON string {status, base64|error}
//
// Activate with: NODE_OPTIONS="--require /abs/path/glue.cjs"
'use strict'
const { Worker, isMainThread } = require('node:worker_threads')
if (!isMainThread) {
  // This file is preloaded into every spawned worker via NODE_OPTIONS —
  // workers must not spawn the transport machinery again.
} else {

// Shared arena: [16 .. 16+1MB) HTTP replies, [16+1MB .. +256KB) turn results.
const HTTP_CAP = 1024 * 1024
const TURN_CAP = 256 * 1024
const SAB = new SharedArrayBuffer(16 + HTTP_CAP + TURN_CAP)
const i32 = new Int32Array(SAB)
const bytes = new Uint8Array(SAB, 16)
const TURN_DATA_OFF = 16 + HTTP_CAP
// Turn header slots: [28] ready flag, [29] turn id, [30] result length.
const TURN_READY = 28
const TURN_ID = 29
const TURN_LEN = 30
let callSeq = 0

const workerSrc = `
const { parentPort, workerData } = require('node:worker_threads')
parentPort.on('message', ({ id, method, url, bodyBase64 }) => {
  const respond = (payload) => {
    new Uint8Array(workerData.sab, 16, workerData.cap).set(payload)
    Atomics.store(workerData.i32, 2, payload.length)
    Atomics.store(workerData.i32, 1, id)
    Atomics.store(workerData.i32, 0, 1)
    Atomics.notify(workerData.i32, 0)
  }
  fetch(url, {
    method,
    body: bodyBase64 === '' ? undefined : Buffer.from(bodyBase64, 'base64'),
    headers: bodyBase64 === '' ? {} : { 'content-type': 'application/json' },
  })
    .then(async (res) => {
      const buf = Buffer.from(await res.arrayBuffer())
      if (buf.length + 128 > workerData.cap) throw new Error('response too large for the MoonBit transport bridge')
      respond(Buffer.from(JSON.stringify({ status: res.status, base64: buf.toString('base64') })))
    })
    .catch((err) => {
      respond(Buffer.from(JSON.stringify({ status: 0, error: String(err) })))
    })
})
`
const worker = new Worker(workerSrc, { eval: true, workerData: { sab: SAB, i32, cap: HTTP_CAP } })
worker.on('error', (error) => console.error('[mb-glue] http worker error:', error))
worker.unref()

globalThis.__mbHttpRequest = (method, url, bodyBase64) => {
  const id = ++callSeq
  worker.postMessage({ id, method, url, bodyBase64: bodyBase64 === undefined ? '' : bodyBase64 })
  for (;;) {
    Atomics.wait(i32, 0, 0)
    if (Atomics.load(i32, 1) === id) break
    Atomics.store(i32, 0, 0)
  }
  const payload = Buffer.from(bytes.buffer, 16, Atomics.load(i32, 2)).toString('utf8')
  Atomics.store(i32, 0, 0)
  return payload
}

// --- websocket worker (SAB ring buffer) -----------------------------------------

const WS_HEADER = 96
const WS_NSLOTS = 64
const WS_SLOT = 128 * 1024
const WS_I32 = new Int32Array(new SharedArrayBuffer(WS_HEADER + WS_NSLOTS * WS_SLOT))
// header: [20] writeCount, [21] readCount, [22] flags (1 = frame too large)

const wsWorkerSrc = `
const { parentPort, workerData } = require('node:worker_threads')
let ws = null
const enc = new TextEncoder()
function attach(socket) {
  ws = socket
  ws.addEventListener('message', (event) => {
    const text = typeof event.data === 'string' ? event.data : String(event.data)
    const count = Atomics.load(workerData.i32, 20)
    const slot = count % workerData.nslots
    const base = workerData.header + slot * workerData.slot
    const payload = enc.encode(text)
    if (payload.length + 4 > workerData.slot) {
      Atomics.store(workerData.i32, 22, 1)
      return
    }
    new Uint8Array(workerData.sab, base + 4, payload.length).set(payload)
    Atomics.store(new Int32Array(workerData.sab, base, 1), 0, payload.length)
    Atomics.store(workerData.i32, 20, count + 1)
    Atomics.notify(workerData.i32, 20)
  })
  ws.addEventListener('error', () => Atomics.store(workerData.i32, 22, 2))
}
parentPort.on('message', (cmd) => {
  if (cmd.kind === 'connect') attach(new WebSocket(cmd.url))
  else if (cmd.kind === 'send') ws.send(cmd.text)
  else if (cmd.kind === 'close') ws.close()
})
`
const wsWorker = new Worker(wsWorkerSrc, {
  eval: true,
  workerData: { sab: WS_I32.buffer, i32: WS_I32, header: WS_HEADER, nslots: WS_NSLOTS, slot: WS_SLOT },
})
wsWorker.on('error', (error) => console.error('[mb-glue] ws worker error:', error))
wsWorker.unref()

globalThis.__mbWsConnect = (url) => {
  wsWorker.postMessage({ kind: 'connect', url })
  return 1
}

globalThis.__mbWsSend = (text) => {
  wsWorker.postMessage({ kind: 'send', text })
}

globalThis.__mbWsDrain = () => {
  const write = Atomics.load(WS_I32, 20)
  let read = Atomics.load(WS_I32, 21)
  if (write - read > WS_NSLOTS) {
    Atomics.store(WS_I32, 22, 1)
    read = write - WS_NSLOTS
    Atomics.store(WS_I32, 21, read)
  }
  const frames = []
  const decoder = new TextDecoder()
  while (read < write) {
    const base = WS_HEADER + (read % WS_NSLOTS) * WS_SLOT
    const len = Atomics.load(WS_I32, base >> 2)
    frames.push(decoder.decode(new Uint8Array(WS_I32.buffer, base + 4, len)))
    read += 1
  }
  Atomics.store(WS_I32, 21, read)
  return JSON.stringify(frames)
}

// Park until the writeCount moves past `expected` or `ms` elapse.
globalThis.__mbWsWait = (expected, ms) => {
  const result = Atomics.wait(WS_I32, 20, expected, ms)
  return result === 'ok' ? 1 : 0
}

globalThis.__mbWsWriteCount = () => Atomics.load(WS_I32, 20)

globalThis.__mbWsWaitSlice = (ms) => {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms)
}

globalThis.__mbWsClose = () => {
  wsWorker.postMessage({ kind: 'close' })
}

// --- background turns ------------------------------------------------------------
// MoonBit has no async/await in this toolchain, so the conformance's floating
// sendMessage (start a turn, answer its decision mid-flight, then join) runs
// in the pre-booted turn worker; MoonBit polls the SAB result slot.

const turnWorkerSrc = `
const { parentPort, workerData } = require('node:worker_threads')
parentPort.on('message', ({ id, base, sessionId, textBase64 }) => {
  fetch(base + '/api/sessions/' + encodeURIComponent(sessionId) + '/messages', {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ text: Buffer.from(textBase64, 'base64').toString('utf8') }),
  })
    .then(async (res) => {
      const payload = Buffer.from(JSON.stringify({
        status: res.status,
        base64: Buffer.from(await res.arrayBuffer()).toString('base64'),
      }))
      if (payload.length > workerData.cap) throw new Error('turn result too large')
      new Uint8Array(workerData.sab, workerData.dataOff, payload.length).set(payload)
      Atomics.store(workerData.i32, 30, payload.length)
      Atomics.store(workerData.i32, 29, id)
      Atomics.store(workerData.i32, 28, 1)
      Atomics.notify(workerData.i32, 28)
    })
    .catch((err) => {
      const payload = Buffer.from(JSON.stringify({ status: 0, error: String(err) }))
      new Uint8Array(workerData.sab, workerData.dataOff, payload.length).set(payload)
      Atomics.store(workerData.i32, 30, payload.length)
      Atomics.store(workerData.i32, 29, id)
      Atomics.store(workerData.i32, 28, 1)
      Atomics.notify(workerData.i32, 28)
    })
})
`
const turnWorker = new Worker(turnWorkerSrc, {
  eval: true,
  workerData: { sab: SAB, i32, dataOff: TURN_DATA_OFF, cap: TURN_CAP },
})
turnWorker.on('error', (error) => console.error('[mb-glue] turn worker error:', error))
turnWorker.unref()

globalThis.__mbTurnStart = (id, base, sessionId, textBase64) => {
  Atomics.store(i32, TURN_READY, 0)
  turnWorker.postMessage({ id, base, sessionId, textBase64 })
  return id
}

globalThis.__mbTurnReady = (id) => {
  return Atomics.load(i32, TURN_READY) === 1 && Atomics.load(i32, TURN_ID) === id ? 1 : 0
}

globalThis.__mbTurnWait = (ms) => {
  const result = Atomics.wait(i32, TURN_READY, 0, ms)
  return result === 'ok' ? 1 : 0
}

globalThis.__mbTurnResult = (id) => {
  const len = Atomics.load(i32, TURN_LEN)
  const payload = Buffer.from(SAB, TURN_DATA_OFF, len).toString('utf8')
  return payload
}

}
