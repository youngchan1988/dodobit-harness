# deepseek-harness 0.2.3-alpha.2 同步计划（MoonBit 移植）

本文件是 `dodobit-harness` 对上游仓库 `deepseek-harness` 的又一次增量同步计划。
执行方式与上一轮相同：每个「阶段」由一名独立 worker agent 完成，**前一阶段通过验收后才启动下一阶段**；
每阶段在自己的工作区内完成移植、`moon test`、`moon info && moon fmt`，并提交一个阶段 commit（不 push）。

## 基线

| 项 | 值 |
| --- | --- |
| 上游仓库 | `~/Projects/github/deepseek-harness`（远端 `origin` = `deepseek-ai/deepseek-harness`） |
| 本仓基线提交（上游） | `22ddee3792402c3e70ec5f86a63c3e3e895a2f60`（2026-10-23，0.2.1-rc.3，上一轮同步目标） |
| 同步目标（上游） | `4b399c39a6d1479cd84ca591b4d7c88e24d38a96`（2026-11-22，tag `dsh-v0.2.3-alpha.2`，Merge PR #8961） |
| 本仓当前 HEAD | `0b87712`（`feature/resovle_dsh_1117`） |
| 相差提交 | 5,038（`/compare` 的 `ahead_by`，含合并提交） |
| 本仓测试基线 | `moon test --target wasm-gc` 1,565/1,565（阶段 0 前置检查） |
| 上游 vendored cordis | 4.0.0-rc.12（`1511a6ed44`） |

基线到目标的 5,038 提交里，绝大多数落在 `apps/`、`packages/client`、IM/office 插件、
沙箱与桌面端；已移植路径内的提交数（`path` 过滤，单页上限 100）见下方阶段表。

## 范围判定

**纳入同步**（本仓已有移植、需要按上游语义复核的包）：

`vendor/cordis`、`packages/util`（`values`/`brand`/`workspace-path`）、
`packages/llm/llm`、`packages/core/{scope,session,system-prompt,agent,tools,agent-loop}`、
`packages/session/{session-projection,session-format*}`，以及第二轮移植的八个子系统：
`working-directory`、`session-telemetry`、`jobs`、`preset`、`skill`、`interaction`、`context`、`subagent`。

**不纳入同步**（上游有、本仓无对应物或只服务宿主）：

`apps/{cli,web,desktop}`、`packages/client/*`、`cua`、`forge`、`office`、`dingtalk`/`wecom`/`feishu`/
`tencent-*`/`notion`/`linear` 等插件、`remote-connection`、`liveshare`、`sdk`、`mcp`、
`bundle`/`boot`（cordis loader、HMR、volatile update）、`settings`、`sandbox-policy`、
`python-runtime`、`tool-cordis` 等。

**不移植的宿主接缝 / 子系统**（沿用既有判定，见 `docs/porting-deviations.zh-CN.md`）：

`llm-streaming`（宿主提供 `LlmSeam`）、`dsh-fs`（`FsSeam`）、`dsh-session-persistence`、
`dsh-settings`、`dsh-invariants`（仅检查函数）、OTel 导出管线、PTC 运行时执行器、
Cordis loader/HMR、decorator/class 插件形态、`WeakMap`/`WeakSet` 键、`AbortSignal`。

## 既有偏差的权威性

`docs/porting-deviations.zh-CN.md` 第一至五节的链级主题**继续有效**，本轮同步不得回退：

1. async / Promise 全面塌缩为同步；
2. `AbortSignal` 删除或降级为 `CancelSignal`；
3. `deepFreeze` 不可复刻，改用值快照；
4. `structuredClone` → `snapshot_json_value` / 值拷贝；
5. `WeakMap`/`WeakSet` → id 键 `Map`；
6. MoonBit 字符串序 ≠ JS UTF-16 码元序（需要时显式按码元比较）；
7. 类型化载荷吃掉运行时的 JSON 形状校验；
8. 未移植的伴随服务（settings / session-persistence / invariants）；
9. `llm-streaming` 是宿主接缝；
10. 覆盖率盲区 = 构造上不可达的防御分支。

