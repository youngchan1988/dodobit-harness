<div align="center">

# dodobit-harness

**An Agent Harness in MoonBit — referencing and based on [DeepSeek Harness (`dsh`)](https://github.com/deepseek-ai/deepseek-harness)**

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![MoonBit](https://img.shields.io/badge/language-MoonBit-8A2BE2)](https://www.moonbitlang.com)
[![Target](https://img.shields.io/badge/target-wasm--gc-F7A41D)](https://docs.moonbitlang.com)
[![Tests](https://img.shields.io/badge/tests-1697_passing-brightgreen)]()

[中文](README.md) | English

</div>

---

## Introduction

dodobit-harness is an Agent Harness implemented in [MoonBit](https://www.moonbitlang.com). The project **references and is based on [deepseek-harness](https://github.com/deepseek-ai/deepseek-harness)** — DeepSeek AI's open-source TypeScript Agent Harness (an "everything-is-a-plugin" architecture built on the Cordis framework). This repository ports its portable kernel and subsystems to MoonBit, covering session persistence, agent lifecycle, the agent loop, tool registration and invocation, system-prompt assembly, plus the surrounding subsystems: approvals & questions, background jobs, the skill catalog, and subagents.

Host-dependent capabilities (filesystem, shell execution, LLM network calls, telemetry pipelines) are not ported directly. Instead they become **typed seams** that the embedding host — e.g. the Node service of dodobit-desktop instantiating the wasm module — assembles at startup. The codebase is pure MoonBit and depends only on `moonbitlang/core`.

## Design Notes

This port is not a line-by-line translation. The runtime-semantic gaps between upstream TypeScript and MoonBit are captured as an explicit set of **chain-level, deliberate deviations** (declared in the "Deviations from the TS source, all deliberate" section at the head of each package):

- **Sync-first**: upstream `async`/`await`/`Promise` collapse into synchronous calls; waiting APIs return the current projection or schedule directly.
- **Degraded cancellation**: `AbortSignal` → the lightweight `agent.CancelSignal` (`abort` / `is_aborted` only; no listeners or races).
- **Value-semantics snapshots**: `deepFreeze` / `structuredClone` → `snapshot_json_value` (deep copy + finite-number validation + cycle detection).
- **id-keyed maps**: `WeakMap` / `WeakSet` object-identity memoization → auto-incremented id-keyed `Map` + explicit `remove`.
- **Typed seams**: `ctx` services (fs / shell / otel / LLM streaming) → closure-record seams (`FsSeam`, `LlmSeam`, `SessionLogReporter`, …).
- **Event vocabulary alignment**: new session events always go through `SessionEventData::Extension`, with names registered in the `session/known_event_types.mbt` vocabulary.
- **Ordering alignment**: places that rely on sort stability compare explicitly by UTF-16 code units (MoonBit string ordering ≠ JS).

See [docs/porting-deviations.zh-CN.md](docs/porting-deviations.zh-CN.md) (Chinese) for the full deviations table.

## Architecture

MoonBit packages are organized one per directory, in three layers:

**Kernel (upstream `vendor/cordis` + `packages/core`)**

| Package | Responsibility |
| --- | --- |
| `cordis/` | Cordis kernel vocabulary: event dispatch, hooks, bail |
| `scope/` | Scopes and dependency binding (`ScopeKey`, parent bindings) |
| `session/` | Session event model: header, event vocabulary, sequence cursors |
| `session_format/` | Persisted row format: v3 header + event row encoding & validation |
| `session_projection/` | Session projections: durable projection definitions & cursors |
| `llm/` | LLM vocabulary: messages, streaming chunks, `LoopRequest` and `LlmSeam` |
| `agent/` | Agent registry & lifecycle: create / resume, hooks, `CancelSignal` |
| `agent-loop/` | The driving loop: LLM calls & tool execution orchestration, loop invariants, persistence seam |
| `tools/` | Tool registry: registration, enumeration, known-tool ordering |
| `system-prompt/` | System prompt assembly |
| `util/` | Primitives: JSON value snapshots, branded types, workspace paths |

**Subsystems (upstream peripheral packages)**

| Package | Responsibility |
| --- | --- |
| `working-directory/` | Working-directory tracking and switching service (the Host performs moves; upstream deleted `tool-working-directory`) |
| `telemetry/` | Telemetry: OTel-style attribute encoding and the session-log backend seam |
| `jobs/` + `tool-jobs/` | Background job service and its tool |
| `preset/` | Agent presets: projection definitions and selection vocabulary |
| `skill/` + `tool-skill/` | Skill catalog and the skill-invocation tool |
| `interaction/` | Human interaction: approvals, user questions, permission policies, ask_user |
| `context/` | Runtime context (browser time zone, etc.) |
| `subagent/` + `tool-subagent/` + `tool-subagent-control/` | Subagent spawning, control, and depth limits |

**Host integration**

| Package | Responsibility |
| --- | --- |
| `abi/` | Desktop host ABI: wasm host imports (events / LLM / exec / persistence / decisions), wire formats, skill-catalog injection, structured tool `presentation_meta` |
| `cmd/main/` | Placeholder executable entry (the real host is dodobit-desktop) |

## Build & Develop

**Requirements**

- The [MoonBit toolchain](https://docs.moonbitlang.com) (`moon`; verified on `0.1.20260921`)
- macOS / Linux / Windows

Install MoonBit (macOS / Linux):

```sh
curl -fsSL https://cli.moonbitlang.com/install/unix.sh | bash
```

> On Windows, refer to the [official MoonBit documentation](https://docs.moonbitlang.com).

**Get & build**

```sh
git clone https://github.com/<your-account>/dodobit-harness.git
cd dodobit-harness

# Type check (gate: 0 errors)
moon check --target wasm-gc

# Full test suite (blackbox _test.mbt + whitebox _wbtest.mbt)
moon test --target wasm-gc
```

> **Why is `--target wasm-gc` required?** The `abi/` package talks to the embedding host through `extern "wasm"` imports (`host_emit`, `host_llm_request`, `host_exec`, …), which involve GC reference types (`String`). These only compile on the wasm-gc backend; the default wasm (non-GC) target rejects the FFI.

**Daily workflow**

```sh
# 1. Check after editing (target: 0 errors)
moon check --target wasm-gc

# 2. Run tests; refresh snapshots when outputs change
moon test --target wasm-gc
moon test --update   # only when snapshots need refreshing

# 3. Before committing: update interfaces and format
moon info && moon fmt
git diff -- '*.mbti'   # verify the .mbti diff is intended
```

Code organization conventions (see [AGENTS.md](AGENTS.md)):

- Block style: every top-level block starts with `///|`, blocks are independent;
- Test files: blackbox `*_test.mbt`, whitebox `*_wbtest.mbt`;
- Deprecated code is collected into each directory's `deprecated.mbt`;
- Prefer `assert_eq` / `assert_true` for stable results; use snapshot tests with `derive(Debug)` + `debug_inspect` for structured debugging output.

## Relationship to Upstream

- Upstream repository: [deepseek-ai/deepseek-harness](https://github.com/deepseek-ai/deepseek-harness) (MIT License, © DeepSeek)
- The kernel chain was ported from upstream `dsh-v0.1.6-alpha.2-4336` (commit `687f282`); incremental syncs followed to the `0.2.1-rc.3` family (commit `22ddee3`, 2026-10-23) and to `0.2.3-alpha.2` (commit `4b399c39`, 2026-11-22).
- Not yet ported (all host / companion services; their accommodations are recorded in the deviations doc): the full `dsh-fs` backend, the OTel SDK pipeline, the cordis plugin loader, the subagent activation manager / remote surface, timed question windows, etc.

## Status

- The 12-stage kernel chain (session → session_format → session_projection → cordis → agent → agent-loop → tools → llm → system-prompt …) and the second-round 8 subsystems (working-directory / telemetry / jobs / preset / skill / interaction / context / subagent) are all ported.
- 1,697 tests passing (wasm-gc target), including 5 host-integration regressions in `abi/`.
- The `abi/` host-ABI layer is in place, backing the interaction replication of dodobit-desktop.

## Docs

- [Porting deviations table](docs/porting-deviations.zh-CN.md) (Chinese) — chain-level deviations, deduplicated by topic
- [0.2.3-alpha.2 sync plan](docs/upstream-sync-0.2.3-alpha.2.zh-CN.md) (Chinese) — ten-stage sync plan and per-stage delivery records for 0.2.3-alpha.2
- [rc.3 sync plan](docs/upstream-sync-rc3.zh-CN.md) (Chinese) — execution record of the incremental sync to 0.2.1-rc.3
- [rc.3 sync stages 5–7](docs/upstream-sync-rc3-stages-5-7.zh-CN.md) (Chinese) — second half of the sync stages

## Contributing

1. Fork this repository and create a branch;
2. Follow the coding conventions in [AGENTS.md](AGENTS.md);
3. Before submitting: `moon check --target wasm-gc` with 0 errors, `moon test --target wasm-gc` fully green, and `moon info && moon fmt` applied;
4. Open a Pull Request.

## License

This project is released under the [MIT License](LICENSE). The upstream project [deepseek-harness](https://github.com/deepseek-ai/deepseek-harness) is also MIT licensed (Copyright © 2026 DeepSeek) — thanks to DeepSeek AI for open-sourcing it.
