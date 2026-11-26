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

## 阶段 3 交付（2026-11-26）

**上游来源**：`b5969f9e8d`/`748c53b865`/`b3d570cdf8`（`append` 的多事件、单对象与位置元组三种
形态）、`5e77db2d5c`（拒绝稀疏成员、隔离 surface 选项）、`92f6142abd`（按绝对 seq 的可选读取）、
`9d18b68095`（快照后再分配批次序号）、`876c4a4f78`/`1e7f265cfd`/`e767bef144`（批次 API 声明与
覆盖）、`143fabbc34`（共享 live append 校验、暴露批次发布）、`e00af4f994`（批次前的惰性 surface
读取）、`7f6b7ba4b6`（批次发布元数据收窄为当前事件）、`e25df02c51`（`buildSessionHeader`、
`validateSessionLog`、`needsInheritedSeedMarker`、`SessionForkError` 模块化）、
`eb1713f856`（已释放单位保留在 checkpoint）、`fcca540841`（`ProjectionHandle.readerFor`）、
`bfc89ed4a9`（`stateVersion` 的保留规则）、`3259436cb1`/`0eb1bb52e2`/`a0cda70705`
（`action-cards/decision`、`team/mode`、`workspace-root/change` 词汇）、
`ff563d07e0`/`a7f21a8dd6`/`4c933aad1f`/`6c0b6c7aa3`（原生 v4 目录事实 v3：子代理名称与校验）。

**采纳的语义**：

1. `Session::append_batch` 承接 TS 的 `append(inputs)` 重载：整批先快照（`copy_event_data` +
   `sourceEventSeqs` 拷贝）、再按 `log.length` 连续分配 seq、逐条验证、`SurfaceManager::prepare_batch`
   一次性规划后提交；任一条被拒时日志与 surface 均不变。空批次不记录任何事件，单成员批次等价于单条
   `append`，但两者都先过 `publication_entry` 的存储成员检查。`session/event` 监听器快照整批只取
   一次（`SessionStore::publish_batch`）：批内 member 0 发布期间新注册的监听器不会收到本批后续
   成员，只会收到之后 append 的事件。
2. `SurfaceManager::prepare_batch` 按「已提交日志 + 本批候选」的合并窗口规划：`developer/message`
   的 `headerSeq`、`tool/result` 重写与 node 0 系统头保护都通过同一个 `read(seq)` 闭包解析，因此
   同批前面的成员可以被后面的成员引用或替换；纯追加批次直接在 live 状态上规划，含替换/投影的批次先
   在状态副本上演练，接受后一次性应用。
3. `Session::current_batch_publication` 在每条成员发布时返回该成员事件（`7f6b7ba4b6` 的收窄形状），
   监听器因此看到完整日志、最终 surface 与当前成员；批内重入 `append` 由既有包含逻辑拒绝并告警，
   延迟 detach 在最后一条成员发布后才生效。
4. 会话创建/校验入口按上游拆分：`build_session_header`（`SessionStore::build_created` 的唯一实现）、
   `validate_session_log`（五种组合的接受/拒绝与 `Session::create`/`from_restore` 一致，含 snapshot
   模式先校验事件、restored 模式先校验头部的顺序）、`needs_inherited_seed_marker`（cut 上的标记
   判定）。fork 错误分类（`SessionNotFound`/`SessionNotLive`/`SessionAlreadyExists`/
   `InvalidBoundary`）与 `build_fork_seed` 维持上一轮语义，只补公开入口与用例。
5. `session_projection` 的已释放单位语义：最后一次 `dispose` 后注册项以 `refs == 0` 留在表中，
   驱动/`snapshot`/`cached_snapshot`/`state_of`/`view_checkpoint`/`restore`/`restore_floor`/
   `hydrate`/`summary_keys`/`on_session_created` 全部跳过它；`checkpoint` 仍返回该 Session 的最后
   一个 cell（保留句柄的读取可继续推进它，未读过则无行）；同 key 重新注册会替换为全新单位并重新折叠
   日志，而不是续用冻结的 cell。`ProjectionHandle::reader_for` 提供绑定到单个 Session 的读取闭包，
   绑定本身不读取状态。
6. 事件词汇按上游生成顺序补入 `action-cards/decision`、`team/mode`、`workspace-root/change`
   （65 项），使上游写出的持久日志在本仓仍可读。
7. v4 原生目录事实接受 `version: 3`：`childId` 字符串、`mode` ∈ {`continuable`, `external`}、
   `name` 满足 `^[a-z][a-z0-9-]{0,31}$` 且不等于保留名 `lead`、`continuable` 必须带字符串
   `label`、`label` 出现时必须是字符串、`childCreatedAt` 仍是计数；同一 artifact 内兄弟名称重复
   以 `duplicate catalog child name <name>` 拒绝，`childId` 重复规则不变；v0–v2 仍走原
   `catalog_fact`。

**未采纳的上游用例及原因**：

- 稀疏批次成员（`append.spec.ts:9`）：MoonBit `Array` 没有空洞，`empty member at index N` 无
  生产者；空批次与单成员批次覆盖其余形态（见 `append_batch_test.mbt` 头部）。
- 位置元组与 `Proxy` 包装（`append.spec.ts:47`）：`SessionAppendInput` 是记录而非
  `[type, data, opts?]` 元组，直接以 `append`/`append_batch` 两种调用形态覆盖。
- 载荷 getter 重入与 `internal/dispatch` 否决（`append.spec.ts:126`, `:196`）：类型化载荷没有
  getter；监听器失败按既有包含策略告警而不否决提交。`assigns consecutive sequences…` 改由
  「整批快照后再分配序号」用例覆盖可观测部分。
- 共享 fork 的父前缀持久化顺序（`e50e24de40`，`agent-loop/tests/fork-source.spec.ts`）：该语义
  完全落在 `dsh-agent-loop` + SQLite/JSONL 宿主持久化事务里，本轮不移植宿主持久化；`fork`/
  `build_fork_seed` 的会话侧语义保持上一轮实现。
- `onEventChanged` 事件级变更帧与 `945006c984` 的逐事件帧发布：对应客户端帧生产者未移植；
  `onChanged` 每键投递保持原样（`projection.mbt` 头部记录）。
- `register` 的异步获取窗口（await-before-publish、unload-before-handoff、未处理拒绝日志）与
  Typert 远端查找：端口无 Promise/异步激活与 Typert 机制，`reader_for` 只保留同步句柄契约。
- `SessionHeader.cwd` 的「生产者先规范化」注释、`system/message` 的新文档块与 README/i18n、
  `package.json` 变更：文档/宿主打包内容，行为由阶段 4（system-prompt）与阶段 7
  （working-directory）承接。
- `Object.freeze`/`Object.isFrozen` 断言与 TS 原型/信封形状检查：与既有偏差一致（值语义、类型化
  信封），用例改断言可观测结果。

**验收**：`moon check --target wasm-gc` 0 错误、732 警告（与基线相同，逐条核对新增告警为 0）；
聚焦测试 `moon test --target wasm-gc session` 309/309、`session_format` 172/172、
`session_projection` 58/58；全量 `moon test --target wasm-gc` 1,616/1,616。
按包路径重新生成接口：`session` 新增 `build_session_header`、`validate_session_log`、
`needs_inherited_seed_marker`、`SessionAppendInput`、`Session::append_batch`、
`Session::current_batch_publication`、`SurfaceManager::prepare_batch`；`session_projection`
新增 `ProjectionHandle::reader_for`；`session_format` 无接口变化（v3 目录事实校验是包内私有）。
`moon fmt` 仅作用于本阶段文件；全量格式化会重排的 `session/session_test.mbt` 已回退。
`git diff --check` 通过。

## 阶段 4 交付（2026-11-26）

**上游来源**：`101f26de4e fix(system-prompt): 保留 section API 的增量系统指令 (#6941)`
（`admission.ts`、`projection.ts`、`index.ts` 的分段注册/退役与 `systemUpdates`、
`renderPrompt` 的 trim/retire）；该路径其余提交为 release 打包与 README/i18n
（`267805d20d`、`aae91d692e`、`38c7a9fbf4` 等），不含本阶段可移植行为。
阶段 2 已承接该提交的 `SystemPromptSource` / `SystemPromptSectionState` 词汇，本阶段承接
同一提交的准入与投影实现。

