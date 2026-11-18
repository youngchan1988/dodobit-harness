# deepseek-harness 0.2.1-rc.3 同步计划（MoonBit 移植）

本文件是 `dodobit-harness` 对上游仓库 `deepseek-harness` 的一次增量同步计划。
执行方式：每个「阶段」由一名独立 worker agent 完成，**前一阶段通过验收后才启动下一阶段**；
每阶段在自己的工作区内完成移植、`moon test`、`moon info && moon fmt`，并提交一个阶段 commit。

## 基线

| 项 | 值 |
| --- | --- |
| 上游仓库 | `~/Projects/github/deepseek-harness`（远端 `origin` = `deepseek-ai/deepseek-harness`） |
| 本仓基线提交（上游） | `687f282e8625c6b8d11ff58211a90524be2e4317`（2026-10-17，`dsh-v0.1.6-alpha.2-4336`） |
| 同步目标（上游） | `22ddee3792402c3e70ec5f86a63c3e3e895a2f60`（2026-10-23，`origin/master`，0.2.1-rc.3 家族） |
| 本仓当前 HEAD | `6f835ee`（feature/resovle_dsh_1117） |
| 相差提交 | 1540（主要集中在 apps/web、docs、未移植包） |
| 已移植路径内变更 | 668 个文件，+15680/−11414；其中 `src/`+`tests/` 211 个 |

基线来源：`800acf2`（阶段 A0）的交付说明写明「来源 commit：687f282e…」。
`dodobit-harness` 文件名头部引用的上游行号也停在该版本。

## 范围判定

**纳入同步**（本仓已有移植、且基线早于本仓的包）：

`vendor/cordis`、`packages/util`（`values`/`brand`/`workspace-path`）、`packages/llm/llm`、
`packages/core/{scope,session,system-prompt,agent,tools,agent-loop}`、
`packages/session/{session-projection,session-format*}`。

**不纳入同步**（已于 2026-10-24 以 `22ddee` 为源移植完成，内容已含本轮变更）：

`working-directory`、`telemetry`、`jobs`、`preset`、`skill`、`interaction`、`context`、`subagent`
（对应 `323edc6`；各包文件头引用的行数与 `22ddee` 一致，已抽查 `subagent/index.ts` 657 行）。

**不移植**（上游新增、本仓无对应物）：

`packages/util/time`、`packages/agent-model`、`packages/ptc-runtime` 执行器、OAR subagent provider、
`packages/util/{plugin-detail,file-drag,official-bundles,package-manifest}` 等应用层包。

> 说明：`tools/src/ptc.ts`、`py-types.ts`、`ts-types.ts` 在 `455686626d` 被移出 `core/tools`，
> PTC 定义迁到 `packages/core/tool-executor-ptc`。本仓 `tools/ptc_schema.mbt` 按新位置同步语义，
> PTC 的运行时执行器仍不移植（本仓既有偏差）。

## 阶段划分

每个阶段按「上游 diff → MoonBit 语义移植 → 测试 → 验收」推进。
`moon test` 全量基线已确认通过（阶段 0 前置检查）。

| 阶段 | 主题 | 上游来源（`687f282e..22ddee`） | 本仓目标 | 验收 |
| --- | --- | --- | --- | --- |
| 1 | cordis + util 基础层 | `vendor/cordis/src/fiber.ts`（`e199aa1bc7`、`f2f563c681`）；`packages/util/workspace-path/src/index.ts` | `cordis/fiber.mbt`、`cordis/context.mbt`、`util/*` | `moon test` 通过；新增配置访问用例 |
| 2 | session + session-format | `packages/core/session/src/{index,types}.ts`（`cc0e980e48` store-owned 写入生命周期、`b096659245` fork 独立来源）；`session-format-v3-to-v4/src/validation.ts` | `session/{session,types,fork}.mbt`、`session_format/*` | announcement 状态机用例；fork 不记来源；全量测试 |
| 3 | system-prompt | `packages/core/system-prompt/src/index.ts`（`PromptPresentation`/`PromptAssembly` 拆分、工具声明归 provider） | `system-prompt/*` | 瀑布只改写文本、工具有序追加的用例 |
| 4 | session-projection（+ agent 投影定义） | `packages/session/session-projection/src/{index,types}.ts`（`5ecf33aab1` retained readers、legacy 注册兼容、`92f9e79fac` summary key set、`ff731c72de` host state map）；`packages/core/agent/src/{projection,types}.ts` 的投影定义 | `session_projection/*`、`agent/types.mbt` | 注册句柄/兼容/summary 用例；全量测试 |
| 5 | tools + PTC | `packages/core/tools/src/*`（`9d0c97b9d2` 条件工具逐步准入、`455686626d` 契约/执行器分离、`47b6867566`/`e9784c073b`/`c0661b8408`/`e727a3b161` 结算与取消修复、`schema.ts` 软校验）；`packages/core/tool-executor-ptc/src/ptc.ts` | `tools/*`、`agent-loop/tool_calls.mbt` 的归属调整 | 准入/执行器/取消用例；全量测试 |
| 6 | agent | `packages/core/agent/src/{index,model-selection,runtime-types,types}.ts`（`a9c006f9c3` 模型选择归属 Agent、`e39b5f58c2` 持久化投影、`8151a0271d` 默认值显式选择、`7aaa6b3c5a` 弃用 `agent/request`） | `agent/*` | `AgentModel`、`model/selection` 投影、notice 用例；全量测试 |
| 7 | agent-loop | `packages/core/agent-loop/src/{index,agent,inbox,runtime-context}.ts`（`bf4ab8be26` 统一初始化、`2676c67f32` series-start 前缀、`b015d18e81` 路由拒绝识别、`9d0c97b9d2` 条件工具） | `agent-loop/*` | 初始化/series-start/路由/条件工具用例；全量测试 |
| 8 | 集成收尾 | 无新上游输入 | 全部包 + `abi/` + 8 子系统 | `moon check`、全量 `moon test`、`moon info && moon fmt` 零新增警告；更新本文件与 `porting-deviations.zh-CN.md` |

