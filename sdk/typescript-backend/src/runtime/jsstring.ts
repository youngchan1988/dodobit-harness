// The wasm-string bridge for the harness module.
//
// moonc's `-use-js-builtin-string` lowering imports functions from the
// well-known `wasm:js-string` namespace — with moonc-specific signatures
// (visible in the module's WAT). Most map directly onto JS string methods;
// `fromCharCodeArray` hands us a WasmGC `(array (mut i16))` that plain JS
// cannot read, so it is funneled through the vendored stringfix helper module
// (compiled by scripts/build-wasm.mjs) whose own MoonBit `String` is
// structurally that same array type.
//
// The exact import set grows with the harness code, so the loader passes the
// names the module actually declares and we build exactly those.

import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

type StringFixHelper = {
  char_len: (s: unknown) => number
  char_unit: (s: unknown, i: number) => number
}

let helperInstance: StringFixHelper | null = null

function stringFixPath(): string {
  // vendor/ sits at the package root, two levels above this file's dir.
  return path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../vendor/stringfix.wasm')
}

async function loadStringFixHelper(explicitPath?: string): Promise<StringFixHelper> {
  if (helperInstance) return helperInstance
  const bytes = fs.readFileSync(explicitPath ?? stringFixPath())
  const source = (await WebAssembly.instantiate(bytes, {})) as WebAssemblyInstantiatedSource
  helperInstance = source.instance.exports as unknown as StringFixHelper
  return helperInstance
}

function unitsToString(units: Uint16Array): string {
  let out = ''
  for (let i = 0; i < units.length; i += 8192) {
    out += String.fromCharCode(...units.subarray(i, i + 8192))
  }
  return out
}

function bool(value: boolean): number {
  return value ? 1 : 0
}

// Implementations for every `wasm:js-string` builtin the harness links.
// Signatures follow the module's WAT (mostly the standard proposal shapes).
function jsStringBuiltinTable(helper: StringFixHelper): Record<string, (...args: never[]) => unknown> {
  return {
    // (externref) -> i32
    length: (value: string) => value.length,
    // (externref, i32) -> i32
    charCodeAt: (value: string, index: number) => value.charCodeAt(index) | 0,
    codePointAt: (value: string, index: number) => (value.codePointAt(index) ?? -1) | 0,
    // (externref, externref) -> i32
    equals: (a: string, b: string) => (a === b ? 1 : 0),
    compare: (a: string, b: string) => (a < b ? -1 : a > b ? 1 : 0),
    startsWith: (value: string, prefix: string) => bool(value.startsWith(prefix)),
    endsWith: (value: string, suffix: string) => bool(value.endsWith(suffix)),
    contains: (value: string, needle: string) => bool(value.includes(needle)),
    indexOf: (value: string, needle: string) => value.indexOf(needle) | 0,
    lastIndexOf: (value: string, needle: string) => value.lastIndexOf(needle) | 0,
    // (externref, externref) -> externref
    concat: (a: string, b: string) => a + b,
    // (i32) -> externref
    fromCharCode: (unit: number) => String.fromCharCode(unit),
    fromCodePoint: (point: number) => String.fromCodePoint(point),
    // (externref, i32 start, i32 end) -> externref
    substring: (value: string, start: number, end: number) => value.substring(start, end),
    // ((array (mut i16)), i32 start, i32 len) -> externref
    fromCharCodeArray: (array: unknown, start: number, len: number) => {
      const units = new Uint16Array(len)
      for (let i = 0; i < len; i += 1) {
        units[i] = helper.char_unit(array, start + i)
      }
      return unitsToString(units)
    },
  } as unknown as Record<string, (...args: never[]) => unknown>
}

// Async because the helper module loads from disk. Await once before
// instantiating the harness.
export async function makeJsStringImports(
  requiredNames: string[],
  stringFixWasmPath?: string,
): Promise<Record<string, (...args: never[]) => unknown>> {
  const helper = await loadStringFixHelper(stringFixWasmPath)
  const table = jsStringBuiltinTable(helper)
  const missing = requiredNames.filter((name) => !(name in table))
  if (missing.length > 0) {
    throw new Error(`unimplemented wasm:js-string builtins: ${missing.join(', ')}`)
  }
  const imports: Record<string, (...args: never[]) => unknown> = {}
  for (const name of requiredNames) imports[name] = table[name]
  return imports
}