**采纳的语义**：

1. `PromptSection` 增加 `replacement`/`retirement`；`PromptLayer` 的唯一名表改为按名注册列表：
   最近作用域、该作用域内最后注册生效，dispose 精确移除并暴露下一个定义。退役只发给曾准入该名
   的 Session，且仅当可见链上已无 live 注册；文本取最后 dispose 的定义（`replacement` 空串抑制
   通知，空 `retirement` 在注册期以 `nonempty literal text` 拒绝）。注册列表与 Session 捕获列表
   共享同一个 `disposedAt` 记录，因此 dispose 后无需重新注册即可生成退役通知。
2. 新增 `admission.mbt`：`RenderedSection`（active/retired）、`assertDistinctSections`、
   `assembleSystemAdmission`。增量路径按「新段/仅 order 变化不发通知、文本变化发 replacement 或
   默认通知、退役发退役记录」生成一条或多条 `system/message`；`complete` 进入/退出与
   `needsRebuild` 走单条整体替换，带 `supersession` 文案与 `reset`/`complete` 标志；重建先清空
   后续非空 system 节点、最后替换 head（append 当无 head），中断后保持 pending。
3. 新增 `projection.mbt`：`systemSections` 投影，`stateVersion` 4。fold `system/message` 的
   `source.sections`：active 按 `contentIndex` 取文本、retired 删除；`reset` 替换全部并清除
   `needsRebuild`，非 reset 合并并保留 pending；非 reset 的空 sections 不改状态；
   无 `source.sections` 的 legacy 整提示与 `compaction/summary` 置 `needsRebuild`。
4. `assemble({ session })` 在 waterfall 前捕获投影状态与每 Session 的注册列表，waterfall 后按
   `order`/name 规范排序、complete 覆写、抑制可选 context，再插值 + trim + 去重名校验，返回
   `systemUpdates(retry)`；`retry` 只在 `needsRebuild` 时返回一次重建。无 Session 的装配保持
   既有行为，`systemUpdates` 返回空。
5. `renderPrompt` 逐段 trim、丢弃空白段，退役记录不进入模型指令。
6. 放置表按上游更新：新增 `TOOL_APPLY_PATCH` 1350、`TOOL_PTY_PANEL` 1710、
   `TOOL_SCHEDULE` 2500、`PLUGIN_CLIS` 220；移除 `TEAM_IDENTITY` 125。
7. `tools.present_as` 的复合注册不再依赖「同名重复必失败」：同名注册现在是最新定义覆盖，
   回滚语义由 `system-prompt/change` 否决驱动（`tools/registry_test.mbt` 相应改写）。

**新增/保留偏差**：

- 投影句柄显式挂载：`SystemPrompt::register_admission(registry)` 承接上游 `Service.init`
  中的 `sessionProjections.register`；`assemble({ session })` 在未挂载时返回带说明的 `Err`，
  取代上游「服务在投影注册前不可见」的 fiber 状态。
- `WeakMap<Session, …>` → `session_sources` 以 `Session::id` 为键。端口 `Session` 是无身份访问器
  的值类型；同一 id 的两个 detached 对象会共享捕获列表，这是本阶段的窄化。
- `systemUpdates(retry)` 返回 `Result`：端口读取 surface 节点与投影 cell 都是可失败 API。
- `SystemPromptSectionKind::Active` 的 `order` 是 `Int`（阶段 2 词汇收窄），因此
  `CommittedSection.order` 也是 `Int`；非整数 order 在状态中按整数投影比较。
- 损坏的 `contentIndex`（指向非 text 块）按空文本折叠，因为投影 fold 没有 raise 通道。
- 退役 arm 保留 `order`，与上游重建顺序语义一致。

**未采纳的上游用例及原因**：

- 投影组合/注册失败的异步激活等待（`admission.spec.ts:679`、`:689`）：端口无异步 fiber 激活，
  由显式 `register_admission` + 未挂载时 `Err` 表达。
- 异步 capture/cancel（`:732`、`:892`、`:909`）：同步端口没有 waterfall 中途 dispose 与
  `AbortSignal`；`keeps an accepted assembly stable when its registration is disposed before
  admission` 覆盖同步可观测的捕获语义。
- checkpoint 恢复的 usable/missing/incompatible 三分支（`:831`）：checkpoint 版本/回退语义由阶段 3
  registry 承担；本阶段只断言 `systemSections` 行存在、`ver == 4` 且状态可解码。
- `does not rebuild for a retained tool-result replacement`（`:655`）：需要 tool/result surface 重放
  与阶段 6 的 agent-loop 装配；本阶段重建仅由投影状态触发，tool/result 不写该状态。
- `resumes partial cleanup without calling Session.eventAt`（`:860`）：端口用公共 `Session::event_at`
  派生 systemNodes，禁止历史读取是 TS 性能断言；清理写入顺序由 rebuild 用例覆盖。
- `captures lifecycle and text before asynchronous presentation finishes`（`:732`）的异步部分与
  `retains the pending rebuild when assembly is cancelled`（`:892`）：同 async 偏差。
- 注册回调异常回滚（`:753` 前后的 `preserves captured definitions when a new registration fails`）：
  既有 `registry_test.mbt` 的 change 回滚用例与 `tools/registry_test.mbt` 的复合回滚用例覆盖。
- `Object.freeze`/`toBe`/`Zod` 规范化断言：与既有偏差一致（值语义、显式校验器）。
- 上游 README/i18n/`package.json` 变更：打包与文档，无行为。
- `scoped.spec.ts` 的 `bindScopeParent` 延迟绑定用例：scope 链语义属阶段 1/3，本阶段不重复移植。

**验收**：`moon check --target wasm-gc` 0 错误、732 警告（与基线一致）；
聚焦 `moon test --target wasm-gc system-prompt` 145/145；全量 `moon test --target wasm-gc`
1,655/1,655。按包路径重新生成接口：新增 `AssembleContext.session`/`with_session`、
`AssembledSection` 的 `order`/`complete`/`replacement`/`retire`、`PromptSection` 的
`replacement`/`retirement`、`PromptAssembly.system_updates`、`SystemUpdate`、
`RenderedSection` 家族、`CommittedSection`/`SectionAdmissions`、
`assemble_system_admission`/`assert_distinct_sections`、
`section_admissions_definition`/`_to_json`/`_from_json`、`SystemPrompt::register_admission`；
`SectionRegistration` 保持包内私有。`moon fmt` 仅作用于本阶段文件；`git diff --check` 通过。

## 阶段 5 交付（2026-11-26）

**上游来源**：`3f3e9caeae feat(tools): add ToolContextUnavailableError for missing call context`、
`7e180cfd70 feat(tools): attach ApprovalError codes to approval denials`、
`3d8d0ba95c feat(tools): let guard denials and post-execute blocks carry error info`、
`3368b86e2c refactor(tools): keep approval and context codes off the plugin entry`、
`09604ac04d refactor(tools): tighten cancellation, approval, and job error contracts`、
`ffbdd6a670 fix(session): retain standard tool cancellation semantics`（mode 部分）、
`656533bde1 refactor(ptc)!: remove all Python PTC support`、
`dfc7dbf648`/`30dfcb7fae`（输出截断不中断执行）、
`793ce790a6 feat(ptc): add scoped REPL execution`、`c6b8146b51`（`PtcProgramFormat` 四值）。
`fc6afa97fe`/`9b4b278b3e`（抛出的 signal reason / `AbortError` 归类为 `ABORTED`）与
`efc62d7b06`（未声明参数在配对/批准前拒绝）只采用其可表达部分，见「未采纳」。

**采纳的语义**：

1. 新增 `ToolContextUnavailableError`（`TOOL_CONTEXT_UNAVAILABLE`）：工具体缺少调用 Agent、
   注入服务或开启的 turn 时的共享失败；`execution_error_info` 记录
   `{ name: "ToolContextUnavailableError", code: TOOL_CONTEXT_UNAVAILABLE }`，
   `execution_error_message` 读其 message。`PtcCalls::run` 的 disposed 拒绝同样带该身份
   （见第 9 条）。
