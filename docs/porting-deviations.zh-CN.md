# dodobit-harness 移植偏差总表（链级，按主题去重）

本文件是 DOD-10「后续模块移植」整条链的**遗留不移植项汇总**，供用户最终验收使用。

12 个阶段各自的完整偏差声明散落在对应 issue 的交付评论里（索引见文末），数百条里绝大多数是同一批结构性差异的重复陈述。本文件把它们**合并成链级条目**：一条主题 = 一处「TS 有什么、MoonBit 没有什么、本项目改用什么承接、影响哪个阶段」。单阶段独有的偏差另列一节。

主题与阶段的对应关系取自 DOD-19（阶段 12）门禁评论对 12 个阶段交付评论的逐条核对结论；每条主题下的承接物都给出本仓库内的可核位置。

---

## 一、链级主题

### 1. async / Promise 全面塌缩为同步

**TS**：内核、驱动、注册表、生命周期普遍异步（`async`/`await`、`Promise.withResolvers`、`AbortController`、微任务窗口）。
**MoonBit**：链的既定策略是**同步优先**（DOD-10 已确认的四项决策之一），所以 `serial`/`parallel` 退化为同步串行、`await` 退化为普通调用、`whenIdle` 退化为恒等、`runMaintenance` 内联执行。
**后果**：所有「落在两个 `await` 之间的窗口」的用例无对应物——取消要靠监听器触发才可达，靠时序触发的不可达。
**涉及阶段**：第 3、4、5、9、11、12 阶段（8 个阶段共有，最重复者）。

### 2. `AbortSignal` 删除或降级

**TS**：创建 / 恢复 / 持久化操作都带 `{ signal }`，可以在途中止。
**MoonBit**：选项记录（`CreateAgentOptions`/`ResumeAgentOptions`）不带 signal（第 5 阶段的决定，`agent/agent.mbt` 头部声明）；驱动侧改用自己的 `CancelSignal`（只有 `abort`/`is_aborted`，**没有 reason**，`agent/types.mbt`）。
**后果**：调用方无法中止一次在途的创建；TS 里 signal 携带的取消原因由驱动另行记录。
**涉及阶段**：第 4、5、8、9、11、12 阶段。

### 3. `deepFreeze` / `Object.freeze` 不可复刻

**TS**：`deepFreeze` 冻结派发出去的消息树与请求对象，重建不变量靠 `Object.isFrozen` 判定。
**MoonBit**：**没有对象冻结，也没有可冻结的别名**——`struct` 赋值即拷贝，唯一的共享容器是 `Array`/`Map`，其可变性是容器自身的属性而非派发契约。承接物是**值语义本身**：`util/values.mbt` 提供 `snapshot_json_value`（深拷贝 + 有限数校验 + 环检测），调用方拿到的是独立快照。
**后果**：`request-freeze.spec.ts`、`Object.isFrozen` 相关的守卫在移植中不可表达（属"不可表达"而非"跳过"）。
**涉及阶段**：第 1、2、3、8、9、12 阶段。

### 4. `structuredClone` → `snapshot_json_value` / 值拷贝

**TS**：`structuredClone` 用于把持久化读回的 header、事件等复制成调用方私有副本。
**MoonBit**：`Json` 走第 1 阶段的 `snapshot_json_value`；`SessionHeader` 一类纯值结构体天然是值拷贝，无需克隆。
**涉及阶段**：第 1、3、4、8、9、10 阶段。

### 5. `WeakMap` / `WeakSet` 键 → id 键 `Map`

