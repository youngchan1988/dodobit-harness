// Loads the harness wasm module with every import the moonc runtime expects:
// the host seams, the moonbit time builtin, console, the `wasm:js-string`
// bridge, and the string-literal externref globals under module `_`.

import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import { makeJsStringImports } from './jsstring.ts'

/** The ten host seams the wasm module imports (see `abi/host_wasm.mbt`). */
export interface WasmHostSeams {
  emit(json: string): void
  llm_request(request: string): string
  now_ms(): bigint
  read_session_file(id: string): string
  write_session_file(id: string, content: string): void
  append_session_file(id: string, content: string): void
  list_session_ids(unused: string): string
  remove_session_file(id: string): void
  decision_request(json: string): string
  exec(request: string): string
}

export interface LoadHarnessWasmOptions {
  host: WasmHostSeams
  logger?: (line: string) => void
  wasmPath?: string
  stringFixWasmPath?: string
}

export interface HarnessExports {
  [fn: string]: (...args: unknown[]) => unknown
}

function defaultWasmPath(): string {
  return path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../vendor/harness.wasm')
}

export async function loadHarnessWasm(options: LoadHarnessWasmOptions): Promise<WebAssembly.Instance> {
  const { host, logger, wasmPath, stringFixWasmPath } = options
  const log = logger ?? ((line: string) => console.log(line))
  const bytes = fs.readFileSync(wasmPath ?? defaultWasmPath())
  const module = new WebAssembly.Module(bytes)

  const stringGlobals: Record<string, string> = {}
  const jsStringNames: string[] = []
  for (const entry of WebAssembly.Module.imports(module)) {
    if (entry.module === '_' && entry.kind === 'global') {
      stringGlobals[entry.name] = entry.name
    } else if (entry.module === 'wasm:js-string') {
      jsStringNames.push(entry.name)
    }
  }

  const imports = {
    host,
    // i64 boundary values must be BigInt on both time seams.
    __moonbit_time_unstable: { now: () => BigInt(Date.now()) },
    console: { log: (line: unknown) => log(`[wasm] ${String(line)}`) },
    'wasm:js-string': await makeJsStringImports([...new Set(jsStringNames)], stringFixWasmPath),
    _: stringGlobals,
  }
  // Passing a compiled Module returns the Instance directly (no {module, instance} envelope).
  return (await WebAssembly.instantiate(module, imports)) as WebAssembly.Instance
}
