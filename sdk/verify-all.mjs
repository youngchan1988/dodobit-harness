// Cross-language adapter verification (T6): boots ONE harness host with the
// mock LLM on a scratch port/data-dir, then runs all four language conformance
// runners against it sequentially and reports a summary. Any non-zero runner
// exit fails the whole verification.
//
// Usage: node sdk/verify-all.mjs [--only ts,go,rust,dart] [--skip-build]

import { spawn, spawnSync } from 'node:child_process'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import process from 'node:process'
import { fileURLToPath } from 'node:url'

const sdkDir = path.dirname(fileURLToPath(import.meta.url))
const serviceHost = '/Users/yanyangzhan/Projects/dodobit-desktop/service/host.mjs'

const argv = process.argv.slice(2)
const onlyArg = argv.includes('--only') ? argv[argv.indexOf('--only') + 1]?.split(',') : null
const skipBuild = argv.includes('--skip-build')

const moonbitGlue = path.join(sdkDir, 'moonbit', 'glue.cjs')
const moonbitEnv = { NODE_OPTIONS: `--require ${moonbitGlue}` }

const runners = [
  {
    id: 'typescript',
    cwd: path.join(sdkDir, 'typescript'),
    cmd: [process.execPath, 'conformance.ts'],
    build: null,
  },
  {
    id: 'go',
    cwd: path.join(sdkDir, 'go'),
    cmd: ['go', 'run', './cmd/conformance'],
    build: skipBuild ? null : ['go', 'build', './...'],
  },
  {
    id: 'rust',
    cwd: path.join(sdkDir, 'rust'),
    cmd: ['cargo', 'run', '--example', 'conformance'],
    build: skipBuild ? null : ['cargo', 'build', '--examples'],
  },
  {
    id: 'dart',
    cwd: path.join(sdkDir, 'dart'),
    cmd: ['dart', 'run', 'example/conformance.dart'],
    build: skipBuild ? null : ['dart', 'pub', 'get'],
  },
  {
    id: 'python',
    cwd: path.join(sdkDir, 'python'),
    cmd: ['python3', 'conformance.py'],
    build: null,
  },
  {
    id: 'moonbit',
    cwd: path.join(sdkDir, 'moonbit'),
    cmd: ['moon', 'run', '--target', 'js', 'conformance'],
    env: moonbitEnv,
    build: skipBuild ? null : { cmd: ['moon', 'build', '--target', 'js'], env: moonbitEnv },
  },
].filter((runner) => !onlyArg || onlyArg.includes(runner.id))

function assert(condition, message) {
  if (condition) console.log(`ok: ${message}`)
  else throw new Error(message)
}

// --- boot the host -----------------------------------------------------------

if (!fs.existsSync(serviceHost)) throw new Error(`harness service not found: ${serviceHost}`)
const port = 30000 + Math.floor(Math.random() * 20000)
const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dodobit-verify-'))
const host = spawn(process.execPath, [
  serviceHost,
  '--port', String(port),
  '--data-dir', dataDir,
  '--llm', 'mock',
], {
  stdio: ['ignore', 'pipe', 'pipe'],
  env: {
    ...process.env,
    DODOBIT_MOCK_DELAY_MS: '200',
    DODOBIT_COMPACTION_THRESHOLD: '3000',
    DODOBIT_LLM_RETRY_BASE_MS: '10',
  },
})
let hostStdout = ''
host.stdout.on('data', (chunk) => { hostStdout += String(chunk) })
host.stderr.on('data', (chunk) => process.stderr.write(`[svc:err] ${String(chunk)}`))

async function waitReady(timeoutMs = 30_000) {
  const start = Date.now()
  while (Date.now() - start < timeoutMs) {
    if (hostStdout.includes('harness worker ready')) return
    await new Promise((resolve) => setTimeout(resolve, 100))
  }
  throw new Error('service did not become ready')
}

function shutdown() {
  try { host.kill('SIGTERM') } catch { /* already gone */ }
  setTimeout(() => process.exit(0), 1200).unref()
}
process.on('SIGINT', () => { shutdown(); process.exit(130) })
process.on('SIGTERM', shutdown)

// --- run the conformance suites ----------------------------------------------

function runStep(cmd, cwd, env, timeoutMs) {
  return new Promise((resolve) => {
    const child = spawn(cmd[0], cmd.slice(1), {
      cwd,
      env: { ...process.env, ...env },
      stdio: ['ignore', 'pipe', 'pipe'],
    })
    let output = ''
    child.stdout.on('data', (chunk) => { output += String(chunk) })
    child.stderr.on('data', (chunk) => { output += String(chunk) })
    const timer = setTimeout(() => {
      try { child.kill('SIGKILL') } catch { /* already gone */ }
      resolve({ code: 124, output: `${output}\n[timed out after ${timeoutMs}ms]` })
    }, timeoutMs)
    child.on('error', (error) => {
      clearTimeout(timer)
      resolve({ code: 127, output: `${output}\n[spawn failed: ${String(error)}]` })
    })
    child.on('close', (code) => {
      clearTimeout(timer)
      resolve({ code: code ?? 1, output })
    })
  })
}

let exitCode = 0
try {
  await waitReady()
  assert(hostStdout.includes('HOST_READY'), 'harness host booted with the mock LLM')
  const serviceUrl = `http://127.0.0.1:${port}`
  console.log(`service ready at ${serviceUrl}\n`)

  const results = []
  for (const runner of runners) {
    console.log(`=== ${runner.id} conformance ===`)
    if (runner.build) {
      const buildCmd = Array.isArray(runner.build) ? runner.build : runner.build.cmd
      const buildEnv = Array.isArray(runner.build) ? {} : runner.build.env
      const build = await runStep(buildCmd, runner.cwd, buildEnv ?? {}, 600_000)
      if (build.code !== 0) {
        console.error(`build failed (${build.code}):\n${build.output.slice(-2000)}`)
        results.push({ id: runner.id, ok: false, passed: 0, output: build.output })
        exitCode = 1
        continue
      }
    }
    const run = await runStep(runner.cmd, runner.cwd, { HARNESS_SERVICE_URL: serviceUrl, ...(runner.env ?? {}) }, 300_000)
    const okCount = (run.output.match(/^ok: /gm) ?? []).length
    const pass = run.code === 0 && /conformance: all checks passed/.test(run.output)
    console.log(run.output.trim().split('\n').slice(-12).join('\n'))
    console.log(`→ ${runner.id}: ${pass ? 'PASS' : 'FAIL'} (exit ${run.code}, ${okCount} checks)\n`)
    results.push({ id: runner.id, ok: pass, passed: okCount, output: run.output })
    if (!pass) exitCode = 1
  }

  console.log('=== verification summary ===')
  for (const result of results) {
    console.log(`${result.ok ? '✓' : '✗'} ${result.id.padEnd(12)} ${result.ok ? `${result.passed} checks passed` : 'FAILED'}`)
  }
  const failed = results.filter((result) => !result.ok)
  if (failed.length > 0) {
    for (const result of failed) {
      const failLines = result.output.split('\n').filter((line) => line.startsWith('FAIL') || /\bconformance failure/.test(line))
      if (failLines.length > 0) {
        console.error(`\n${result.id} failures:`)
        console.error(failLines.slice(0, 20).join('\n'))
      }
    }
  }
  console.log(exitCode === 0 ? '\nall language adapters verified' : '\nverification FAILED')
} catch (error) {
  console.error(`verify-all: ${String(error?.message ?? error)}`)
  exitCode = 1
} finally {
  shutdown()
}
process.exit(exitCode)