各包文件头的「Deviations from the TS source」在同一轮同步中同样是权威的：
阶段工作只做增量，不回退既有声明；新增偏差须在对应文件头追加一行并说明理由。

## 十阶段划分

每个阶段按「上游 diff → MoonBit 语义移植 → 测试 → 验收」推进。
「上游来源」列的数字是 `git rev-list --count 22ddee37..4b399c39 -- <path>`（含分支合并带入、作者日期早于基线的提交）。

| 阶段 | 主题 | 上游来源（`22ddee37..4b399c39`） | 本仓目标 | 验收 |
| --- | --- | --- | --- | --- |
| 1 | 基线与 Cordis/util 基础层 | `vendor/cordis/src`（3）；`packages/util/{values(14),workspace-path(14)}` | `cordis/*`、`util/{values,workspace_path}.mbt` | **已完成**（见下）；`moon check --target wasm-gc` 0 错误、全量测试通过 |
| 2 | LLM | `packages/llm/llm`（72） | `llm/*` | 词汇/请求形状用例；全量测试 |
| 3 | session / session-format | `packages/core/session`（47）；`packages/session/session-format*`（12） | `session/*`、`session_format/*` | 事件/写入生命周期/格式用例；全量测试 |
| 4 | system-prompt | `packages/core/system-prompt`（41） | `system-prompt/*` | 装配/presentation 用例；全量测试 |
| 5 | tools / PTC | `packages/core/tools`（85）；`tool-executor-ptc` 的 schema | `tools/*`、`agent-loop/tool_calls.mbt` 的归属调整 | 准入/执行/取消用例；全量测试 |
| 6 | agent + agent-loop | `packages/core/agent`（44）；`packages/core/agent-loop`（72） | `agent/*`、`agent-loop/*` | 模型选择/notice/投影/初始化/路由/条件工具用例；全量测试 |
| 7 | working-directory / interaction / context | `packages/session/working-directory`（69）、`packages/interaction`（50）、`packages/context`（49） | `working-directory/*`、`interaction/*`、`context/*` | 各包既有用例 + 本轮新增行为；全量测试 |
| 8 | jobs / skill / preset / telemetry | `packages/jobs`（37）、`packages/skill`（85）、`packages/preset`（387）、`packages/session/session-telemetry`（17） | `jobs/*`、`skill/*`、`preset/*`、`telemetry/*`（含对应 `tool-*` 包） | 各包既有用例 + 本轮新增行为；全量测试 |
| 9 | subagent | `packages/subagent`（244） | `subagent/*`、`tool-subagent/*`、`tool-subagent-control/*` | 各包既有用例 + 本轮新增行为；全量测试 |
| 10 | ABI / 集成 / 文档 | 无新上游输入 | `abi/*` + 全部包 + 两份同步文档 | `moon check --target wasm-gc` 0 错误、全量 `moon test`、`moon info && moon fmt` 零新增警告；更新本文件与 `porting-deviations.zh-CN.md` |

### 阶段间依赖

```
1 cordis/util
   ├─ 2 llm
   │    └─ 5 tools/PTC
   └─ 3 session/session-format
        ├─ 4 system-prompt
        └─ 6 agent + agent-loop
                 ├─ 7 working-directory/interaction/context
                 ├─ 8 jobs/skill/preset/telemetry
                 └─ 9 subagent
                          └─ 10 ABI/集成/文档
```

4 消费 5 的 tools 契约；7/8/9 同时依赖 2/5/6 的接缝；10 依赖全部阶段。

按上表顺序串行执行；用户要求前一阶段完成后才启动下一阶段。

## 每阶段工作协议（worker 必读）

