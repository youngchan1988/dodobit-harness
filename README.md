<div align="center">

# dodobit-harness

**MoonBit 实现的 Agent Harness —— 参考并基于 [DeepSeek Harness (`dsh`)](https://github.com/deepseek-ai/deepseek-harness) 实现**

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![MoonBit](https://img.shields.io/badge/language-MoonBit-8A2BE2)](https://www.moonbitlang.com)
[![Target](https://img.shields.io/badge/target-wasm--gc-F7A41D)](https://docs.moonbitlang.com)
[![Tests](https://img.shields.io/badge/tests-1697_passing-brightgreen)]()

中文 | [English](#english)

</div>

---

<a id="中文"></a>

## 中文

### 项目简介

dodobit-harness 是一个用 [MoonBit](https://www.moonbitlang.com) 语言实现的 Agent Harness。项目**参考并基于 [deepseek-harness](https://github.com/deepseek-ai/deepseek-harness) 实现**——那是 DeepSeek AI 开源的 TypeScript Agent Harness（"everything-is-a-plugin" 架构，构建于 Cordis 框架之上）。本仓库将其中可移植的内核与子系统用 MoonBit 复刻，覆盖会话持久化、Agent 生命周期、Agent 驱动循环、工具注册与调用、系统提示词组装，以及审批问询、后台任务、技能目录、子代理等外围子系统。

宿主相关能力（文件系统、shell 执行、LLM 网络调用、遥测管线）不直接移植，而是改造为**类型化接缝**（typed seams），由嵌入方——例如 dodobit-desktop 的 Node 服务在实例化 wasm 模块时——负责装配。全库为纯 MoonBit 实现，仅依赖 `moonbitlang/core`。

### 设计要点

移植不是逐行翻译。上游 TypeScript 与 MoonBit 在运行时语义上的差异被归纳为一组**显式声明的链级偏差**（每个包的源文件头部都有 "Deviations from the TS source, all deliberate" 小节）：

- **同步优先**：上游的 `async`/`await`/`Promise` 全部塌缩为同步调用；等待类 API 返回当前投影或直接调度。
- **取消降级**：`AbortSignal` → 轻量 `agent.CancelSignal`（仅 `abort` / `is_aborted`，无监听器与竞速）。
- **值语义快照**：`deepFreeze` / `structuredClone` → `snapshot_json_value`（深拷贝 + 有限数校验 + 环检测）。
- **id 键 Map**：`WeakMap` / `WeakSet` 的对象身份记忆 → 自增 id 键的 `Map` + 显式 `remove`。
- **类型化接缝**：`ctx` 服务（fs / shell / otel / LLM streaming）→ 闭包 record 接缝（`FsSeam`、`LlmSeam`、`SessionLogReporter` 等）。
- **事件词汇对齐**：新增会话事件一律走 `SessionEventData::Extension`，事件名必须登记在 `session/known_event_types.mbt` 词汇表内。
- **排序对齐**：依赖排序稳定性的位置显式按 UTF-16 码元比较（MoonBit 字符串序 ≠ JS）。

完整的偏差总表见 [docs/porting-deviations.zh-CN.md](docs/porting-deviations.zh-CN.md)。

### 架构

MoonBit 包按目录组织，每个目录一个包。按职责分为三层：

**内核（对应上游 `vendor/cordis` 与 `packages/core`）**

| 包 | 职责 |
| --- | --- |
| `cordis/` | Cordis 内核词汇：事件派发、hook 注册、bail 中断 |
| `scope/` | 作用域与依赖绑定（`ScopeKey`、父子作用域） |
| `session/` | 会话事件模型：会话头、事件词汇表、序列游标 |
| `session_format/` | 会话持久化行格式：v3 header 与事件行的编解码、校验 |
| `session_projection/` | 会话投影：持久投影定义与游标 |
| `llm/` | LLM 词汇：消息结构、流式 chunk、`LoopRequest` 与 `LlmSeam` |
| `agent/` | Agent 注册表与生命周期：创建 / 恢复、hook、`CancelSignal` |
| `agent-loop/` | 驱动循环：LLM 调用与工具执行的编排、循环不变量、持久化接缝 |
| `tools/` | 工具注册表：注册、枚举、已知工具排序 |
| `system-prompt/` | 系统提示词组装 |
| `util/` | 基础件：JSON 值快照、品牌类型（brand）、工作区路径 |

**子系统（对应上游 `packages/*` 外围子系统）**

| 包 | 职责 |
| --- | --- |
| `working-directory/` | 工作目录跟踪与切换服务（目录移动由 Host 执行；上游已删除 `tool-working-directory`） |
| `telemetry/` | 遥测：OTel 风格属性编码与会话日志后端接缝 |
| `jobs/` + `tool-jobs/` | 后台任务服务及其工具 |
| `preset/` | Agent 预设（preset）：投影定义与选择词汇 |
| `skill/` + `tool-skill/` | 技能目录与技能调用工具 |
| `interaction/` | 人机交互：审批流、用户问询、权限策略、ask_user |
| `context/` | 运行时上下文（浏览器时区等） |
| `subagent/` + `tool-subagent/` + `tool-subagent-control/` | 子代理派生、控制与深度限制 |

**宿主集成**

| 包 | 职责 |
| --- | --- |
| `abi/` | 桌面宿主 ABI：wasm 主机导入（事件 / LLM / 执行 / 持久化 / 问询）、线格式、技能目录注入、结构化工具 `presentation_meta` |
| `cmd/main/` | 可执行占位入口（实际宿主为 dodobit-desktop） |

### 构建与开发

**环境要求**

- [MoonBit 工具链](https://docs.moonbitlang.com)（`moon`，本项目在 `0.1.20260921` 上验证）
- macOS / Linux / Windows

安装 MoonBit（macOS / Linux）：

```sh
curl -fsSL https://cli.moonbitlang.com/install/unix.sh | bash
```

> Windows 用户请参考 [MoonBit 官方文档](https://docs.moonbitlang.com)的安装说明。

**获取与构建**

```sh
git clone https://github.com/<your-account>/dodobit-harness.git
cd dodobit-harness

# 类型检查（0 错误为门禁）
moon check --target wasm-gc

# 全量测试（黑盒 _test.mbt + 白盒 _wbtest.mbt）
moon test --target wasm-gc
```

> **为什么必须指定 `--target wasm-gc`？** `abi/` 包通过 `extern "wasm"` 主机导入（`host_emit`、`host_llm_request`、`host_exec` 等）与嵌入宿主通信，涉及 GC 引用类型（`String`），只能在 wasm-gc 后端编译；默认的 wasm（非 GC）target 会报 FFI 错误。

**日常开发工作流**

```sh
# 1. 编码后检查（目标：0 错误）
moon check --target wasm-gc

# 2. 跑测试；输出受影响时刷新快照
moon test --target wasm-gc
moon test --update   # 仅在快照需要刷新时

# 3. 提交前：更新接口文件并格式化
moon info && moon fmt
git diff -- '*.mbti'   # 核对 .mbti 变化是否符合预期
```

代码组织约定（详见 [AGENTS.md](AGENTS.md)）：

- 块风格：每个顶层块以 `///|` 分隔，块之间相互独立；
- 测试文件：黑盒测试 `*_test.mbt`，白盒测试 `*_wbtest.mbt`；
- 弃用代码集中放入各目录的 `deprecated.mbt`；
- 断言优先 `assert_eq` / `assert_true`，结构化调试输出用 `derive(Debug)` + `debug_inspect` 的快照测试。

### 与上游的关系

- 上游仓库：[deepseek-ai/deepseek-harness](https://github.com/deepseek-ai/deepseek-harness)（MIT License, © DeepSeek）
- 内核链移植基于上游 `dsh-v0.1.6-alpha.2-4336`（commit `687f282`）；随后完成对 `0.2.1-rc.3` 家族（commit `22ddee3`，2026-10-23）与 `0.2.3-alpha.2`（commit `4b399c39`，2026-11-22）的增量同步。
- 尚未移植的部分（均为宿主 / 伴随服务，已在偏差文档记录承接方式）：`dsh-fs` 完整后端、OTel SDK 管线、cordis 插件加载器、subagent 激活管理器 / 远程面、定时问询窗口等。

### 项目状态

- 内核 12 阶段链（session → session_format → session_projection → cordis → agent → agent-loop → tools → llm → system-prompt …）与第二轮 8 个子系统（working-directory / telemetry / jobs / preset / skill / interaction / context / subagent）均已移植完成。
- 全量测试 1,697 通过（wasm-gc target），含 `abi/` 宿主集成回归 5 条。
- `abi/` 宿主 ABI 层已落地，配合 dodobit-desktop 的交互复刻。

### 文档

- [移植偏差总表](docs/porting-deviations.zh-CN.md) —— 链级偏差按主题去重的完整清单
- [0.2.3-alpha.2 同步计划](docs/upstream-sync-0.2.3-alpha.2.zh-CN.md) —— 对上游 0.2.3-alpha.2 的十阶段增量同步计划与逐阶段交付记录
- [rc.3 同步计划](docs/upstream-sync-rc3.zh-CN.md) —— 对上游 0.2.1-rc.3 的增量同步执行记录
- [rc.3 同步阶段 5–7](docs/upstream-sync-rc3-stages-5-7.zh-CN.md) —— 同步后半程的阶段记录

### 参与贡献

1. Fork 本仓库并新建分支；
2. 遵循 [AGENTS.md](AGENTS.md) 的编码约定；
3. 提交前确保 `moon check --target wasm-gc` 0 错误、`moon test --target wasm-gc` 全绿、`moon info && moon fmt` 已执行；
4. 提交 Pull Request。

### 许可证

本项目以 [MIT License](LICENSE) 开源。上游项目 [deepseek-harness](https://github.com/deepseek-ai/deepseek-harness) 同样采用 MIT 协议（Copyright © 2026 DeepSeek），感谢 DeepSeek AI 的开源贡献。

---

<a id="english"></a>

## English

### Introduction

dodobit-harness is an Agent Harness implemented in [MoonBit](https://www.moonbitlang.com). The project **references and is based on [deepseek-harness](https://github.com/deepseek-ai/deepseek-harness)** — DeepSeek AI's open-source TypeScript Agent Harness (an "everything-is-a-plugin" architecture built on the Cordis framework). This repository ports its portable kernel and subsystems to MoonBit, covering session persistence, agent lifecycle, the agent loop, tool registration and invocation, system-prompt assembly, plus the surrounding subsystems: approvals & questions, background jobs, the skill catalog, and subagents.

Host-dependent capabilities (filesystem, shell execution, LLM network calls, telemetry pipelines) are not ported directly. Instead they become **typed seams** that the embedding host — e.g. the Node service of dodobit-desktop instantiating the wasm module — assembles at startup. The codebase is pure MoonBit and depends only on `moonbitlang/core`.

### Design Notes

This port is not a line-by-line translation. The runtime-semantic gaps between upstream TypeScript and MoonBit are captured as an explicit set of **chain-level, deliberate deviations** (declared in the "Deviations from the TS source, all deliberate" section at the head of each package):

- **Sync-first**: upstream `async`/`await`/`Promise` collapse into synchronous calls; waiting APIs return the current projection or schedule directly.
- **Degraded cancellation**: `AbortSignal` → the lightweight `agent.CancelSignal` (`abort` / `is_aborted` only; no listeners or races).
- **Value-semantics snapshots**: `deepFreeze` / `structuredClone` → `snapshot_json_value` (deep copy + finite-number validation + cycle detection).
- **id-keyed maps**: `WeakMap` / `WeakSet` object-identity memoization → auto-incremented id-keyed `Map` + explicit `remove`.
- **Typed seams**: `ctx` services (fs / shell / otel / LLM streaming) → closure-record seams (`FsSeam`, `LlmSeam`, `SessionLogReporter`, …).
- **Event vocabulary alignment**: new session events always go through `SessionEventData::Extension`, with names registered in the `session/known_event_types.mbt` vocabulary.
- **Ordering alignment**: places that rely on sort stability compare explicitly by UTF-16 code units (MoonBit string ordering ≠ JS).

See [docs/porting-deviations.zh-CN.md](docs/porting-deviations.zh-CN.md) (Chinese) for the full deviations table.

### Architecture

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

### Build & Develop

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

### Relationship to Upstream

- Upstream repository: [deepseek-ai/deepseek-harness](https://github.com/deepseek-ai/deepseek-harness) (MIT License, © DeepSeek)
- The kernel chain was ported from upstream `dsh-v0.1.6-alpha.2-4336` (commit `687f282`); incremental syncs followed to the `0.2.1-rc.3` family (commit `22ddee3`, 2026-10-23) and to `0.2.3-alpha.2` (commit `4b399c39`, 2026-11-22).
- Not yet ported (all host / companion services; their accommodations are recorded in the deviations doc): the full `dsh-fs` backend, the OTel SDK pipeline, the cordis plugin loader, the subagent activation manager / remote surface, timed question windows, etc.

### Status

- The 12-stage kernel chain (session → session_format → session_projection → cordis → agent → agent-loop → tools → llm → system-prompt …) and the second-round 8 subsystems (working-directory / telemetry / jobs / preset / skill / interaction / context / subagent) are all ported.
- 1,697 tests passing (wasm-gc target), including 5 host-integration regressions in `abi/`.
- The `abi/` host-ABI layer is in place, backing the interaction replication of dodobit-desktop.

### Docs

- [Porting deviations table](docs/porting-deviations.zh-CN.md) (Chinese) — chain-level deviations, deduplicated by topic
- [0.2.3-alpha.2 sync plan](docs/upstream-sync-0.2.3-alpha.2.zh-CN.md) (Chinese) — ten-stage sync plan and per-stage delivery records for 0.2.3-alpha.2
- [rc.3 sync plan](docs/upstream-sync-rc3.zh-CN.md) (Chinese) — execution record of the incremental sync to 0.2.1-rc.3
- [rc.3 sync stages 5–7](docs/upstream-sync-rc3-stages-5-7.zh-CN.md) (Chinese) — second half of the sync stages

### Contributing

1. Fork this repository and create a branch;
2. Follow the coding conventions in [AGENTS.md](AGENTS.md);
3. Before submitting: `moon check --target wasm-gc` with 0 errors, `moon test --target wasm-gc` fully green, and `moon info && moon fmt` applied;
4. Open a Pull Request.

### License

This project is released under the [MIT License](LICENSE). The upstream project [deepseek-harness](https://github.com/deepseek-ai/deepseek-harness) is also MIT licensed (Copyright © 2026 DeepSeek) — thanks to DeepSeek AI for open-sourcing it.