**TS**：用 `WeakMap`/`WeakSet` 做「已处理对象」的记忆（冻结过的消息、注册过的 hook、去重过的工具）。
**MoonBit**：结构体没有可作键的对象身份，闭包也无法比较，所以凡需要「按对象记忆」的地方一律改为**自增 id 键的 `Map`**：`cordis/events.mbt:70/82` 的 hook id、`agent/events.mbt:130` 的 `AgentHook.id`（`:128` 的注释把理由写出来了："MoonBit cannot compare closures"）、`agent-loop/loop.mbt` 的 `LiveAgentTeardown` 与 `ConfigStartFailedListener`（第 12 阶段新加，取号后用显式 `remove` 撤销）。
**与它相对的不是同一件事**：`agent/registry.mbt:172` 的 `store : Map[SessionId, AgentEntry[V]]` 键是**持久的会话语义身份**，本来就该用 `SessionId`，不是对象身份的替代品；同理 `session_projection` 的注册表按投影 `key` 索引。这些不算本条的实例。
**后果**：不再有 GC 驱动的自动回收，条目靠显式 `remove` 清理。
**涉及阶段**：第 1、2、3、5、8、9、10、12 阶段。其中**在文件头显式声明过这条的只有第 8 阶段**（`tools/registry.mbt:72-78`）；第 5 阶段（`agent/events.mbt`、`agent/agent.mbt`、`agent/types.mbt`）与第 12 阶段是**实现中采用、未在文件头声明**——`agent/events.mbt` 的偏差小节在 `:16-53`，只声明了另外四条，`:128` 是结构体自己的文档注释，不是那条声明。

### 6. MoonBit 字符串序 ≠ JS UTF-16 码元序

**TS**：默认 `sort()` 按 UTF-16 码元比较。
**MoonBit**：内建 `Compare for String` 的序与 JS 不同，因此凡依赖排序稳定性的位置都改成**显式按 UTF-16 码元比较**（`system-prompt/system_prompt_wbtest.mbt` 有专门的用例把这条钉住；`tools/registry.mbt` 的已知工具名排序、`llm/message.mbt` 的截断计数同理）。
**涉及阶段**：第 4、8 阶段（另在第 11、12 阶段被引用）。

### 7. 类型化载荷吃掉运行时的 JSON 形状校验

**TS**：载荷是运行时对象，解码处要逐字段做形状校验（zod / 手写守卫），非法输入在校验层被拒。
**MoonBit**：载荷是类型化 `struct`/`enum`，非法形状在构造处就不成立，因此校验层只剩**类型不能强制的那部分**（非负、有限数、非负零、环、跨字段一致性），其余校验分支在移植中不可达，落在覆盖率盲区里。
**涉及阶段**：第 1、2、3、6、9、12 阶段。

### 8. 未移植的伴随服务

三处「TS 有、本链没有」的服务，各有确定的退化方式：

| TS 服务 | 承接方式 | 影响阶段 |
| --- | --- | --- |
| `dsh-settings` | 不移植；`AgentLoop` 的上限改为单一写者（构造期解析 + 一格的读穿），`settings.spec.ts` 整体排除 | 12 |
| `dsh-session-persistence` | 不移植；按「可选服务缝」承接：`ctx.get('sessionPersistence')` → 返回 `None` 的类型化查找，缺席走与 TS 相同的降级分支，`SessionPersistenceNotFoundError` 在 `agent-loop/persistence.mbt` 同名重声明 | 12 |
| `dsh-invariants` | 不移植；其 `apply`/`install` 管线无对应物，但**检查本身**按纯函数移植（`agent-loop/invariant.mbt:check_loop_request`） | 3、4、5、8、12 |

### 9. `llm-streaming` 是宿主接缝

**TS**：`core/llm` 的 streaming 子系统（adapter 注册、重试策略、`GenerateOptions`、`PreparedLlmCall`、`LlmError`）是内核的一部分，驱动通过 `ctx.llm.stream(request)` 派发。
**MoonBit**：该子系统在任何阶段都不存在（第 1 阶段只取了 `packages/llm/llm` 的词汇子集）。承接物是 `LlmSeam`（`prepare_call` + `stream`），由宿主提供。
**已知的具体降级**（第 12 阶段逐条声明）：`stream` 不携带 signal，TS 适配器可以看到请求对象上的 signal 并放弃在途请求，本移植的 `stream` 一次返回整段 chunk 数组，没有「在途请求」可中止；取消只在调用前后由 `signal_check` 观察。`LoopRequest` 同时丢掉了 `sessionId` 与 `signal`，其中 `sessionId` 由「一个 loop 只驱动一个 `Session`」结构性补回。
**涉及阶段**：第 1、5、11、12 阶段。

### 10. 覆盖率盲区 = 构造上不可达的防御分支

12 个阶段的覆盖率报告里未覆盖的行**全部**是同一类东西：类型系统已经排除的输入、上一条主题 7 描述的运行时校验分支、以及 `ctx.effect` 之类只会在编织前/后失败的兜底臂。没有正常路径缺口。每个阶段交付评论里都给出了自己的未覆盖行数与归属。