1. 先读 `AGENTS.md` 与本文件，再读目标包现有文件头注释（记录既有偏差，不得回退）。
2. 用上游 diff 定位语义改动：
   `git -C ~/Projects/github/deepseek-harness diff 22ddee37..4b399c39 -- <paths>`；
   同时读 `src/` 与 `tests/`，tests 是行为规格。
3. **按语义移植，不按文件结构镜像**。上游把 `index.ts` 拆分为 contracts/pipeline/executor 属于重组；
   本仓沿用现有布局，只在语义需要处增改。
4. 保持既有偏差策略：同步优先、无 async、无 `AbortSignal`、`WeakMap` → id 键 `Map`、
   UTF-16 码元序、值语义替代冻结、无 proxy。新增改动若引入新偏差，
   在文件头「Deviations」一节追加一行并说明理由。
5. 测试用 `assert_eq`/`assert_true`；结构性输出才用 `debug_inspect` 快照。
   上游 spec 的每个新增行为至少映射一条 MoonBit 用例；不可表达的用例记入交付说明。
6. 验收命令（全部在 `~/Projects/dodobit-harness` 内，目标 `wasm-gc`）：
   ```
   moon check --target wasm-gc
   moon test --target wasm-gc
   moon info && moon fmt
   git diff -- '**/*.mbti'   # 检查接口变化是否符合预期
   git diff --check
   ```
   `moon test` 必须全绿。裸 `moon check` / `moon test` 仍会因 `abi/host.mbt` 的 27 个
   wasm FFI stub 报错（同步前已存在）；若 `moon info` 受其阻断，按包路径在 wasm-gc 下
   分别生成 `.mbti` 并人工核对 diff。
7. 完成后提交一个 commit（不要 push）：
   ```
   sync(阶段 N): <主题>
   ```
8. 汇报：改动文件、语义来源 commit、采纳/未采纳的上游用例及原因、测试通过数、
   `moon info` 接口 diff 摘要、新增/保留偏差、未完成项（若有）。

## 阶段 1 交付（2026-11-26）

**上游来源**：`a91a827546 chore(cordis): upgrade Core to 4.0.0-rc.11`（committed/provisions/
dependents、raw 与 effective config 分离、update 重写、revision 前任 epoch、FAILED 守卫）、
`1511a6ed44 chore(cordis): upgrade core to 4.0.0-rc.12`（inject 元数据最低优先级、metadata/
resolveIntercept 重命名、root symbol）、
`1b45ca1a9e docs(cordis): document isolate fallback and root symbol access`（文档 + `isolate` 注释）、
`3ccae5ad75 perf(values): traverse JSON with active container cursors` 与
`b53f21e80e fix(values): preserve fractional Proxy index schedules`（遍历重构）、
`0a37a1b89a fix(web): ...`（`workspace-path` 的 `fileAddressFor`）。

**采纳的语义**：

1. 插件 object-form `inject` 的配置作为 **inject 元数据**、以最低优先级参与 `resolve_config`；
   祖先 `ctx.intercept()` 覆盖它（rc.12；`context.mbt`、`fiber.mbt`）。
2. `ctx.isolate(name)` 丢弃该名字的 inject 元数据：隔离边界内不再回落到外围插件的声明
   （`context.mbt` 的 `inject` 字段与 `isolate`，白盒用例覆盖）。
3. `Fiber::update` 先解析候选再替换：被拒绝的配置既不进入 running config，也不进入 raw config
   （rc.11）。
4. `FAILED` fiber 不再因依赖变化重试；只有 `update` 清除错误后恢复（rc.11，`fiber.ts:655-656`，
   `set_epoch` 的既有错误即返回）。
5. 离开 `ACTIVE` 时先唤醒 dependents、再做自身 effect 拆除；provision 在 dependent 的
   teardown 结束前保持注册（rc.11，`fiber.ts:609-623`, `:734-739`）。
6. `effectiveConfig`「激活时发布、pending 只保留 raw」的语义由既有实现满足，补充断言（rc.11）。