2. `ApprovalErrorCode` 闭集（`Rejected`/`Cancelled`/`Unavailable`）与 `APPROVAL_ERROR_NAME`：
   `service_ask` 的四种非授权结果（无 approval 服务、无 agent、用户拒绝、通道取消、通道不可用）
   全部经 `approval_denial` 生成 `Deny(reason, Some({ name: "ApprovalError", code }))`；
   模型可见文案逐字不变。
3. 守卫拒绝升级为 `ToolGuardDenial { reason, info? }`：`ToolGuard` 返回
   `ToolGuardDenial?`，`ToolLayer::guard_reason` / `ToolRuntime::guard_reason` 返回该记录，
   `prepare_execution` 把 allow→guards、deny→自身 统一成同一 `{ reason, info }` 对，
   失败结果同时记录 reason 与 info；首个拒绝者胜出、不能回转为允许的链语义不变。
   TS 的 `string | ToolGuardDenial` 联合在 MoonBit 无结构联合，统一为 `tool_guard_denial`
   一种构造，`None` 仍是弃权臂。
4. `PostToolDecision::Block(feedback, info?, contexts?)`：post-execute 阻断可附带
   `ToolErrorInfo`，`post_execute_stage` 将其写入 `ToolFailure.info`；未提供时为 `None`。
5. `execution_error_info` 的 `ToolArgsError` 代码修正为 `INVALID_ARGS`（上游 `errorInfo`
   读的是 `error.code`，即 `schema.ts:467` 的常量）；此前端口误记为 `INVALID_TOOL_ARGS`。
6. PTC 仅保留 TypeScript：删除 `PtcSdkLanguage`、`flavor_of`、`run_code_flavors`、
   `python_flavor`；`require_runtime_language` 对非 `typescript` 运行时报
   `ToolContextUnavailableError`（`dsh-tools: unsupported PTC runtime language ...`），
   `resolve_flavor` 只按 `program_format` 选择陈述式 flavor 或 `function-body` flavor。
7. 共享程序格式文案：两种 TypeScript flavor 统一使用
   `TYPESCRIPT_OUTPUT_INSTRUCTION`（`Show selected text and images with inspect(...values).`），
   删除每种格式各自的「Curate the program output.」「Only what you print or return …」以及
   description 末尾的「Image-bearing subtool results are attached after the run.」。
8. `PtcProgramFormat` 扩展为 `function-body`/`repl`/`script`/`scoped-repl`；仅
   `function-body` 选函数体 flavor，其余（含新增两值）都是陈述式 flavor。
9. `run_code` 输出契约：删除 `result`（TypeScript 运行丢弃完成值），新增
   `outputTruncated` 布尔与截断提示（`Program completed. Output was truncated; ...`）；
   随之删除 `JSON_INDENT`/`MAX_JSON_INDENT_CHARS`/`JsonRenderTask`/`render_json_value`/
   `render_value`（不再有生产者）。
10. `CodeRunErrorCode`（`CODE_RUN_FAILED`/`CODE_RUN_UNAVAILABLE`）随
    `CodeRunFailedError` 载荷化；`PtcCalls` 的 disposed 准入 raise
    `CodeRunFailedError("PTC tool executor disposed", RunUnavailable)`，
    中止原因文案由 `PTC tool registry disposed` 改为上游的 `PTC tool executor disposed`。
11. `PtcCall.mode` 变为 `String?`：不约束程序的运行时没有 standing mode，
    `sandbox_mode_changed` 只取消有 mode 且已变化的调用。
12. 只读/并发安全元数据：本区间上游 `isConcurrencySafe` 的契约与线投影没有行为变化
    （只有 `execution-mode.spec.ts`/`activation.spec.ts` 的 brand 重构），端口既有的
    仅 `true` 才并行、其余 fail-closed exclusive 的分类与「分类器不进 wire schema」
    保持原样，并用既有用例复核；同步端口一次只调度一个调用，重叠执行本身不可表达。

**未采纳的上游用例及原因**：

- `fc6afa97fe` / `9b4b278b3e`（工具体/`tools/execute` 包装层抛出的 signal reason 或
  `AbortError` 归类为 `ABORTED` / `ABORTED_BEFORE_DISPATCH`）：判定读
  `cancellationStates.callerSignal`，端口已整体删除 `AbortSignal` 与取消状态；没有可读的
  caller signal，也没有 bodyInvoked 事实。`ApprovalErrorCode::Cancelled` 仍保留，
  它记录的是 approval 通道报告的取消，不是 caller 取消。
- `efc62d7b06`（run_code 在配对与批准前拒绝 runtime 未声明的 `sandbox_permissions`/
  `justification`）：拒绝发生在 dispatch bridge 的 `execute` 里，本阶段不移植该 bridge；
  schema 侧已按运行时能力省略这两个 control，二者一致。
- PTC 运行时执行器与 dispatch bridge、保留环境的 reset（`PtcCalls.reset` 队列、release
  失败、notice 顺序、`CodeResetFailedError`/`CODE_RESET_FAILED`）、宿主图像适配
  （`PtcImage`/`PtcInspectableValue`/`inspect`、`program-images` 替换、有序
  `PtcOutput` 文本/图像通道）、CUA bridge、`ToolCallLimitExceededError` 与每分钟调用预算、
  `ts-types.ts` SDK 渲染器：均属宿主运行时或异步执行，端口无对应载体。
- `renderRunOutput` 的 `PtcOutput[]` 有序文本/图像输入：端口 transport 输出只有
  `logs: string[]` 文本通道，渲染器按同一顺序拼接日志与提示，图像语义不移植。
- `3368b86e2c` 的「approval/context 码不进插件入口」：端口没有插件入口/再导出层，
  码本来就是包内 `pub const`/`pub fn`，无再导出可收紧。
- `09604ac04d` 的 `JOB_CONTROLLER_UNAVAILABLE` 与 jobs 契约：`jobs` 包属阶段 8。
- 异步 reset 用例（`ptc-calls.spec.ts` 的 reset 三条）、`execution-signal-types.spec.ts`
  的缺失 signal 类型断言、cancellation-receipts：对象是 `AbortSignal`/Promise 或未移植的
  `preserveSuccessOnCancellation`，同步端口不可表达。
- `Object.freeze`/`toBe`/Zod 规范化断言：与既有偏差一致（值语义、显式校验器），
  用例改断言可观测结果。

**验收**：`moon check --target wasm-gc` 0 错误、732 警告（与基线相同；删除
`PtcSdkLanguage` 少 2 条、新增 `ToolGuardDenial` 的 `derive` 加 2 条，逐条核对）。
聚焦 `moon test --target wasm-gc tools` 276/276；全量 `moon test --target wasm-gc`
1,657/1,657（阶段 4 后 1,655，本阶段净增 2 条）。
按包路径重新生成接口（`moon info tools`）：新增 `APPROVAL_ERROR_NAME`、
`TOOL_CONTEXT_UNAVAILABLE`、`TYPESCRIPT_OUTPUT_INSTRUCTION`、`ApprovalErrorCode`、
`CodeRunErrorCode`、`ToolGuardDenial`、`ToolContextUnavailableError`、`approval_denial`、
`require_runtime_language`、`tool_guard_denial`；变更 `code_run_failed_error`（新增可省
`code`）、`post_decision_block`（新增可省 `info`）、`run_code_flavor`（`output_instruction`
改为必填第二参数）、`PostToolDecision::Block`、`PtcCall.mode`、`PtcCalls::run`、
`ToolRuntime::guard_reason`、`PtcProgramFormat`（新增 `Script`/`ScopedRepl`）；
删除 `PtcSdkLanguage`、`flavor_of`、`run_code_flavors`、`python_flavor`、`render_value`。
`agent-loop/tool_calls.mbt` 无需调整（不引用守卫、`PostToolDecision::Block` 或
`CodeRunFailedError`）；其余包接口无变化。全量 `moon info` 仍被 `abi/host.mbt` 的
27 个 wasm FFI stub 阻断（既有问题），故按包重生成。`moon fmt` 仅作用于本阶段文件；
`git diff --check` 通过。

## 阶段 6 交付（2026-11-26）

