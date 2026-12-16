// Build the dodobit-harness wasm module for this package.
//
// Pipeline (mirrors the desktop host's build-harness.mjs):
//   1. `moon clean` + `moon build abi --target wasm-gc` in the harness repo —
//      compiles the abi package plus its whole dependency closure to .core.
//   2. `moonc link-core` with the abi package as the export surface
//      (`-main` + `-exported_functions`) and `-use-js-builtin-string` so
//      MoonBit `String` crosses the boundary as a native JS string.
//   3. The same pipeline for the vendored stringfix helper module (compiled
//      WITHOUT the js-string builtins flag, so its `String` is the raw
//      `(array (mut i16))` the main module hands to `fromCharCodeArray`).
//
// `moon clean` clears the repo's shared build cache (native artifacts
// included) — rebuild whatever you need afterwards.

import { execFileSync } from 'node:child_process'
import fs from 'node:fs'
import path from 'node:path'
import os from 'node:os'
import { fileURLToPath } from 'node:url'

const packageRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..')
const harnessDir = process.env.DODOBIT_HARNESS_DIR ?? path.resolve(packageRoot, '..', '..')
const outDir = path.join(packageRoot, 'vendor')
const outFile = path.join(outDir, 'harness.wasm')
const stringFixDir = path.join(packageRoot, 'stringfix')
const stringFixOut = path.join(outDir, 'stringfix.wasm')

const ABI_PACKAGE = 'username/dodobit-harness/abi'
const EXPORTS = [
  'abi_init',
  'abi_create_session',
  'abi_send_message',
  'abi_list_sessions',
  'abi_get_session',
  'abi_rename_session',
  'abi_delete_session',
  'abi_set_llm_config',
  'abi_set_approval_policy',
  'abi_compact_session',
  'abi_send_message_parts',
  'abi_ptc_dispatch',
  'abi_set_tool_mode',
  'abi_status',
  // Skill catalog for the composer `/` directory (user-invocable entries).
  'abi_list_skills',
  // Session fork: copy an inclusive log prefix into a new session.
  'abi_fork_session',
  // Live stream feed: the worker calls this from inside the llm_request
  // import so streaming deltas reach the embedder while the response arrives.
  'abi_llm_stream_feed',
].join(',')

function run(cmd, args, cwd) {
  console.log(`[build-wasm] ${cmd} ${args.join(' ')} (cwd=${cwd})`)
  execFileSync(cmd, args, { cwd, stdio: 'inherit' })
}

function collectCoreFiles(buildDir) {
  const cores = []
  const walk = (dir) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))) {
      const full = path.join(dir, entry.name)
      if (entry.isDirectory()) walk(full)
      else if (entry.name.endsWith('.core')) cores.push(full)
    }
  }
  walk(buildDir)
  return cores
}

fs.mkdirSync(outDir, { recursive: true })
run('moon', ['clean'], harnessDir)
run('moon', ['build', 'abi', '--target', 'wasm-gc'], harnessDir)

const buildDir = path.join(harnessDir, '_build/wasm-gc/debug/build')
const cores = collectCoreFiles(buildDir)
if (cores.length === 0) throw new Error('no .core files produced by moon build')

const moonHome = process.env.MOON_HOME ?? path.join(os.homedir(), '.moon')
const coreBundle = path.join(moonHome, 'lib/core/_build/wasm-gc/release/bundle')
// Current moon ships the core bundle as per-package .core files (no monolithic
// core.core); the linker only pulls referenced definitions, so passing the
// whole bundle keeps this script independent of the harness dependency set.
const coreCores = collectCoreFiles(coreBundle)
if (coreCores.length === 0) {
  throw new Error(`core bundle empty: run \`moon bundle --target wasm-gc --release\` in ${moonHome}/lib/core`)
}

const mooncArgs = [
  'link-core',
  ...coreCores,
  ...cores,
  '-main', ABI_PACKAGE,
  '-exported_functions', EXPORTS,
  '-pkg-config-path', path.join(harnessDir, 'abi/moon.pkg'),
  '-pkg-sources', `${ABI_PACKAGE}:${path.join(harnessDir, 'abi')}`,
  '-pkg-sources', `moonbitlang/core:${path.join(moonHome, 'lib/core')}`,
  '-target', 'wasm-gc',
  '-use-js-builtin-string',
  '-no-dts',
  '-o', outFile,
]
run('moonc', mooncArgs, harnessDir)

const size = fs.statSync(outFile).size
console.log(`[build-wasm] wrote ${outFile} (${(size / 1024).toFixed(1)} KiB, ${cores.length} cores)`)

// The stringfix helper: a MoonBit module compiled WITHOUT the
// js-string-builtins flag, so its `String` is the raw `(array (mut i16))` the
// main module hands to the `fromCharCodeArray` import. Structural GC typing
// makes the two representations compatible.
run('moon', ['build', 'stringfix', '--target', 'wasm-gc'], stringFixDir)
const stringFixCores = collectCoreFiles(path.join(stringFixDir, '_build/wasm-gc/debug/build'))
run('moonc', [
  'link-core',
  ...coreCores,
  ...stringFixCores,
  '-main', 'dodobit/harness-stringfix/stringfix',
  '-exported_functions', 'char_len,char_unit',
  '-pkg-config-path', path.join(stringFixDir, 'stringfix/moon.pkg'),
  '-pkg-sources', `dodobit/harness-stringfix/stringfix:${path.join(stringFixDir, 'stringfix')}`,
  '-pkg-sources', `moonbitlang/core:${path.join(moonHome, 'lib/core')}`,
  '-target', 'wasm-gc',
  '-no-dts',
  '-o', stringFixOut,
], stringFixDir)
console.log(`[build-wasm] wrote ${stringFixOut} (${(fs.statSync(stringFixOut).size / 1024).toFixed(1)} KiB)`)
