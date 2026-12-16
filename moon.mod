// Learn more about moon.mod configuration:
// https://docs.moonbitlang.com/en/latest/toolchain/moon/module.html
//
// To add a dependency, run this command in your terminal:
//   moon add moonbitlang/x
//
// Or manually declare it in `import`, for example:
// import {
//   "moonbitlang/x@0.4.6",
// }

name = "username/dodobit-harness"

version = "0.1.0"

readme = "README.md"

repository = ""

license = "MIT"

keywords = [ ]

preferred_target = "wasm"

description = "MoonBit agent harness ported from deepseek-harness"

import {
  "moonbitlang/async@0.22.11",
  "moonbitlang/x@0.5.9",
}