**上游来源**：`1f4cfad656`/`a11de46bfd`/`477ca41b35`/`e530b606e5`/`0e5c4765e6`/
`681d947cad`/`dd54a745a6`/`d17fad9b9e`（输入生命周期与拆除：取消的 `finally` 语义、
lifetime signal、静默拆除顺序）、`e50e24de40`（共享 fork 的 `parentSource` 与父前缀持久化）、
`101f26de4e`（section 准入接入 loop、runtime-context reminder 框架）、
`89e2a525aa`/`b3d4933f39`（移除 `parentAgent` 与注册表运行时 owner/`roots`/`isOwnedBy`）。
该区间其余提交为 release 打包、README/升级文档与 `brandString` 导入形式，无可移植行为。

**采纳的语义**：

1. `ReactLoopAgent::cancel` 先收集队列清理结果，再在 `finally` 语义下记录 cause 并 abort，
   最后才把清理失败抛给调用者：队列写入失败不能阻止已准入工作的取消（`agent.ts:149-157`）。
2. 驱动的 lifetime 用 `CancelSignal` 表达：`end_lifetime()` 由拆除入口在 `cancel` 之前调用，
   `wake_driver` 在 lifetime 结束后直接返回，迟到唤醒不会为正在释放的 Session 开新 turn
   （`agent.ts:233`）。`stop_machine` 按 lifetime → `cancel(Disposed)` → `when_idle` →
   `scope.dispose()` 执行，`cancel` 的拒绝被收集后仍继续释放；同步端口没有可失败的
   `when_idle`/`scope.dispose`，因此只有取消臂需要收集。
3. 系统提示改为经阶段 4 的准入写入：删除 `SystemPromptProjection` 及其
   `SystemPromptCommit`/`SystemPromptDecisionInput`/`SystemPromptIntent`；`step` 在每次模型尝试前
   顺序追加 `entered.assembly.system_updates(!first_attempt)`，不 re-yield；重试只返回压缩要求的
   重建。`assemble_context_for` 现携带 `agent.session`，`abi/state.mbt` 与全部 loop 测试 harness
   调用 `SystemPrompt::register_admission`，未挂载时装配按阶段 4 的显式错误拒绝。
4. `RuntimeContextProjection` 按贡献列表判等并渲染 `<system-reminder>` 框架：首条用介绍句、
   后续用“替换此前版本（含摘要中保留的上下文）”句、清空用包装后的 `CLEARED`；贡献正文按
   `</system-reminder\s*>`（大小写不敏感）转义，记录中的贡献保持字面值；旧的无 form 快照与旧
   清空文案都在下一次不同贡献时重写一次。`project` 不再接收已拼接文本。
5. 共享 fork：`CreateAgentOptions.parent_source`（父 id + `endSeq`）经
   `AgentLoop::create_stored_session` 交给持久化缝的 `ForkParentSource`（含子构造日志）。
   create 之前对仍存活的父 Session 走 `SessionStore::flush` 作为持久化屏障；冷父（不在本 store）
   视为已从存储读入、无需 flush。存储成功后 `stored_count` 置为整段构造日志长度，发布阶段不再
   重复 append 该前缀。
6. agent 包按上游移除 `parent_agent`、注册表 `owner`/`roots`/`isOwnedBy`，
   `AgentRegistry::enter` 只接收 agent；新增 `ParentSource` 值类型，`assemble_context_for`
   携带 Session。
7. 模型投影/收件箱读取改用阶段 3 的 `ProjectionHandle::reader_for`（绑定到 Session、注销后仍可读），
   与上游 `LoopProjections` 的 reader 语义一致；`LoopDeps` 的字段形状保留。

**未采纳的上游用例及原因**：

- `1f4cfad656`/`a11de46bfd` 的 closed admission（`AgentClosedError`、收件箱插入/替换的
  admission 守卫、disposed 激活结算）：区间内 `0e5c4765e6` 又整体删除，最终源码没有这些语义；
  只采纳其存活的 `cancel` `finally` 与拆除收集。
- 异步窗口：创建期间 caller signal 中断、request/prepare 停驻后取消、`whenIdle` 拒绝、
  creation listener 挂起时保留资源：同步端口没有可观测窗口，`when_idle` 是恒等。
- `LlmError.fromFailure`：端口用 `LoopLlmError::CallFailure(failure)` 携带完整失败，
  `turn_end_for` 从同一记录派生，不重建 `LlmError`（该类型未移植）。
- 共享 fork 的后端共享/复制与“drain 活跃父 writer”：`session-persistence` 未移植；端口以
  父 Session 的 `flush` 缝表达屏障，后端行为属宿主（`persistence.mbt` 头部声明该排除）。
- `createAgent`/`resume` 的 `parentAgent` 运行时归属：子代理运行时归属由阶段 9 的
  `subagent` 包承担，上游同区间把该职责移出核心注册表。
- 上游 README/i18n/升级指南与 `package.json`、`brandString`/`import type` 形式：文档与类型
  导入，无运行时行为。

**验收**：`moon check --target wasm-gc` 0 错误、732 警告（与基线相同；新增 `ForkParentSource`
与 `ParentSource` 无告警，删除 `SystemPromptProjection` 家族抵消其 derive 告警）。
聚焦 `moon test --target wasm-gc agent` 67/67、`agent-loop` 241/241（阶段 5 后 235，本阶段
净增 6 条：runtime-context 重写 8 条、准入新增 9 条、fork 2 条、拆除 2 条、取消/迟到唤醒 2 条，
替换/删除旧投影用例后净增 6）；全量 `moon test --target wasm-gc` 1,668/1,668（阶段 5 后 1,657，
净增 11）。按包路径重新生成接口（`moon info -p agent`、`-p agent-loop`）：`agent` 新增
`ParentSource`，`enter` 去掉 owner 参数，删除 `parent_agent`、`AgentRegistry::roots`/
`is_owned_by`；`agent-loop` 新增 `ForkParentSource`、`ReactLoopAgent::end_lifetime`/
`lifetime_ended`，`SessionPersistence::create`/`new` 增加父源参数，
`RuntimeContextProjection::project` 改为只接收贡献列表，删除 `SystemPromptProjection`/
`SystemPromptCommit`/`SystemPromptDecisionInput`/`SystemPromptIntent`。
`moon fmt` 仅作用于本阶段改写的文件；全仓格式化会重排 `abi/*`、`agent/model_selection.mbt`、
`agent-loop/agent.mbt`、`session/session_test.mbt` 等基线未格式化文件，这些纯格式差异已回退。
`git diff --check` 通过。

## 阶段 7 交付（2026-11-26）

**上游来源**：`a0cda70705`（Host 移动改写 `workspace-root/change`）、`ad70a73280`（读取忽略存储的
`working-directory/change`，投影版本升到 3）、`328d6204a8`（收敛为一次目录读取）、`ed30d274f1`
（只有 Host 操作移动工作区，删除 `tool-working-directory`）、`215ed13d0b`（记录规范化项目目录并对齐
恢复锚点）、`45db11970c`（`WorkingDirectoryError` 与目录失败码）、`4e4b4eb9b6`/`27a4010098`
（共享 FS 错误码与 errno 分类）、`5157e3205a`/`fda29f726d`（回答者失败分类与 `PROVIDER_ERROR` 保留
原消息）、`b3d4933f39`（user-questions 改读 Session `origin` 拒绝子代理）、`94ed636380`/`d3da3b7640`
（跳过问题提示）、`da7f9b4c5a`（`permissionPresets.set` 的 Session 资源先于任何写入）、
`dca075e2a2`（普通 user 源逐条上报时区，取消 `rpcId` 前置门）。`eb1713f856`（释放的投影单元保留
最后一行且不再折叠）随阶段 3 已落地，本阶段只以既有实现复核。区间其余提交为 release 打包、
README/i18n、`brandString`/`import type` 形式，以及 UI、sandbox、discovery、liveshare、inherit、
relocate 等服务，无可同步移植的行为。

**采纳的语义**：

1. `workspace-root/change` 是唯一被读入的移动事件：`WorkingDirectoryService::set` 与 `ensure` 的首次记录
   都追加它；`change_event` 指向新名，新增 `legacy_change_event` 只作为被忽略的常量。投影 `apply` 只
   折叠新事件，旧 `working-directory/change` 不改变记录目录，因此带旧事件的 Session 仍从 header 原始项目
   （或部署默认）续跑，而下一次装配的 `Current working directory` 已写明 Host 目录。