---

## 二、只影响单一阶段的偏差（不重复，其余见各阶段交付评论）

- **第 1 阶段**：`JsonValue` 用内建 `Json` 而非移植本地枚举；`walkJsonValue` 只保留类型不能强制的部分。
- **第 2 阶段**：`EventValue` 是封闭枚举而不是开放式联合。
- **第 3 阶段**：`session` 的写入句柄与持久化后端分层，句柄的租约语义属未移植的后端包。
- **第 4 阶段**：`toolOrder` 校验与渲染合并到同一处；zod schema 由显式校验函数替代。
- **第 5 阶段**：`Agent` 是单一 struct（TS 是声明合并的接口）；身份用自增 `Int` 而非对象同一性；`AbortSignal` 从选项记录中删除。
- **第 6 / 7 / 8 阶段**：tools 的四个阶段按「类型层 / PTC schema / 注册表与 scope 消费方 / 执行管线」切分；执行管线的分阶段调度器塌缩为一次 `execute`。
- **第 9 阶段**：工具批次的「并行安全兄弟全部先启动」在同步模型下不可观测，改为按模型顺序依次启动。
- **第 10 阶段**：投影单元的状态是 `Json`，配显式校验器取代 zod schema。
- **第 11 阶段**：`ReactLoopAgent` 与 `Agent` 分离（TS 里前者实现后者）；`inbox` 门面以可 raise 形态交付，绑定留给第 12 阶段。
- **第 12 阶段**：见 `agent-loop/loop.mbt` 与 `agent-loop/agent.mbt` 的文件头；要点同上表第 8、9 条与主题 1、2。

---

## 三、12 个阶段偏差声明的索引

| 阶段 | Issue | 分支 | 偏差声明位置 |
| --- | --- | --- | --- |
| 1 | DOD-20 | `port/shared-base-types` | DOD-20 交付评论 + `util/values.mbt` 文件头 |
| 2 | DOD-11 | `port/session-events` | DOD-11 交付评论 + `session/types.mbt` 文件头 |
| 3 | DOD-12 | `port/session-store` | DOD-12 交付评论 |
| 4 | DOD-13 | `port/system-prompt` | DOD-13 交付评论 + `system-prompt/types.mbt` 文件头 |
| 5 | DOD-17 | `port/agent` | DOD-17 交付评论 + `agent/agent.mbt`、`agent/types.mbt` 文件头（均不含 id 键 `Map` 那条） |
| 6 | DOD-14 | `port/tools-types` | DOD-14 交付评论 |
| 7 | DOD-16 | `port/tools-ptc-schema` | DOD-16 交付评论 |
| 8 | DOD-15 | `port/tools-registry` | DOD-15 交付评论 + `tools/registry.mbt` 文件头 |
| 9 | DOD-21 | `port/tools-execution` | DOD-21 交付评论 + `tools/execution.mbt` 文件头 |
| 10 | DOD-22 | `port/session-projection` | DOD-22 交付评论 + `session_projection/types.mbt` 文件头 |
| 11 | DOD-18 | `port/agent-loop` | DOD-18 交付评论 + `agent-loop/agent.mbt` 文件头 |
| 12 | DOD-19 | `port/agent-loop-driver` | DOD-19 交付评论 + `agent-loop/loop.mbt`、`agent-loop/agent.mbt` 文件头 + `agent-loop/loop_test.mbt` 文件头（逐用例不移植清单） |

链之前的 cordis 内核与 scope 四阶段（DOD-5/6/7/8）的偏差声明在其各自 issue 的交付评论中，主题与上表第 1、3、5 条同类。

---

## 四、第二轮移植（working-directory / telemetry / jobs / preset / skill / interaction / context / subagent）的偏差汇总

8 个新子系统于 2026-10 移植，各自的完整偏差声明在对应包源文件的头部注释里（每文件一节「Deviations from the TS source, all deliberate」）。本节把链级重复的主题与单包独有的要点合并，供验收使用。

### 链级主题的延续（同第一轮）