**未采纳的上游用例及原因**：

- `ctx.root` → `ctx[Context.root]`：端口没有公共 `ctx.root`，root 已是私有查找。
- `Service.config`/`resolveConfig` → `Service.metadata`/`resolveIntercept`、`mergeIntercept`
  钩子：端口没有类型化 intercept 元数据层，只有平面 `Config`；保留 `resolve_config(base, head)`
  与 `Config::merge`。
- `internal/commit`、`internal/config` / `internal/update` waterfall、`internal/dispatch`
  观察者条件、按名字反注册、`once` 接受 symbol：端口没有全局事件总线与持久化钩子。
- `waterfall` 的 `next()` 二次调用报错：端口的事件返回值是 `EventValue?`，没有 raise 通道，
  不为一个监听器编程错误引入 `abort` 级联。
- `parallel` 的 AggregateError 命名、logger 的级别顺序/空 AggregateError/环形缓冲、
  `ValidationError` 的 path 格式化：对应子系统（logger、类型化校验）未移植。
- `Impl.uid`（rc.11）与 revision 前缀 epoch（rc.11）：同步端口的两段式 `restart` 已强制重新加载；没有
  committed/dependents 视图时，provision 身份没有可观测差异。
- `committed` 快照、`Impl.dependents`/`release`：端口无 proxy，服务读取走 `Context::get`，
  无法携带读者私有快照；只复刻「dependent 先于 provider effect 拆除」的时机。
- `utils.ts` 的 symbols 重命名、def-site/use-site shadow、decorator metadata、
  `DisposableList`：proxy/装饰器/对象身份未移植。
- `util/values` 的容器游标遍历：端口递归遍历语义等价；fractional Proxy `length`
  在类型化 `Json` 上不可表达。
- `workspace-path` 的 `fileAddressFor`/显示辅助：调用方为未移植的 web/UI 包。

**验收**：`moon check --target wasm-gc` 0 错误；`moon test --target wasm-gc` 1,567/1,567；
`moon info && moon fmt` 无 `.mbti` 变化；`git diff --check` 通过。
裸目标仍有 27 个既有 ABI stub 错误，未改动 `abi/`。

## 阶段 2 交付（2026-11-26）

**上游来源**：`101f26de4e fix(system-prompt): 保留 section API 的增量系统指令 (#6941)`
（system 消息源的 `sections`/`reset`/`complete` 词汇）、
`3268ba0ccd refactor(llm): share extractTextContent across text consumers`
（共享文本抽取）、`f8217a4fe1`/`be6ed7f0aa`/`1f3bc8b22b`/`9d53909bcf`
（tool 历史重建：removal 驱动、addition-only 基线、空集新增、文档语义）、
`32367f911e Share retained image collection and request budget checks` 与
`ace8d03ab2 Expose image preparation on the shared message entry`
（retained 引用收集、唯一引用、预算失败）、
`035ef9b37d feat(llm): define built-in failure codes once and offer retry choices through the schema`
（内置失败码表与 retry-choice 配置）。

**采纳的语义**：

1. `SystemPromptMessageSource` 的 `complete`/`reset`/`sections` 成为
   `SystemPromptSource`；`SystemPromptSectionState` 以 `active`（order、
   contentIndex）与 `retired`（无 contentIndex）的闭联合表达。Session 日志按
   上游对象字面量顺序编码/解码（`kind`、`sections`、`reset`、`complete`；
   `name`、`order`、`state`、`contentIndex`、`noticeIndex`）。`message.mbt`、
   `message_json.mbt`、`session/session.mbt` 的 source 匹配同步切到新形状。
2. `extract_text_content` 落在 `llm/message.mbt`：按内容顺序拼接 text 块，
   非 text 块既不贡献文本也不贡献分隔符；`separator` 默认空串，`trim` 逐块
   裁剪并丢弃裁剪后为空的块（因此不引入额外分隔符）。`.trim()` 的
   ES WhiteSpace/LineTerminator 集合由本地 `js_trim` 复刻（MoonBit
   `String::trim` 只裁剪 ASCII 空白）。