2. 投影 `state_version` 由 1 升到上游的 3：版本不匹配的行被 `restore` 判为不可用，`base_seq == 0` 时按
   journal 从 `init` 重折，而不是信任旧行；聚焦用例注入一条 v1 行并断言重折结果与 `ver == 3`。
3. `WorkingDirectoryError` 增加上游三码：`DefaultNotAbsolute`/`EmptyPath` → `WORKING_DIRECTORY_INVALID`，
   `DirectoryMissing` → `WORKING_DIRECTORY_NOT_FOUND`，`Unavailable`/`AgentInactive` →
   `WORKING_DIRECTORY_UNAVAILABLE`；`Fs`/`Canceled`/`Projection`/`Session` 是端口或上游在码表之外抛出的失败，
   `code()` 答 `None`。`set("")` 的文案改为上游的 `path must not be empty`。
4. 恢复锚点对齐上游：`ensure` 找到缺失目录时以 header 原始项目为 path 和 cwd 重新 `directory`，并把
   `missing` 工厂换成 `Unavailable(original, current)`（文案含 `is also unavailable`），两者都不存在时不再
   报 `NOT_FOUND`。
5. `FsSeam` 类型化：三条闭包改为 `Result[_, FsError]`，`FsError` 携带共享 `FS_*` 码与后端消息；
   `fs_error_from_errno` 保留上游 `ENOENT/ENOTDIR → FS_NOT_FOUND`、`EACCES/EPERM →
   FS_PERMISSION_DENIED`、`EISDIR → FS_NOT_REGULAR_FILE`、其余 `FS_IO_ERROR` 的映射与 `cannot <op> "<path>":
   ...` 文案。码表包含本区间新增的 `FS_PATCH_MISMATCH`/`FS_SAME_TARGET`/`FS_ALREADY_EXISTS`，对应的
   patch/delete/move 成员随后端一起省略。
6. `tool-working-directory` 整包删除（源码、测试、接口、`moon.pkg` 依赖边），与上游一致只保留
   host-callable 的 `ensure`/`set`；工作区测试中的工具用例随之删除。
7. user-questions：`assert_live_root` 在精确 live 实例检查后读 `session.header.origin`，`Some(Subagent)` →
   `DELEGATED_CALLER`（上游文案）；回答者 raise 结束链并转为 `PROVIDER_ERROR`，`Failure` 消息原样保留
   （`fda29f726d`），`ProviderError` 不再被当成 decline。`answer` 复用同一道门。
8. `ask_user_question` 描述拼接 `skippedAnswerGuidance`：空 `selected` 且无 `custom` 表示用户跳过，继续而
   不再问、也不当作许可。
9. permission-presets：新增 `PermissionPresetSetRequest` 与 `set_preset`/`set_preset_with_approval`。
   `set_preset` 先用 `request.session_id` 在 session store 定位 live Session（上游由 Session Controller 的
   resolver 命名 `session` 资源），再解析并写入 preset；未知 preset、缺席 Session 与写入失败都答
   `BadRequest`，`code()` 为 `gateway/bad-request`，且在任何写入前拒绝。`set_preset_with_approval`
   对应上游私有 `switchPreset`，让持有 Agent 的调用方把 approval 写入路由到自己的开关（连同其模型可见
   通知）。服务构造新增 `sessions~`。
10. time-context：本区间只取消 `request-zone` 的 `rpcId` 前置门，改为任意 `kind: 'user'` 源的字符串
    `clientTimeZone` 都计入。端口的 `MessageSource::User` 不携带任何字段，seam 本来就接收纯字符串
    reported zones，即该门取消后的契约；无需代码改动，已在包首与偏差表记录。

**未采纳的上游用例及原因**：

- `working-directory/access` waterfall 及其“资源操作占用目录”用例：端口的文件系统与移动都是宿主自持、
  同步的，没有服务侧资源表可守卫，宿主自行协调。
- `a71975faf6`/`b6aa7b437c`/`2c25ae6b23`/`a44727c4e8` 的 relocate/workspace-root 服务面（sandbox、file
  view、discovery、inherit 子目录决策）：这些消费者包未移植；端口的工作区根就是服务记录的目录。
- `ab54c18dd2`/`27a4010098`/`8f798da97d`/`f4a7cdfef5`/`2e06a30f7c` 的 guarded patch/delete/move 与
  locked-move、patch-root 缓存：无后端与消费者；只保留共享错误码。
- `errno.ts` 的“已类型化失败原样返回”与“无字符串 errno 的 defect 原样返回”：端口没有 Node 异常对象，
  分类发生在宿主，`fs_error_from_errno` 只接收 errno 字符串。
- timed 问询窗口、`askTimed`、`userQuestion` 投影与 `pending`/`continue` 语义、`ToolArgsError`/
  `ToolContextUnavailableError` 的 timed 分支：同步端口没有前台等待窗口；被删的阻塞工具本就不产生
  pending 结果。`PROVIDER_ERROR` 的“保留带码 HarnessError”与 `ASK_ABORTED` 分支也没有生产者：回答者
  接缝以 `Error` 表达失败且不带 signal，所有 raise 统一为 `PROVIDER_ERROR`。
- Typert `set` Remote 的 `remoteMethods`/resource 读取器断言、gateway `callResources`、Session Controller
  resolver 与 LiveShare 读写角色注释：网关/Remote 层未移植，`set_preset` 直接承担资源命名。
- time-context 的源级 `clientTimeZone` 读取与 committed-turn `browserTimeZones` 折叠用例：`MessageSource::User`
  是封闭且无字段的，生产中继层不在端口内；seam 已表达取消门之后的契约。
- `eb1713f856` 的两条交互/时间投影用例：阶段 3 的 `session_projection` 已实现“释放单元保留最后一行、
  之后不再折叠”，本阶段未改该包，也未重复移植。
- tmux-context 本区间只有测试的类型导入与 `brandString` 形式变化，无运行时行为。
- README/i18n/`package.json`/`tsconfig.json`：文档与打包清单；README 架构表按计划留到阶段 10。

**验收**：`moon check --target wasm-gc` 0 错误、732 警告（与基线相同：删除 `tool-working-directory` 少
其原有用例告警，新增类型不引入 derive 告警，新增 `Show`/派生取舍逐条核对）。聚焦
`moon test --target wasm-gc -p working-directory` 16/16、`-p interaction` 14/14、`-p context` 4/4；
全量 `moon test --target wasm-gc` 1,678/1,678（阶段 6 后 1,668；工作区净增 6：旧事件 2、v1 重折 1、
错误码 2、errno 1，替换删除的工具用例；交互净增 4：origin/PROVIDER_ERROR 1、描述提示 1、
`set_preset` 2）。按包路径重新生成接口：`working-directory` 新增 `FsError`/`FsErrorCode`/`fs_error`/
`fs_error_code_of`/`fs_error_codes`/`fs_error_from_errno`/`legacy_change_event`/
`working_directory_error_codes`/`WorkingDirectoryError::code` 与 `Unavailable` 臂，
`Fs` 臂与三条 seam 闭包改为 `FsError`；`interaction` 新增 `skipped_answer_guidance`、
`PermissionPresetSetRequest`、`PermissionPresetSetRequest` 版 `set_preset`/`set_preset_with_approval`、
`PermissionError::BadRequest`/`code`、`UserQuestionError::ProviderError`/`DelegatedCaller`，
`PermissionPresetService::new` 增加 `sessions~`；`context` 接口无变化。全量 `moon info` 仍被
`abi/host.mbt` 的 27 个 wasm FFI stub 阻断（既有问题），故按包重生成。`moon fmt` 仅作用于本阶段文件；
`git diff --check` 通过。

## 阶段 8 交付（2026-11-26）