- **主题 1（async 塌缩为同步）** 影响每一包：`wait`/`askTimed`/`readDocument` 等待类 API 返回当前投影或直接调度；`JobHooks.done` 变为 handle 上的 `settle` 回调；pump 由读取驱动而非定时器；`handoffCursor`/`pending`/`switches` 等并发簿记全部删除。
- **主题 2（AbortSignal 删除）**：`ensure`/`set`/`request`/`ask` 保留 `CancelSignal` 前置检查；无监听/竞速面。
- **主题 5（WeakMap → id 键 Map）**：telemetry 游标、jobs 事件订阅、skill collect 缓存键、tool-jobs kill 表均按 id/值键控。
- **主题 6（UTF-16 序）**：roster 排序、skill 摘要排序、browser-zone 排序显式按码元比较。
- **主题 7（类型化载荷吃掉运行时校验）**：descriptor/catalog/knob 状态的解码保留版本门控与未知字段拒绝，其余形状校验不可达。

### 每包要点（承接物 = 包内文件头）

| 包 | TS 源 | 核心偏差 |
| --- | --- | --- |
| `working-directory` | `packages/session/working-directory`（`tool-working-directory` 已按上游删除） | `dsh-fs` 不移植：`FsSeam`（resolve/stat/process_path 三闭包 + `FsError`/`FS_*` 码 + errno 分类表）+ `memory_fs`；serialize/operations/lifecycle/`working-directory/access` 无同步窗口；assemble 守卫内 ensure 失败降级为告警（waterfall 监听不可 raise）；`workspace-root/change` 为唯一读入的移动事件，`working-directory/change` 只忽略 |
| `telemetry` | `session/session-telemetry` + `session-telemetry-otel` + `telemetry/otel` | OTel SDK 管线为宿主接缝 `SessionLogReporter`；`feedback/committed` 捕获随 dsh-feedback 不移植；shutdown 无 deadline 竞速；redaction waterfall 为包内监听表 |
| `jobs` | `jobs/jobs` + `jobs-local` + `tool-jobs` | 抽象注册表与本地实现合一（无 cordis 服务替换面）；`job_output` 的 wait/steer/pending 撤回不移植；完成通知注入（模型自己 kill 的不通知）；archive-admission 随 dsh-workspace 不移植 |
| `preset` | `preset/agent-preset-registry` | cordis-plugin-loader 不移植：无 mounted tree/generation/bind/composeFrom/acquireScope/compositionInventory；`select` 校验 + 持久 selected 事件；entryListProblem 即激活诊断 |
| `skill` | `skill/skill` + `skill-filesystem` + `tool-skill` | collect 缓存/revision 重试不移植（同步不可失效）；provider 同步 Result 化；watch（chokidar）不移植；frontmatter 为平面标量子集；durable session catalog 不移植 |
| `interaction` | `user-approval` + `user-questions` + `tool-ask-user` + `permission-presets` | timed 问询窗口与其投影不移植；`answer` 用进程内登记表（重启丢失）；`/permission` 命令、settings 默认与 Typert `set` Remote 不移植（`set_preset` 以 `sessionId` 解析 live Session 并按 `gateway/bad-request` 拒绝）；回答者失败统一为 `PROVIDER_ERROR`，子代理按 Session `origin` 拒绝 `DELEGATED_CALLER`；sandbox/mode 事件与词汇落本包 |
| `context` | `time-context` + `tmux-context` | `Intl.DateTimeFormat` → 可替换 formatter（默认 UTC）；浏览器时区恒 missing（无 user-rpc 生产者；上游取消的 `rpcId` 前置门在接缝上本就不存在）；tmux 查询为 `TmuxLocationSource` 接缝（tty 验证归宿主）；shell 执行器不移植 |
| `subagent` | `subagent/subagent` + `subagent-spawn/fork-in-process` + `tool-subagent` + `tool-subagent-control` | 激活管理器塌缩为子会话创建（执行/续期/interrupt/drain/远程面不移植）；`subagent` 工具返回 child_id（不等结果）；模型/preset 选择与 `list_subagent_models` 不移植；`list_agents` 遍历整树枝（`lead` 根行 + 名称/描述/状态，保留 id，无容量）；catalog v3 名称与兄弟名准入随会话落日志；chunked catalog → 平面数组；archive-admission、结构化输出与激活容量不移植 |

### 事件词汇的对齐