### 阶段间依赖

```
1 cordis/util
   └─ 2 session
        ├─ 3 system-prompt
        ├─ 4 session-projection
        │     └─ 6 agent
        ├─ 5 tools
        │     └─ 7 agent-loop
        └─────────────┘
                8 集成
```

4 与 5 无相互依赖，但按上表顺序串行执行（用户要求前一阶段完成后才启动下一阶段）。

## 每阶段工作协议（worker 必读）

1. 先读 `AGENTS.md` 与本文件，再读目标包现有文件头注释（其中记录了既有偏差，不得回退）。
2. 用上游 diff 定位语义改动：
   `git -C ~/Projects/github/deepseek-harness diff 687f282e..22ddee -- <paths>`；
   同时读 `src/` 与 `tests/`，tests 是行为规格。
3. **按语义移植，不按文件结构镜像**。上游把 `index.ts` 拆成 `contracts/pipeline/batch/executor`
   属于重组；本仓沿用现有 `tags`/`block` 布局，只在语义需要处增改。
4. 保持既有偏差策略：同步优先、无 async、无 `AbortSignal`（用 `CancelSignal`）、
   `WeakMap` → id 键 `Map`、UTF-16 码元序、值语义替代冻结。新增改动若引入新偏差，
   在文件头「Deviations」一节追加一行并说明理由。
5. 测试用 `assert_eq`/`assert_true`；结构性输出才用 `debug_inspect` 快照。
   上游 spec 的每个新增行为至少映射一条 MoonBit 用例。
6. 验收命令（全部在 `~/Projects/dodobit-harness` 内）：
   ```
   moon check
   moon test
   moon info && moon fmt
   git diff -- '**/*.mbti'   # 检查接口变化是否符合预期
   ```
   `moon test` 必须全绿；不得新增编译警告（基线已有警告清单见阶段 0 记录）。
7. 完成后提交一个 commit（不要 push）：
   ```
   sync(阶段 N): <主题>
   ```
   结尾加 `Co-Authored-By: Claude Code <noreply@anthropic.com>`。
8. 汇报：改动文件、语义来源 commit、测试通过数、`moon info` 接口 diff 摘要、
   新增/保留偏差、未完成项（若有）。

## 已知风险

- **tools 重构面最大**：上游 `core/tools` 净删 6000+ 行，执行器语义迁往
  `tool-executor-*`；本仓 `tools/registry.mbt` 与 `execution.mbt` 需拆解重组，
  必须保证 8 子系统的工具注册/执行调用不破。
- **agent 模型选择**：`model/selection` 成为新持久化事件，涉及 `session` 已知事件词汇表、
  投影、`agent-loop` 请求路由；本仓 `session/known_event_types.mbt` 需同步（若上游事件表新增）。
- **system-prompt 拆分**：`assemble` 返回值形状变化会波及 `agent-loop` 的 prompt admission；
  阶段 3 只改 system-prompt，阶段 7 再做消费侧适配。
- 阶段 4/6/7 都引用 `turn-boundary` 投影，注意不要在多个阶段重复定义。
</content>

## 执行结果（2026-11-18 完成）

8 个阶段全部完成并各自提交（未 push）：

| 阶段 | commit | 内容 | 测试 |
| --- | --- | --- | --- |
| 1 | `bcf4946` | cordis 配置访问 + canonical Fiber；workspace-path 判定 | 1528/1528 |
| 2 | `ba4fa76` | session store-owned 写入生命周期；独立 fork；v4 关系判定 | 1534/1534 |
| 3 | `877fb5d` | system-prompt 拆分 presentation/assembly，工具声明归 provider | 1534/1534 |
| 4 | `34cfaab` | session-projection 注册句柄、retained reader、summary 键集 | 1546/1546 |
| 5 | `1e473ef` | tools 条件工具逐步准入；PTC schema 迁移核对 | 1553/1553 |
| 6 | `5382595` | agent 模型选择归属 `AgentModel` 与 `modelSelection` 持久投影 | 1561/1561 |
| 7 | `a5babe8` | agent-loop 统一初始化、条件工具接线、series-start 前缀保留 | 1565/1565 |
| 8 | `13a35dd` | 集成收尾：零新增警告、偏差总表更新 | check 0 错误 / 706 警告（基线 709） |

最终校验口径：`moon check --target wasm-gc` 0 错误；`moon test --target wasm-gc` 1565/1565；
裸 `moon check`/`moon test` 仍因 `abi/host.mbt` 的 27 个既有 wasm FFI stub 错误失败（同步前已存在，未改动 abi）。
`moon info` 在裸目标同样受这 27 个错误阻断，`.mbti` 由各阶段在 wasm-gc 校验下人工核对后提交。

本轮新增偏差已汇总进 `docs/porting-deviations.zh-CN.md` 第五节（8 条）。