**上游来源**：jobs 侧 `1b2cac01e4`（`JobError` 与封闭失败码）、`09604ac04d`（取消/审批/任务错误契约，
jobs 的 `AbortError` 名）、`c14b6860b4`（注册表拒绝与 job 工具参数错误带码）、`449addf2c9`（缺失 owner
注册表码）、`235be2dd8e`（进程退出码上视图）、`270e7c5a56`（只读工具并行安全：`job_list`）、
`5e7206f6c6`（`brandString` 子路径，仅形式）；skill 侧 `cb046fde2c`（隔离不可读根并发布可用技能）、
`ef0e2b3461`（澄清不完整目录并固定根失败行为）、`5393d6d05b`（`SkillError`）、`4f62401683`（畸形技能名
归 `INVALID_ARGS`；空白 URL 属未移植的 `tool-web`）、`3259436cb1`（provider 读取 `scope` 的类型放宽）、
`d0be6ccd9d`（`excludedSkills` 与 SDK 目录，插件 bundle 配置）。preset 区间内只有 `display.ts` 类型搬家、
loader/Typert/Cordis 4 改名与 `stringifyEntryYaml`；telemetry 只有测试的 `brandString`/`import type`
与 fixture 的根 agent 选择，源码无变化。其余提交为 release 打包、README/i18n、`brandString`/`import type`
形式，无可移植行为。

**采纳的语义**：

1. jobs 拒绝码：`JobsError` 增加 `code()`，映射上游 `JobError` 的
   `JOB_CONTROLLER_UNAVAILABLE`/`JOB_NOT_FOUND`/`JOB_FOREIGN_SESSION`/`JOB_OWNER_NOT_LIVE`/
   `JOB_LIMIT_REACHED`；上游用普通 `Error` 的 kind/label/limit/wait 校验、仍存活删除与日志失败答 `None`。
   `job_error_codes` 保留上游六码表（`JOB_OWNER_REGISTRY_UNAVAILABLE` 无生产者：agent 注册表是端口
   `LocalJobRegistry::new` 的必需参数）。
2. 进程退出码：`JobOutcome.exitCode` 由 `settle` 记入作业记录，`JobView.exitCode` 仅结算后投影；强制结算
   记 `None`。`abi/jobs_wire.mbt` 的 completed/failed 结算现在携带真实退出码，killed 不携带。
3. tool-jobs 参数/错误契约：空 `job_id` 改为 `ToolArgsError(["invalid job_id: ... got \"\""])`
   （`INVALID_ARGS`）；带码的注册表拒绝在工具边界重述为 `HarnessError`（同名码），未带码失败原样透传。
   上游新增的 `timeout_ms` 正数校验随 `wait` 参数一起省略（同步 `job_output` 无等待窗口）。
4. `job_list` 声明 `isConcurrencySafe: true`：列举只读状态快照，不消费输出游标或完成通知；读取/终止工具保持独占。
5. `SkillError`：新增四码封闭 suberror 与 `skill_error_codes`/`code()`/`message()`/`skill_error_info`；
   `list`/`snapshot`/`get` 现在会抛出它（`SkillProviderObservation` 或候选/定义违规、技能体读取失败），
   不再静默丢弃。`ToolArgsError` 与技能错误在 `skill` 工具边界同样重述为 `HarnessError` 以保留码。
6. 目录校验：provider 返回的候选在合并前校验 kebab-case 名、非空描述、provider 归属与有限 rank；
   provider 载入的定义在返回前校验名称与描述（`SKILL_INVALID_DEFINITION`）。字段 `typeof` 分支由类型化
   载荷承担（链级主题 7）。
7. 不可读根隔离：文件系统 provider 逐根捕获失败，保留其它根候选、经可选 `warn` 回调输出上游文案、
   以 `complete = false` 报告；`abi/skills.mbt` 把该回调接到宿主 warning。根内单个技能文件读取失败
   现在中止该根（而不是逐条静默丢弃），下次查询重试。
8. 不完整观测：`SkillProvider` 的 `list` 返回 `SkillProviderObservation`（候选 + `complete`）；显式不完整
   观测仍贡献候选，注册表把完整性与 provider 失败合并进 `SkillCatalogSnapshot.complete`。
9. `SKILL_READ_FAILED`：provider `get` 的 `Err(reason)` 由注册表转为 `SkillError::ReadFailed`（路径取候选
   的 `path`，否则技能名）。端口无 collect 缓存，文件系统读取失败通常在发现阶段表现为“不可读根”；
   该码覆盖“已列出候选、仅载入失败”的 provider（远端/惰性来源）。
10. preset：仅把 `agentPreset` 投影注释对齐上游（子代理恢复独立读取保存的选择），无行为改动。
11. telemetry：复核 coordinator/redaction/seam 与上游最终源码一致，本区间无源码差异。

**未采纳的上游用例及原因**：

- 作业执行宿主、`RandomUUID` 形式与 `JobError` 类名：`jobs-local` 的执行宿主与 `AbortSignal` 未移植；
  端口保持同步状态机与封闭 suberror，`HarnessError` 名承载码（MoonBit 无子类化）。
- `job_output` 的 `wait`/`timeout_ms`/`AbortError` 与待通知退役：同步端口没有前台等待窗口；
  `job_list` 的并发安全是唯一可观测的并行契约。
- `tool:jobs` 系统提示 section 的 `retirement`：端口未注册该 section（提示由宿主装配），且插件 loader/HMR
  未移植，退役文案没有触发者。
- `excludedSkills`：面向插件 bundle/profile 的 Creator 技能裁剪；端口没有 bundle/profile 配置，目录与
  用户 `/name` 调用面属于宿主，排除列表没有生产者。
- 技能目录发布（`SkillCatalogSource` 的 incomplete 文案、恢复重发、digest）：端口目录由宿主从
  `SkillRegistry::list` 组装，没有 session 目录投影；只保留快照 `complete` 与 provider 观测语义。
- skill watcher/office providers/URL 技能、`tool-web` 的空白 URL 校验：这些包或宿主接缝未移植。
- provider 读取 `scope` 的类型放宽：端口 provider 接收 `SkillLookup`，无按作用域缓存或依赖 viewer 的
  provider 消费者。
- preset 的 `mount`/`composeFrom`/`recompose`、`EntryTree.commit`、tool-executor 预设对象保留、
  `readDocument` 的 loader YAML dump：Cordis loader/Typert 未移植，端口按声明表 + 诊断 + 会话绑定实现。
- telemetry 的 OTel SDK 导出、异步结算/`shutdown` 等待：沿用既有偏差（seam 同步、导出归宿主）。

**验收**：`moon check --target wasm-gc` 0 错误、732 警告（与基线相同：新增 `SkillError` 无 derive/Show
告警，`SkillProviderObservation` 不带 derive，三处 `with_*_error` 闭包显式标注 `raise` 消除临时的
deprecated-syntax 告警）。聚焦 `moon test --target wasm-gc`：`-p jobs` 14/14、`-p tool-jobs` 4/4、
`-p skill` 15/15、`-p preset` 7/7、`-p telemetry` 8/8（`tool-skill` 无独立测试目标，加载器工具用例沿用
`skill/skill_test.mbt` 的既有归属）。全量 `moon test --target wasm-gc` 1,686/1,686（阶段 7 后 1,678，
净增 8：jobs 2、skill 6）。按包路径重新生成接口（`moon info -p jobs`/`-p skill`）：`jobs` 新增
`job_error_codes`、`jobs_error_info`、`JobsError::code`、`JobOutcome.exit_code`、`JobView.exit_code`；
`skill` 新增 `skill_error_codes`、`skill_error_info`、`skill_observation`、`SkillProviderObservation`、
`SkillError`（四个臂与 `code`/`message`），变更 `SkillProvider.list`（返回观测）、`filesystem_provider`
（新增可省 `warn`）、`SkillRegistry::list`/`snapshot`/`get`（抛 `SkillError`）；`tool-jobs`、`tool-skill`、
`preset`、`telemetry` 接口无变化。全量 `moon info` 仍被 `abi/host.mbt` 的 27 个 wasm FFI stub 阻断（既有
问题），故按包重生成。`moon fmt` 仅作用于本阶段文件；`abi/*` 的整包重排为基线未格式化差异，已回退，
`git diff --check` 通过。

## 阶段 9 交付（2026-11-26）