所有新事件类型（`workspace-root/change`、`working-directory/change`（只忽略）、`job/registered`、`job/settled`、`agent-preset/selected`、`approval/*`、`sandbox/mode`、`permission/preset`、`subagent/descriptor`、`subagent/catalog`）都以 `SessionEventData::Extension` 落日志，事件名已在 `session/known_event_types.mbt` 的既有词汇表内——与上游生成清单一致，无需改动。

---

## 五、第三轮同步（deepseek-harness 0.2.1-rc.3，2026-11-17 ~ 11-18）

同步基线 `687f282e`（0.2.1-rc.2）→ `22ddee37`（0.2.1-rc.3），计划与逐阶段语义见
`docs/upstream-sync-rc3.zh-CN.md` 与 `docs/upstream-sync-rc3-stages-5-7.zh-CN.md`。
本轮新增的偏差（既有链级主题 1/2/5/6/7 仍全部适用，不重复列出）：

| # | 主题 | TS 有什么 | 本仓承接 | 涉及包 |
| --- | --- | --- | --- | --- |
| 1 | 投影注册的异步激活 | `register()` 返回 Promise，必须 await 后才发布消费者；owner 在 handoff 前卸载则 reject；未观察的拒绝在宏任务后记录日志 | `register` 同步返回 `ProjectionHandle`（`state_of`/`dispose`）；三类异步窗口用例不可表达（`projection_test.mbt` 文件头） | `session_projection` |
| 2 | 执行器插件层 | `ToolExecutor` 服务、`executor.describe/execute`、按 agent 选择执行器、卸载后已接受批次仍结算、`ToolBatchExecutionError` | 不移植：注册表与执行管线保持合一（`ToolRuntime::execute`），批量驱动仍在 `agent-loop/tool_calls.mbt`；`e9784c073b`/`c0661b8408`/`e727a3b161` 的插件生命周期语义无对应物 | `tools`、`agent-loop` |
| 3 | 取消结算应用 `finalizeContent` | 已准入调用在取消时经共享管线结算并应用内容终结器 | 本仓取消通道在 `execute` 之前由 `agent-loop` 写合成结果，不走管线终结器；`activation.spec.ts:93/104/126/141` 四条用例记为不可表达 | `tools` |
| 4 | 工具准入的异步条件 | `when` 可返回 Promise，解析期间注册可能被移除 | `when` 为同步 `-> Bool raise`；「条件求值中途移除注册」用例不可表达（`tool_updates_test.mbt` 注释） | `tools` |
| 5 | `AssembleContext` 暴露 `toolSet` 本体 | 装配上下文携带 `ResolvedToolSet`，监听器可读 | 本仓只暴露 `tool_provider` thunk（返回 `ToolProviderResult`），避免 `tools` ↔ `system-prompt` 循环依赖 | `system-prompt`、`agent-loop` |
| 6 | 持久化 seam 无实时事件监听 | 上游 `session-persistence` 订阅 `session/event`，事件即时落盘 | 不移植该服务；`setup` 之后由 loop 再 flush 一次未存后缀，否则 `setup` 写入的 `model/selection` 不落盘（`agent-loop/loop.mbt`，`persistence_test.mbt` 覆盖） | `agent-loop` |
| 7 | `dsh-util-time` 新包 | 毫秒级 `Duration` span、时区解析 | 不移植（调用方均为未移植的 UI/调度包） | — |
| 8 | Agent 模型选择与 turnBoundary 的注册时机 | `Service.init` 中 await 注册 | 本仓由宿主显式调用安装点（`AgentRegistry::install_turn_boundary`），`AgentLoop` 在构造时安装 | `agent`、`agent-loop` |

### 事件词汇的变化

- 新增持久事件 `model/selection`（数据 `{provider, model, reasoning_effort?}`），上游已在生成清单内；
  本仓按既有做法以 `SessionEventData::Extension` 落日志，`session/known_event_types.mbt` 无需改动。
- `TurnEndReasonMap.error.code` 新增 `TOOL_ACTIVATION_FAILED`（工具条件失败）。

### 行为修正（非偏差，被旧语义掩盖的缺陷）

- 普通 `fork` 不再写 `parent_session`（上游 `b096659245`）。
- v4 关系校验的 delivery marker 当前代判定改为 `seq >= inheritedEventCount`。
- series start 且最新有效节点文本未变时不发 system 事件（保留 provider 前缀缓存，上游 `2676c67f32`）。
- 阶段 7 修正了 7 条断言 rc.3 之前归一化行为的旧用例。

