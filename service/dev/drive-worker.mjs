#!/usr/bin/env node
// Dev driver for the native worker binary: a fake seam host + control channel
// that walks the worker through boot → create session → turn → list sessions.
// Stand-in for the real host (service/cmd) during development; not part of
// the shipped service.
//
// Usage: node service/dev/drive-worker.mjs <path-to-worker-binary>

import { spawn } from 'node:child_process'
import net from 'node:net'

const workerPath = process.argv[2]
if (!workerPath) {
  console.error('usage: node drive-worker.mjs <worker-binary>')
  process.exit(1)
}

const server = net.createServer((socket) => {
  let pending = ''
  socket.on('data', (chunk) => {
    pending += chunk.toString('utf8')
    let index
    while ((index = pending.indexOf('\n')) >= 0) {
      const line = pending.slice(0, index)
      pending = pending.slice(index + 1)
      if (line.trim() === '') continue
      handleSeam(socket, JSON.parse(line))
    }
  })
})

let seamSocket = null
function handleSeam(socket, request) {
  console.log('[seam →]', JSON.stringify(request).slice(0, 160))
  const reply = (extra) => socket.write(JSON.stringify({ id: request.id, ...extra }) + '\n')
  if (request.kind === 'fs') {
    if (request.op === 'list') reply({ ok: true, raw: '[]' })
    else if (request.op === 'read') reply({ ok: false, raw: '', error: 'no such session' })
    else reply({ ok: true, raw: '' })
  } else if (request.kind === 'exec') {
    reply({ ok: true, raw: '{"ok":true,"data":{}}' })
  } else if (request.kind === 'llm') {
    // Echo the last user message like the JS mock; stream chunks then finish.
    let text = 'echo'
    try {
      const req = JSON.parse(request.request)
      const user = [...req.messages].reverse().find((m) => m.role === 'user')
      if (user) {
        text = 'echo: ' + JSON.stringify(user.content)
      }
    } catch {}
    const records = [
      { t: 'start', i: 0, b: 'text' },
      { t: 'text', i: 0, d: text },
      { t: 'end', i: 0, block: { type: 'text', text } },
      { t: 'usage', i: 0, in: 3, out: 5 },
      { t: 'finish', i: 0, r: 'stop' },
    ]
    for (const record of records) {
      socket.write(JSON.stringify({ id: request.id, chunk: JSON.stringify(record) }) + '\n')
    }
    reply({ ok: true, raw: JSON.stringify(records) })
  } else if (request.kind === 'decision') {
    reply({ ok: true, raw: '{"action":"cancel"}' })
  }
}

server.listen(0, '127.0.0.1', () => {
  const port = server.address().port
  console.log('[driver] seam server on', port)
  const child = spawn(workerPath, [], {
    env: { ...process.env, DODOBIT_SEAM_PORT: String(port) },
    stdio: ['pipe', 'pipe', 'pipe'],
  })
  seamSocket = child
  let pending = ''
  child.stdout.setEncoding('utf8')
  child.stdout.on('data', (chunk) => {
    pending += chunk
    let index
    while ((index = pending.indexOf('\n')) >= 0) {
      const line = pending.slice(0, index)
      pending = pending.slice(index + 1)
      if (line.trim() === '') continue
      const frame = JSON.parse(line)
      console.log('[worker →]', JSON.stringify(frame).slice(0, 200))
      void handleWorkerFrame(child, frame)
    }
  })
  child.stderr.on('data', (chunk) => console.log('[worker!]', chunk.toString()))
  child.on('exit', (code) => {
    console.log('[driver] worker exited', code)
    process.exit(0)
  })
})

let sessionId = null
async function handleWorkerFrame(child, frame) {
  const send = (obj) => child.stdin.write(JSON.stringify(obj) + '\n')
  if (frame.type === 'ready') {
    console.log('[driver] worker ready; creating session')
    send({ type: 'call', id: 'c1', fn: 'abi_create_session', args: [''] })
  } else if (frame.type === 'result' && frame.id === 'c1') {
    sessionId = frame.data.data.sessionId
    console.log('[driver] session created:', sessionId)
    send({
      type: 'call',
      id: 'c2',
      fn: 'abi_send_message',
      args: [sessionId, 'Hello driver'],
    })
  } else if (frame.type === 'result' && frame.id === 'c2') {
    console.log('[driver] turn done:', JSON.stringify(frame.data).slice(0, 160))
    send({ type: 'call', id: 'c3', fn: 'abi_list_sessions', args: [''] })
  } else if (frame.type === 'result' && frame.id === 'c3') {
    console.log('[driver] sessions:', JSON.stringify(frame.data).slice(0, 200))
    child.kill('SIGTERM')
  }
}