**上游来源**：`ff563d07e0`（子代理在创建者 catalog 中命名：catalog v3、`names.ts`、兄弟名预留、
`list_agents` 整棵树展示）、`a4c933ad1f`（名称准入收紧：`lead` 保留、`isAgentName` 词法、
未匹配路径失败、诊断行说明）、`4618fddfb5`（v6 检查点保留无名历史事实）、`d2d79aae65`
（`SubagentError` 封闭码表）、`aa90f0be56`（委托工具把码带到工具结果）。同区间其余提交为
Team/消息面（`sendMessage`/`resolveName`/`wait_agent`/`interrupt_agent`、树内广播）、
激活管理器重写（`manager.ts`、`activation.ts`、容量/结算/排空）、模型与 preset 选择、
`archive-admission`、`structured.ts`、README/i18n/快照，无可同步到现有同步面的行为。

**采纳的语义**：

1. catalog v3：`subagent_catalog_version` 升到 3，`establish_catalog_child` 增加 `name~` 并写入
   `name`；`SubagentCatalogEntry` 增加 `name : String?`；新增 `catalog_names`（名称集合 → 键表）。
   `state_version` 保持 6：旧检查点中的 v0–v2 无名事实照旧折叠，命名只来自新增的 v3 后缀。
   外部执行没有生产者，`external_subagent_catalog_version` 随 `establishExternalCatalogChild`
   一并删除；历史 v2/external 事实仍可折叠与展示。
2. catalog 校验：投影的 `state_schema` 与 `wire.view_schema` 改为手写封闭解码（版本 0–3、
   mode 组合、continuable 必带 label、v3 必带合法 name、未知键拒绝、时间非负整数）。带非法自有
   事实的检查点在 `restore` 时以 `state rejected` 拒绝；wire 仍逐条丢弃无法解码的载荷。
   日志级“重复兄弟名”准入由已移植的 `session_format/v4_admission.mbt` 承担，本包不重复。
3. 命名：新增 `subagent/names.mbt`，`root_agent_name`=`lead`、`^[a-z][a-z0-9-]{0,31}$` 且排除
   `lead`、`join_agent_path` 与兄弟名预留；`is_agent_name` 保持包内（与上游入口只导出
   `ROOT_AGENT_NAME` 一致）。`agentAddress`/`parentAgentPath` 属 manager 的 `namesOf`/发信面，
   端口无消费者，省略。
4. 兄弟名准入：创建前以父 catalog 已提交名称 + 在途预留判重；请求名非法 →
   `INVALID_AGENT_NAME`，重复 → `DUPLICATE_AGENT_NAME`（文案与上游一致，含 JSON 引号）；省略时取
   首个空闲 `agent-N`；预留只在实际准入后登记，失败路径释放，故失败后同名可重试。
5. 深度预算：子深度 = 父 header `delegation_depth` + 1；`maxDepth` 存在且子深度超过时抛
   `DEPTH_EXCEEDED`（`subagent depth N exceeds maxDepth M`）。非法 `maxDepth` 仍按上游
   `TypeError` 语义处理为无码 `InvalidMaxDepth`；`INVALID_DEPTH`（`AgentOptions.subagentDepth`）
   在端口无字段、无生产者。
6. `SubagentError` 封闭码：新增 `code()`、`subagent_error_codes`（上游 35 码全表）与
   `subagent_error_info`；`CreationFailed`/`Session`/`InvalidMaxDepth` 对应上游普通 `Error`/
   `TypeError`，答 `None`。
7. 委托工具错误映射：`subagent` 工具把带码 `SubagentError` 重述为工具结果词汇的
   `HarnessError`（同名码、同文案），无码失败原样透传；新增可选 `name` 参数；声明
   `isConcurrencySafe`。回执仍是 `child_id`（端口无 `send_message` 名称解析）。
8. 树发现：`SubagentRuntime::root_of` 由 header 谱系推导 live 根；`list_descendants` 按父
   catalog 稳定先序展开，产出 `Child`/`Diagnostic` 行（`parentId`、`depth`、`path`）。external
   为叶子；未知模式在有可读会话时记 `unsupported`；会话已释放或投影读取失败记 `unavailable`；
   visited 集合防环。
9. `list_agents`：改为整棵树展示——`lead` 根行 + 可继续后代（one-shot/external 省略），名称为
   根路径或 id，附带 label 描述与 `running/inactive/corrupt/unsupported/unavailable` 状态；
   移除 `scope` 参数、声明并发安全。每行保留 durable id（端口无按名寻址）。

**未采纳的上游用例及原因**：

- Team/异步面：`send_message`、`resolveName`、`namesOf`、`wait_agent`、`interrupt_agent`、
  树内广播、任务板、Typert Remote、容量 `capacityOf`、drain/激活关闭与结算
  （`6e1eebe215` 工厂卸载结算、`d72d80bea7` 共享并发上限）：端口无驻留/执行/收件箱，
  `DRAINING`/`ACTIVATION_*`/`INPUT_CLOSED`/`NOT_*`/`CONTINUATION_*`/`PERSISTENCE_UNAVAILABLE`/
  `CANCELLED` 等码无生产者。
- 模型/preset 选择（`714e2f2fef` 等）：工具面没有 `provider`/`model`/`reasoning_effort`/
  `agent_preset` 参数，端口不装载 preset 组合；`PRESET_*`/`MODEL_*`/`LLM_PROVIDER_NOT_FOUND`
  无生产者。
- `archive-admission`：`workspace/session-activity`、`workspace/session-stop` 与归档祖先的
  pre-step 拒绝依赖未移植的 workspace registry；`a71975faf6` 系列同前。
- `structured.ts` 的 `STRUCTURED_OUTPUT_PENDING_INPUT`：端口无结构化输出运行时。
- 外进程 provider（`INVALID_CWD`/`WORKING_DIRECTORY_UNAVAILABLE`）与 `DUPLICATE_CHILD`：
  端口只有本地 provider，child id 冲突由 Session store 拒绝并归 `CreationFailed`。
- `SESSION_QUERY_*`/`SUBAGENT_CONTROL_*` 与 `corrupt` 分支：端口直接读 live Session 与投影，
  没有 session-query 服务，分支读取失败统一为 `unavailable`。
- 人类署名的委托上下文（`8ca5019928`/`765d0de6fa`）：端口无子代理收件箱与消息源标签。
- 上游回执 `{kind:'activation', name}` 与“自动送达完成通知”的措辞：端口保留 `child_id`
  回执，不承诺未移植的投递面。

**验收**：`moon check --target wasm-gc` 0 错误、732 警告（与基线相同：删除两个无消费者的名称
辅助函数、`SubagentDescendantRow` 不派生 `Eq`/`Debug`、显式 `raise` 标注，抵平新增的 doc 与
重排告警）。聚焦 `moon test --target wasm-gc -p subagent` 11/11（阶段 8 后 5；净增 6：命名
catalog 1、兄弟名准入 1、深度上限 1、错误码 1、树发现 1、检查点校验 1，工具用例替换为树展示
并扩展）；`tool-subagent` 与 `tool-subagent-control` 无独立测试目标（`moon test` 报
`no test entry found`、退出 0），两者的工具行为在 `subagent/subagent_test.mbt` 覆盖（沿用
阶段 8 的 `tool-skill` 归属）。全量 `moon test --target wasm-gc` 1,692/1,692。按包路径重新生成
接口：`subagent` 新增 `root_agent_name`、`subagent_error_codes`、`subagent_error_info`、
`SubagentError::code` 与 `InvalidMaxDepth`/`InvalidAgentName`/`DuplicateAgentName` 臂、
`SubagentActivation.name`、`SubagentCatalogEntry.name`、`SubagentDescendantRow`、
`SubagentRuntime::root_of`/`list_descendants`、`SubagentStartRequest.name`、`establish_catalog_child`
的 `name~`，删除 `external_subagent_catalog_version`；`tool-subagent`、`tool-subagent-control`
接口无变化（工具 schema 属运行期值）。全量 `moon info` 仍被 `abi/host.mbt` 的 27 个 wasm FFI
stub 阻断（既有问题），故按包重生成。`moon fmt` 只作用于本阶段文件，`abi/*`、`agent-loop/agent.mbt`、
`agent/model_selection.mbt`、`session/session_test.mbt` 的基线未格式化重排已回退；`git diff --check`
通过。`docs/porting-deviations.zh-CN.md` 的 subagent 行按本阶段事实更新。

## 阶段 10 交付（2026-11-26）

