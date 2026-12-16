// Minimal WebAssembly ambient declarations.
//
// TypeScript ships lib.webassembly.d.ts only in its *default* lib set; once
// `lib` is pinned (here to es2023 to keep DOM types out of a Node backend)
// there is no lib name to re-include it. This declares the surface the
// runtime layer uses.

interface WebAssemblyImports {
  [module: string]: unknown
}

interface WebAssemblyImportDescriptor {
  module: string
  name: string
  kind: 'function' | 'global' | 'memory' | 'table' | 'tag'
}

interface WebAssemblyInstantiatedSource<E extends object = Record<string, (...args: never[]) => unknown>> {
  module: WebAssembly.Module
  instance: WebAssembly.Instance<E>
}

declare namespace WebAssembly {
  class Module {
    constructor(bytes: BufferSource)
    static imports(module: Module): WebAssemblyImportDescriptor[]
    static exports(module: Module): WebAssemblyImportDescriptor[]
    static customSections(module: Module, name: string): { name: string; bytes: Uint8Array }[]
  }

  class Instance<E extends object = Record<string, (...args: never[]) => unknown>> {
    exports: E
    constructor(module: Module, imports?: WebAssemblyImports)
  }

  // One signature instead of the spec's two overloads: without lib.dom in
  // play the overloads resolve ambiguously for embedders, so callers narrow
  // the union themselves (module input → Instance, bytes input → Source).
  function instantiate<E extends object = Record<string, (...args: never[]) => unknown>>(
    input: Module | BufferSource,
    imports?: WebAssemblyImports,
  ): Promise<Instance<E> | WebAssemblyInstantiatedSource<E>>
}