---

## 六、第四轮同步（deepseek-harness 0.2.3-alpha.2，2026-11-26）新增的偏差

计划与逐阶段交付在 `docs/upstream-sync-0.2.3-alpha.2.zh-CN.md`。第一节链级主题 1、2、5、6、7 继续
适用于本轮全部阶段，不重复列出；下表只记本轮**新做下的承接选择**（行为与上游一致的不算偏差）：

| # | 主题 | 上游（TS）有什么 | 本仓承接 | 涉及包 |
| --- | --- | --- | --- | --- |
| 1 | 宿主交叉的注入形态 | 宿主能力由 cordis `ctx` 服务提供，测试直接替换服务 | `abi` 的 10 个 `extern "wasm"` 导入收进 `HostIo` 记录：`abi_init` 注入 `host_io_real()`，`build_world(io, …)` 与全部挂载路径只读该记录。bare/test 构建没有 `host` 导入对象，链接任一导入即无法实例化，这是让 ABI 可测的唯一承接方式 | `abi` |
| 2 | 审批豁免按实例存放 | 审批策略读工具自身的只读元数据 | 本地纯读工具 + 清单 `readOnly` 工具存入 `HostState.readonly_tools`，判定为纯函数 `approval_gate_reason(name, policy, exempt_names)`；不再使用进程级 `pub let local_readonly_tools`（会跨 harness 实例泄漏） | `abi` |
| 3 | 投影句柄显式挂载 | `Service.init` 里 `register` 投影，服务在注册前不可见 | `SystemPrompt::register_admission(registry)` 由宿主显式调用；未挂载时带 Session 的装配返回 `Err` 而不是隐式的 fiber 时序 | `system-prompt`、`abi` |
| 4 | 捕获列表按 Session id 键控 | `WeakMap<Session, …>` 记每会话捕获 | `session_sources` 以 `Session::id` 为键；同一 id 的两个 detached 对象共享捕获列表（窄化） | `system-prompt` |
| 5 | 系统段 order 与损坏索引 | 段 order 是任意数；损坏 `contentIndex` 由运行时校验拒绝 | `SystemPromptSectionKind::Active.order` 为 `Int`；投影 fold 没有 raise 通道，损坏的 `contentIndex` 折叠为空文本 | `system-prompt` |
| 6 | FS 错误类型化 | `dsh-fs` 抛带 `code` 的 `HarnessError` | `FsSeam` 三闭包返回 `Result[_, FsError]`（共享 `FS_*` 码 + errno 分类），`WorkingDirectoryError::code()` 映射上游三码 | `working-directory` |
| 7 | 权限预设的会话解析 | Session Controller 的 resolver 命名 `session` 资源，Typert Remote 读取 | `PermissionPresetSetRequest` 带 `session_id`，服务构造需要 `sessions~`，写入前在 store 定位 live Session，未知会话/preset 一律 `gateway/bad-request` | `interaction` |
| 8 | 同步等待窗口 | `job_output` 可 `wait` + `timeout_ms`；技能 provider 可异步观测 | 同步端口无前台等待：`job_output` 只读当前输出，结算在下一次读取；`SkillProvider.list` 返回 `SkillProviderObservation`（候选 + `complete`），失败以 `SkillError` 四码封闭 | `jobs`、`tool-jobs`、`skill` |
| 9 | 子代理命名与团队面 | catalog v3 名称、兄弟名预留、`send_message`/`wait_agent`/容量/排空 | 名称准入（`^[a-z][a-z0-9-]{0,31}$`、保留 `lead`、兄弟重名拒绝）随 catalog 落日志；没有 Team/消息/容量面，`list_agents` 以整树枝 + durable id 展示；`subagent` 工具回执仍是 `child_id` | `subagent`、`tool-subagent`、`tool-subagent-control` |
| 10 | ABI 子代理仍是一次性同步 | 上游 spawn 返回后在后台执行并异步结算 | ABI 的 `subagent` 工具在父 turn 内同步跑完子 turn 并直接返回文本；子会话带 `origin=subagent`、`delegationDepth=1`，深度 1 即拒绝再派生（本轮未扩面） | `abi` |
