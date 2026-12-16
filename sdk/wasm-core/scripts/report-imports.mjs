// Report the imports/exports of a wasm module (used to document the core's
// host contract and to compare variants during the Phase 0 gate).
//
// Usage: node scripts/report-imports.mjs <file.wasm> [...] > reports/imports-exports.json

import fs from 'node:fs'

const files = process.argv.slice(2)
if (files.length === 0) throw new Error('usage: node scripts/report-imports.mjs <file.wasm> [...]')

const report = {}
for (const file of files) {
  const mod = new WebAssembly.Module(fs.readFileSync(file))
  const imports = {}
  for (const { module, name, kind } of WebAssembly.Module.imports(mod)) {
    imports[module] ??= {}
    imports[module][kind] ??= []
    imports[module][kind].push(name)
  }
  const exports = WebAssembly.Module.exports(mod).map(({ name, kind }) => ({ name, kind }))
  report[file] = {
    imports: Object.fromEntries(
      Object.entries(imports).map(([module, kinds]) => [
        module,
        Object.fromEntries(Object.entries(kinds).map(([kind, names]) => [kind, { count: names.length, names }])),
      ]),
    ),
    exports,
  }
}
process.stdout.write(JSON.stringify(report, null, 2) + '\n')
