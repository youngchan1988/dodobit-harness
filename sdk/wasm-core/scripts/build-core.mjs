// Build the harness wasm core used by the language backends.
//
// Variants (the Phase 0 feasibility gate picks one per language):
//   jsstring  wasm-gc + -use-js-builtin-string (the TypeScript backend's core:
//             MoonBit String crosses the boundary as a JS string)
//   plain     wasm-gc, no js-string builtins (MoonBit String stays the raw
//             `(array (mut i16))`; the host marshals i16 arrays)
//   wasm      non-GC `--target wasm` (linear-memory MoonBit strings; the most
//             portable option for runtimes without WasmGC)
//
// The canonical artifact is `vendor/harness.wasm`, sha256-pinned in
// `vendor/SHA256SUMS`. Experimental variants are written to `variants/` and
// only replace the canonical artifact once a spike adopts them.
//
// Usage: node scripts/build-core.mjs [--variant jsstring|plain|wasm] [--out path]
//
// `moon clean` clears the repository's shared build cache (native artifacts
// included) - rebuild whatever you need afterwards.

import { execFileSync } from 'node:child_process'
import fs from 'node:fs'
import path from 'node:path'
import os from 'node:os'
import { fileURLToPath } from 'node:url'

const coreRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..')
const harnessDir = process.env.DODOBIT_HARNESS_DIR ?? path.resolve(coreRoot, '..', '..')

const args = process.argv.slice(2)
const variant = args.includes('--variant') ? args[args.indexOf('--variant') + 1] : 'jsstring'
const outArg = args.includes('--out') ? args[args.indexOf('--out') + 1] : null
if (!['jsstring', 'plain', 'wasm'].includes(variant)) {
  throw new Error(`unknown variant ${variant} (expected jsstring | plain | wasm)`)
}
const outFile = outArg
  ? path.resolve(outArg)
  : variant === 'jsstring'
    ? path.join(coreRoot, 'vendor', 'harness.wasm')
    : path.join(coreRoot, 'variants', `harness.${variant}.wasm`)
fs.mkdirSync(path.dirname(outFile), { recursive: true })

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
  'abi_list_skills',
  'abi_fork_session',
  'abi_llm_stream_feed',
].join(',')

const extraExports =
  variant === 'wasm' ? ['abi_host_alloc_bytes', 'abi_host_bytes_to_string'] : []

const target = variant === 'wasm' ? 'wasm' : 'wasm-gc'

function run(cmd, cmdArgs, cwd) {
  console.log(`[build-core] ${cmd} ${cmdArgs.join(' ')} (cwd=${cwd})`)
  execFileSync(cmd, cmdArgs, { cwd, stdio: 'inherit' })
}

function collectCoreFiles(buildDir) {
  const cores = []
  const walk = (dir) => {
    if (!fs.existsSync(dir)) return
    for (const entry of fs.readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))) {
      const full = path.join(dir, entry.name)
      if (entry.isDirectory()) walk(full)
      else if (entry.name.endsWith('.core')) cores.push(full)
    }
  }
  walk(buildDir)
  return cores
}

run('moon', ['clean'], harnessDir)
run('moon', ['build', 'abi', '--target', target], harnessDir)

const cores = collectCoreFiles(path.join(harnessDir, `_build/${target}/debug/build`))
if (cores.length === 0) throw new Error('no .core files produced by moon build')

const moonHome = process.env.MOON_HOME ?? path.join(os.homedir(), '.moon')
const coreCores = collectCoreFiles(path.join(moonHome, 'lib', 'core', `_build/${target}/release/bundle`))
if (coreCores.length === 0) {
  throw new Error(
    `core bundle empty: run \`moon bundle --target ${target} --release\` in ${moonHome}/lib/core`,
  )
}

const mooncArgs = [
  'link-core',
  ...coreCores,
  ...cores,
  '-main', ABI_PACKAGE,
  '-exported_functions',
  extraExports.length > 0 ? `${EXPORTS},${extraExports.join(',')}` : EXPORTS,
  '-pkg-config-path', path.join(harnessDir, 'abi/moon.pkg'),
  '-pkg-sources', `${ABI_PACKAGE}:${path.join(harnessDir, 'abi')}`,
  '-pkg-sources', `moonbitlang/core:${path.join(moonHome, 'lib/core')}`,
  '-target', target,
  ...(variant === 'jsstring' ? ['-use-js-builtin-string'] : []),
  // Non-JS embedders need direct access to the linear memory.
  ...(variant === 'wasm' ? ['-export-memory-name', 'memory'] : []),
  '-no-dts',
  '-o', outFile,
]
run('moonc', mooncArgs, harnessDir)

console.log(`[build-core] ${variant}: wrote ${outFile} (${(fs.statSync(outFile).size / 1024).toFixed(1)} KiB)`)

if (variant === 'jsstring') {
  // The helper is only meaningful for the js-string core: it reads the raw
  // `(array (mut i16))` the main module hands to `fromCharCodeArray`.
  const stringFixDir = path.join(coreRoot, '..', 'typescript-backend', 'stringfix')
  const stringFixOut = path.join(coreRoot, 'vendor', 'stringfix.wasm')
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
  console.log(`[build-core] wrote ${stringFixOut}`)
}