3. `projectToolUpdates` 的 addition-only 重建：每次 removal、或向空集合的
   首次新增，都把当时的可用声明固化为新基线并丢弃被取代的 update；
   `deferred` 声明计入“已有工具”。基线用有序数组维护 `Map` 的插入序
   （删除后重加回到末尾），因为 rebuild 后的声明顺序会决定后续替换判定。
   投影阶段：仅保留基线存续的 update 的 addition 块，addition-only 路由
   丢弃 removal 块，其余块原样保留；只有全部块被丢弃的 developer 消息才移除。
4. `request_images.mbt` 承接 `base64Length`/`offloadedImagePrefixCount`/
   `requiredImageOffload`，新增 `unique_request_image_refs`（按消息顺序保留每个
   attachment id 的首个未 offload 引用）与 `request_image_budget_failure`
   （`IMAGE_OFFLOAD_REQUIRED` + `offload_images` 计数 + 诊断文案）。
5. `error.mbt` 增加内置失败码表与 retry-choice 配置：`builtin_failure_codes()`
   按定义序返回表项，`retry_code_choices()` 派生 8 个可选重试码，
   `is_builtin_failure_code` 额外接受 `HTTP_<number>` 形状，
   `is_retry_choice_code` 与表一致。

**未采纳的上游用例及原因**：

- `DSH_USER_AGENT_SUFFIX`（`51951b1593`）与 `AppIdentity.suffix`：端口没有
  attribution/`userAgent` 模块，`process.env` 读取属于宿主接缝。
- `LlmModelBadge`、`LlmModelInfo.badge`、`llm/models-updated` 事件
  （`663aa618c5`）：模型目录 UI 元数据，对应选择器未移植。
- `LlmRequestPurposeMap` / `GenerateOptions<Purpose>`：TS 的声明合并 + 可扩展
  字符串联合；端口保留既有闭 `RequestPurpose` 枚举，避免开放字符串穿透类型接缝。
- retry-policy 模块本身（`normalPolicySchema` 的 `RETRY_CODE_CHOICES` 常量
  分支、`z.number().min(Number.MIN_VALUE)` 边界）：端口的 schema 校验与
  `LlmRuntime` 均未移植，只采纳分类与候选码表。
- 凭据/账号/路由实现（`0ab4c8305c`、`6eb3805bf3`、`fc0abf3f37`、
  `d42563e4ba` 等）与图像二进制压缩、网络路由：属于宿主实现，超出 `LlmSeam`。
- `tests/service.spec.ts` 的 dispatch 断言：驱动 `LlmRuntime`；对应投影行为已由
  `llm_test.mbt` 的 `project_tool_updates` 单元用例覆盖。
- `Object.freeze`/`toBe` 断言：JS 引用与冻结语义在端口不可观测，改断言值相等。

**验收**：`moon check --target wasm-gc` 0 错误；`moon test --target wasm-gc llm`
112/112；全量 `moon test --target wasm-gc` 1,585/1,585。
`moon info llm` 正常生成接口（新增 `SystemPromptSource` /
`SystemPromptSectionState` / `LlmFailureCodeInfo` 与 8 个新函数，
`MessageSource.SystemPrompt` 携带 source）；`moon info session agent-loop`
无 `.mbti` 变化。全量 `moon info` 仍被 `abi/host.mbt` 的 27 个 wasm FFI stub
阻断（既有问题），故按包重生成。`moon fmt` 只格式化本阶段文件：全仓 `moon fmt`
会重排 `abi/*`、`agent-loop/agent.mbt`、`agent/model_selection.mbt`、
`session/session_test.mbt` 等基线未格式化文件，这些纯格式差异已回退，不计入本阶段。
`git diff --check` 通过。
