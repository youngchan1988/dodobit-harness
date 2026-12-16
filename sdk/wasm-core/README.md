# wasm-core

The harness WebAssembly core shared by the language backends
([`typescript-backend`](../typescript-backend/), [`rust-backend`](../rust-backend/),
[`go-backend`](../go-backend/), [`dart-backend`](../dart-backend/)).

The harness foundation is the `abi` package of this repository compiled to
WebAssembly. This directory holds the pinned artifact and the variant-aware
build script, so every backend loads the same bytes instead of maintaining its
own copy.

## Layout

```
vendor/harness.wasm        js-string core (wasm-gc + js-string builtins), sha256-pinned
vendor/harness.nongc.wasm  non-GC core (wasm target, Bytes host stubs), sha256-pinned
vendor/stringfix.wasm      helper for the js-string variant (raw i16 string access)
vendor/SHA256SUMS          pinned digests; backends verify before loading
scripts/build-core.mjs     build any variant from the repo's abi package
scripts/report-imports.mjs dump a wasm module's imports/exports as JSON
reports/                   committed import/export reports per artifact
variants/                  experimental builds (gitignored until adopted)
```

Two variants are in active use: `harness.wasm` for the JavaScript-hosted
TypeScript backend, and `harness.nongc.wasm` for the Rust/Go/Dart embedders
(their runtimes are not JS hosts, so the `wasm:js-string` convention does not
apply). This is a recorded exception to "one core artifact": it is forced by
the host ABI, and every backend pins the exact bytes it loads.

## Variants

The core is a **wasm-gc** module built with `-use-js-builtin-string`: MoonBit
`String` crosses the boundary as a JavaScript string, and the module imports
`wasm:js-string` builtins plus one externref global per embedded literal (the
`_` module). That is exactly right for a JS host, and exactly the part that does
not port. `build-core.mjs` can therefore produce:

| Variant | Target | String representation | For |
|---|---|---|---|
| `jsstring` | wasm-gc + js-string builtins | JS/externref string | JS hosts (TypeScript backend) |
| `plain` | wasm-gc | `(array (mut i16))` | GC-capable non-JS runtimes |
| `wasm` | wasm (non-GC) | linear-memory MoonBit string | runtimes without WasmGC |

```bash
node scripts/build-core.mjs --variant jsstring   # rewrites vendor/harness.wasm
node scripts/build-core.mjs --variant plain      # -> variants/harness.plain.wasm
node scripts/build-core.mjs --variant wasm       # -> variants/harness.wasm.wasm
```

Experimental variants stay in `variants/` (gitignored) until a Phase 0 spike
adopts one; adoption means replacing `vendor/harness.wasm`, refreshing
`SHA256SUMS`, and regenerating the report.

Building requires the MoonBit toolchain (`moon`/`moonc`). The script runs
`moon clean` in the repository root, which clears the shared `_build` cache
(native artifacts included).

## Reports

```bash
node scripts/report-imports.mjs vendor/harness.wasm > reports/harness.imports-exports.json
```

The report is the host contract: import modules/kinds/counts and the exported
`abi_*` surface. Compare variants by running it on each artifact.