**ABI 审计**：逐项核对 `abi/*` 与阶段 2–9 的接口/语义变化，结论是不需要扩大 ABI 面：

- 阶段 2/4/6：`SystemPrompt::register_admission` 已在 `build_world` 挂载（未挂载时装配被阶段 4
  显式拒绝），`assemble` 携带 Session；`llm_seam` 的 chunk 词汇与 `live_attempt_push/fed` 契约未变。
- 阶段 5：`ToolGuard`/`PostToolDecision::Block`/`CodeRunErrorCode` 在 ABI 侧无生产者；`PtcCall.mode`
  只由宿主运行时填；`run_code` 固定 `PtcProgramFormat::FunctionBody`，四个格式值的其余三个不面向宿主。
- 阶段 7：`working-directory` 服务未在 ABI 挂载（ABI 的 cwd 来自 Session header，移动由 Host 执行，
  `workspace-root/change` 的读侧语义由宿主承担）；`FsSeam` 的类型化错误不穿过 ABI。
- 阶段 8：`SkillError`/`SkillProviderObservation` 已在 `mount_skills`（`warn=` 接 `emit_warning`、
  `abi_list_skills` 读 `skill_error_info`）中消费；jobs 的 `exit_code` 已由 `jobs_wire` 传入结算。
- 阶段 9：ABI 保留既有的同步一次性子代理实现（`subagent_wire.mbt`）；`subagent` 包的 catalog v3、
  名称准入与树发现不在 ABI 消费面内。

**修复的集成缺陷（2 处）与一次语义对齐（1 处）**：

1. **持久化头部丢 `origin`**：阶段 7 让 user-questions 读 `session.header.origin` 拒绝子代理
   （`DELEGATED_CALLER`），但 ABI 自己的 JSONL 头部既没写也没读该字段，重启后的子代理会被当成根
   调用者。`header_line_to_json`/`stored_header_from_line` 现在按 canonical 记录名读写
   `origin`（值 `subagent`），`delegationDepth`/`parentSession` 不变。
2. **只读豁免表是包级全局**：插件清单的 `readOnly` 工具会 push 进 `local_readonly_tools`（`pub let`
   的进程级数组），同一模块内第二个 harness 实例会继承上一个实例的豁免。改为
   `HostState.readonly_tools`（初值为本地纯读工具），豁免判定抽成纯函数
   `approval_gate_reason(name, policy, exempt_names)`；MCP 代理工具仍不豁免。
3. **宿主交叉改为注入**：见下节的 `HostIo`。

**可测试性与回归覆盖（5 条，`abi/abi_wbtest.mbt`）**：bare/test 构建没有 `host` 导入对象，只要链接
到任一 `extern "wasm"` 导入就无法实例化（实测 `Import #N "host": module is not an object`），因此
阶段 10 把 10 个宿主交叉收进 `HostIo` 记录（emit / llm_request / now_ms / 文件读写 / 列表 / 删除 /
decision / exec）：`abi_init` 注入 `host_io_real()`，`build_world(io, …)` 与全部挂载路径只读记录，
白盒测试注入内存 fake（文件 `Map`、事件数组、可编程 exec 应答）。由此 ABI 全链路（清单挂载、状态
快照、fork、JSONL 持久化、重启恢复）在普通 `moon test` 下可验证，5 条用例分别钉住：

1. **插件清单**：坏条目告警并跳过（文案逐字）、空 markdown 提示不产生条目、缺省 `order`/`entryId`、
   工具与提示段挂载、`abi_status` 的 `pluginTools`/`pluginPromptSections` 报告、
   `readOnly` 进入豁免表而普通插件工具仍需审批（"never" 下不拦）。
2. **MCP 清单与代理**：缺 server / 缺工具名告警、`mcp__<server>__<raw>` 限定名注册、工具 schema
   归一化、代理请求形状（`op=mcp_tool`、server、raw tool、args、cwd）、宿主 `ok:false` 错误透传、
   `mcpTools` 状态报告、MCP 工具不进入豁免表。
3. **fork 纯规则**：默认边界取最近 `turn/end`（包含式）、显式数字边界为包含式 seq、越界/非数字/
   无完成 turn 三种拒绝、行写入按 tap 游标去重且 seq 连续、标题递增规则（ASCII 与全角计数、
   首尾空白、空白标题、非数字计数回落 `" (1)"`）、meta 标题优先于日志标题。
4. **fork 端到端**：活会话（user/message → turn/end → session/title）fork 后标题为 `(1)`、
   `inheritedEvents` 等于 cut；子 JSONL 为「头部 + 连续事件行」，其中构造期 `session/end-seed`
   由 fork 自己写入、标题行由 store tap 追加，两者不重不漏；二次 fork 标题递增到 `(2)`；重启后
   标题与连续 seq 都恢复，且再次恢复只追加一次普通 resume marker（稳定性）。该用例同时钉住阶段 6
   的 seed 语义：普通 fork `isSeeded=true`、`inheritedEventCount=cut`、不写 `parentSession`。
5. **头部 `origin`**：`header_line_to_json`/`stored_header_from_line` 往返保留 `Subagent` 与
   `delegationDepth`，经 JSONL 后端恢复后 `session.header.origin` 仍为 `Subagent`。

**接口生成**：按任务要求把 `moon.mod` 的 `preferred_target` 临时改为 `wasm-gc`，`moon info` 成功
（全仓 633 警告、0 错误——该计数随 target 选择变化，不代表门禁基线），只新增
`abi/pkg.generated.mbti`，其余包接口无变化；随后把 `moon.mod` 恢复为原值（`preferred_target =
"wasm"`）且不提交其改动。生成的接口只列既有 17 个 `abi_*` 导出、`local_readonly_tools` 与两个既有
非 priv 类型（`HostState`/`StoredHeader`，与基线 `missing_priv` 告警一致），与实现一致。

**文档**：`README.md`/`README.en.md` 的上游关系改为 `22ddee37`（0.2.1-rc.3，2026-10-23）→
`4b399c39`（0.2.3-alpha.2，2026-11-22）；删除 `tool-working-directory` 架构行（上游 `ed30d274f1`
已删除该工具，目录移动归 Host）；测试数改为 1,697；文档索引加入本轮同步计划；
`porting-deviations.zh-CN.md` 追加第四轮（本轮）新增偏差一节。

**验收**：`moon check --target wasm-gc` 0 错误、732 警告（与基线相同；`moon fmt` 会把 5 处既有
`{ x }` 简写改写为 `{ x, }` 从而消掉 5 条 `ambiguous_block` 告警，为守住基线与“不回退基线格式”
的要求，这 5 处保持原样，其余本阶段文件按 `moon fmt` 结果提交；`abi/moon.pkg`、
`abi/attachments.mbt`、`abi/skill_catalog.mbt`、`abi/stream.mbt` 的纯格式重排已回退）。全量
`moon test --target wasm-gc` **1,697/1,697**（阶段 9 后 1,692，净增 5 条 ABI 宿主集成回归）。
`git diff --check` 通过；`git status --short` 在阶段提交后为空。

**十阶段提交**（`feature/resovle_dsh_1117`，均未 push）：

| 阶段 | 提交 | 主题 |
| --- | --- | --- |
| 1 | `1cc55fb` | 基线与 Cordis/util 基础层 |
| 2 | `bbf347d` | LLM 词汇与请求语义 |
| 3 | `f060995` | 会话持久化、格式与投影 |
| 4 | `e0c4228` | system-prompt 分段准入 |
| 5 | `dad24fb` | tools 与 PTC schema |
| 6 | `809ee43` | agent 与 agent-loop |
| 7 | `af1e699` | workspace/interaction/context |
| 8 | `ff03e95` | jobs/skill/preset/telemetry |
| 9 | `b0186c5` | subagent 语义 |
| 10 | 本提交 | ABI 集成与文档收尾 |

**剩余排除**：沿用各阶段「未采纳」清单，本轮不新增移植面：`apps/`、`packages/client`、MCP 客户端
本体、cordis loader/HMR、宿主持久化后端与共享 fork 的后端分片、OTel 导出管线、PTC 运行时执行器、
subagent 激活管理器与 Team/消息面、sandbox/discovery/liveshare 等。
