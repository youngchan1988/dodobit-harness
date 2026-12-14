// Cross-language verification: boots ONE harness host with the mock LLM on a
// scratch port/data-dir, then runs the language adapter conformance runners
// against it. Embedder runners (`*-backend`) load the wasm core in-process and
// need no service. Any non-zero runner exit fails the whole verification.
//
// Usage: node sdk/verify-all.mjs [--only ts,go,rust,dart,...] [--skip-build]

import { spawn } from 'node:child_process'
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
const goProxy = { GOPROXY: 'https://goproxy.cn,direct' }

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
    env: goProxy,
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
  // In-process wasm embedders: no service URL, each runs its own scenario.
  {
    id: 'rust-backend',
    group: 'embedder',
    cwd: path.join(sdkDir, 'rust-backend'),
    cmd: ['cargo', 'run', '--example', 'conformance'],
    build: skipBuild ? null : ['cargo', 'build', '--examples'],
  },
  {
    id: 'go-backend',
    group: 'embedder',
    cwd: path.join(sdkDir, 'go-backend'),
    cmd: ['go', 'run', './cmd/conformance'],
    build: skipBuild ? null : ['go', 'build', './...'],
    env: goProxy,
  },
  {
    id: 'dart-backend',
    group: 'embedder',
    cwd: path.join(sdkDir, 'dart-backend'),
    cmd: ['dart', 'run', 'example/conformance.dart'],
    build: skipBuild ? null : ['dart', 'pub', 'get'],
  },
  {
    id: 'typescript-backend',
    group: 'embedder',
    cwd: path.join(sdkDir, 'typescript-backend'),
    cmd: ['npm', 'test'],
    build: null,
  },
  {
    id: 'typescript-backend-conformance',
    group: 'embedder',
    cwd: path.join(sdkDir, 'typescript-backend'),
    cmd: ['npm', 'run', 'conformance'],
    build: null,
  },
].filter((runner) => !onlyArg || onlyArg.includes(runner.id))

function assert(condition, message) {
  if (condition) console.log(`ok: ${message}`)
  else throw new Error(message)
}

const needsService = runners.some((runner) => runner.group !== 'embedder')

// --- boot the host (only for the HTTP adapters) ------------------------------

let host = null
let hostStdout = ''
let serviceUrl = ''

if (needsService) {
  if (!fs.existsSync(serviceHost)) throw new Error(`harness service not found: ${serviceHost}`)
  const port = 30000 + Math.floor(Math.random() * 20000)
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dodobit-verify-'))
  host = spawn(process.execPath, [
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
  host.stdout.on('data', (chunk) => { hostStdout += String(chunk) })
  host.stderr.on('data', (chunk) => process.stderr.write(`[svc:err] ${String(chunk)}`))
  serviceUrl = `http://127.0.0.1:${port}`
}

async function waitReady(timeoutMs = 30_000) {
  const start = Date.now()
  while (Date.now() - start < timeoutMs) {
    if (hostStdout.includes('harness worker ready')) return
    await new Promise((resolve) => setTimeout(resolve, 100))
  }
  throw new Error('service did not become ready')
}

function shutdown() {
  if (!host) return
  try { host.kill('SIGTERM') } catch { /* already gone */ }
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

// Adapters print `ok:` lines and a final `conformance: all checks passed`;
// embedders print `[conformance] N checks, M failures`. The npm-based
// TypeScript backend runners report through the test runner's own summary.
function verdict(runner, run) {
  if (runner.group === 'embedder') {
    const match = run.output.match(/\[conformance\] (\d+) checks, (\d+) failures/)
    if (match) return { pass: run.code === 0 && match[2] === '0', checks: Number(match[1]) }
    return { pass: run.code === 0, checks: 0 }
  }
  const checks = (run.output.match(/^ok: /gm) ?? []).length
  return { pass: run.code === 0 && /conformance: all checks passed/.test(run.output), checks }
}

let exitCode = 0
try {
  if (needsService) {
    await waitReady()
    assert(hostStdout.includes('HOST_READY'), 'harness host booted with the mock LLM')
    console.log(`service ready at ${serviceUrl}\n`)
  }

  const results = []
  for (const runner of runners) {
    console.log(`=== ${runner.id} ===`)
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
    const env = { ...(serviceUrl ? { HARNESS_SERVICE_URL: serviceUrl } : {}), ...(runner.env ?? {}) }
    const run = await runStep(runner.cmd, runner.cwd, env, 600_000)
    const { pass, checks } = verdict(runner, run)
    console.log(run.output.trim().split('\n').slice(-12).join('\n'))
    console.log(`→ ${runner.id}: ${pass ? 'PASS' : 'FAIL'} (exit ${run.code}, ${checks} checks)\n`)
    results.push({ id: runner.id, ok: pass, passed: checks, output: run.output })
    if (!pass) exitCode = 1
  }

  console.log('=== verification summary ===')
  for (const result of results) {
    console.log(`${result.ok ? '✓' : '✗'} ${result.id.padEnd(32)} ${result.ok ? `${result.passed} checks passed` : 'FAILED'}`)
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
  console.log(exitCode === 0 ? '\nall language adapters and embedders verified' : '\nverification FAILED')
} catch (error) {
  console.error(`verify-all: ${String(error?.message ?? error)}`)
  exitCode = 1
} finally {
  shutdown()
}
process.exit(exitCode)
