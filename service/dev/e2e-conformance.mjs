#!/usr/bin/env node
// E2E gate for the native service: boot the MoonBit-native host + worker on a
// scratch port/data-dir, then run the SDK conformance runners against it.
// Mirrors sdk/verify-all.mjs's flow but with the native service binary.
//
// Usage: node service/dev/e2e-conformance.mjs [--only ts,python,moonbit] [--skip-build]

import { spawn, spawnSync } from 'node:child_process'
import fs from 'node:fs'
import net from 'node:net'
import os from 'node:os'
import path from 'node:path'
import process from 'node:process'
import { fileURLToPath } from 'node:url'

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..')
const serviceBin = path.join(repoRoot, '_build/native/debug/build/cmd/service/service.exe')
const workerBin = path.join(repoRoot, '_build/native/debug/build/cmd/worker/worker.exe')

const argv = process.argv.slice(2)
const onlyArg = argv.includes('--only') ? argv[argv.indexOf('--only') + 1]?.split(',') : null
const skipBuild = argv.includes('--skip-build')

const moonbitGlue = path.join(repoRoot, 'sdk', 'moonbit', 'glue.cjs')
const moonbitEnv = { NODE_OPTIONS: `--require ${moonbitGlue}` }

const runners = [
  {
    id: 'typescript',
    cwd: path.join(repoRoot, 'sdk', 'typescript'),
    cmd: [process.execPath, 'conformance.ts'],
    build: null,
  },
  {
    id: 'python',
    cwd: path.join(repoRoot, 'sdk', 'python'),
    cmd: ['python3', 'conformance.py'],
    build: null,
  },
  {
    id: 'dart',
    cwd: path.join(repoRoot, 'sdk', 'dart'),
    cmd: ['dart', 'run', 'example/conformance.dart'],
    build: null,
  },
  {
    id: 'go',
    cwd: path.join(repoRoot, 'sdk', 'go'),
    cmd: ['go', 'run', './cmd/conformance'],
    build: null,
  },
  {
    id: 'rust',
    cwd: path.join(repoRoot, 'sdk', 'rust'),
    cmd: ['cargo', 'run', '--example', 'conformance'],
    build: null,
  },
  {
    id: 'moonbit',
    cwd: path.join(repoRoot, 'sdk', 'moonbit'),
    cmd: ['moon', 'run', '--target', 'js', 'conformance'],
    build: null,
    env: moonbitEnv,
  },
]

function freePort() {
  return new Promise((resolve) => {
    const server = net.createServer()
    server.listen(0, '127.0.0.1', () => {
      const port = server.address().port
      server.close(() => resolve(port))
    })
  })
}

async function main() {
  if (!skipBuild) {
    console.log('[e2e] building native service…')
    const build = spawnSync('moon', ['build', 'cmd/service', 'cmd/worker', '--target', 'native'], {
      cwd: repoRoot,
      stdio: 'inherit',
    })
    if (build.status !== 0) {
      console.error('[e2e] native build failed')
      process.exit(1)
    }
  }

  const selected = onlyArg ? runners.filter((r) => onlyArg.includes(r.id)) : runners
  const port = await freePort()
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dodobit-e2e-'))

  console.log(`[e2e] booting native service on :${port} (data ${dataDir})`)
  const service = spawn(serviceBin, [], {
    cwd: repoRoot,
    env: {
      ...process.env,
      DODOBIT_WORKER_PATH: workerBin,
      DODOBIT_SERVICE_PORT: String(port),
      DODOBIT_DATA_DIR: dataDir,
      DODOBIT_MOCK_DELAY_MS: '800',
    },
    stdio: ['ignore', 'pipe', 'pipe'],
  })
  let serviceLog = ''
  service.stdout.on('data', (d) => {
    serviceLog += d
  })
  service.stderr.on('data', (d) => {
    serviceLog += d
    if (String(d).includes('Panic') || String(d).includes('panic')) {
      console.error('[e2e][service]', String(d).slice(0, 2000))
    }
  })

  service.on('exit', (code, signal) => {
    console.error(`[e2e] service exited early code=${code} signal=${signal}\n${serviceLog}`)
    process.exit(1)
  })
  const ready = await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`service boot timeout\n${serviceLog}`)), 30000)
    const onChunk = (d) => {
      if (String(d).includes('HOST_READY')) {
        clearTimeout(timer)
        resolve(true)
      }
    }
    service.stdout.on('data', onChunk)
    service.stderr.on('data', onChunk)
  }).catch((error) => {
    console.error(error.message)
    process.exit(1)
  })
  if (!ready) process.exit(1)

  // Wait until /healthz answers (worker ready), like the JS flow.
  const deadline = Date.now() + 30000
  let healthy = false
  while (Date.now() < deadline) {
    try {
      const res = await fetch(`http://127.0.0.1:${port}/healthz`)
      if (res.ok) {
        healthy = true
        break
      }
    } catch {}
    await new Promise((r) => setTimeout(r, 200))
  }
  if (!healthy) {
    console.error('[e2e] service never became healthy\n' + serviceLog)
    service.kill('SIGKILL')
    process.exit(1)
  }

  const results = []
  for (const runner of selected) {
    if (runner.build) {
      console.log(`[e2e] building ${runner.id} conformance…`)
      const build = spawnSync(runner.build[0], runner.build.slice(1), {
        cwd: runner.cwd,
        stdio: 'inherit',
      })
      if (build.status !== 0) {
        results.push({ id: runner.id, status: 'build-failed' })
        continue
      }
    }
    console.log(`[e2e] running ${runner.id} conformance…`)
    const started = Date.now()
    const child = spawn(runner.cmd[0], runner.cmd.slice(1), {
      cwd: runner.cwd,
      env: {
        ...process.env,
        HARNESS_SERVICE_URL: `http://127.0.0.1:${port}`,
        ...(runner.env ?? {}),
      },
      stdio: 'inherit',
    })
    const code = await new Promise((resolve) => child.on('exit', resolve))
    results.push({ id: runner.id, code, ms: Date.now() - started })
    console.log(`[e2e] ${runner.id}: exit ${code} (${Math.round((Date.now() - started) / 1000)}s)`)
  }

  service.kill('SIGKILL')
  const failed = results.filter((r) => r.code !== 0)
  console.log('\n[e2e] summary:')
  for (const r of results) {
    console.log(`  ${r.id.padEnd(12)} exit=${r.code ?? 'build-failed'}`)
  }
  if (failed.length > 0) {
    process.exit(1)
  }
  process.exit(0)
}

main()
