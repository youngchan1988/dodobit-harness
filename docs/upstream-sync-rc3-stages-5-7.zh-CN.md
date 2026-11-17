# rc.3 同步：阶段 5–7 语义清单（供 worker 使用）

本文件是 `upstream-sync-rc3.zh-CN.md` 的附录，记录阶段 5–7 上游改动的逐条语义，
避免 worker 只读 diff 结构而漏掉行为。所有行号/提交号均指上游
`687f282e8625c6b8d11ff58211a90524be2e4317..22ddee3792402c3e70ec5f86a63c3e3e895a2f60`。

## 阶段 5：tools + PTC

### 5.1 条件工具准入（`9d0c97b9d2`）

- `ctx.tools.register(definition, { when })`：`when(context) -> Bool`（同步；上游允许 Promise，本仓同步）。
  `context` = `{ agent, modelSelection, signal }`。缺省即启用。
- `ToolsService.resolve({ agent, modelSelection, signal }) -> ResolvedToolSet`：
  在**每个步骤提案**时解析一次（提示装配之前、`agent/pre-step` 之前），结果覆盖该步骤的声明、Native 派发、
  PTC 绑定与嵌套调用。
- `ResolvedToolSet`：
  - `dispose()`：步骤结束（含拒绝、失败、无步骤打开）后关闭准入，永久失效。
  - `view(scope)`：只返回**仍在原作用域可见**的注册；注册在解析后被移除/替换 → 该调用 `UNKNOWN_TOOL`。
  - 不存在的工具 → `UNKNOWN_TOOL`（不是 `ToolNotFoundError` 之外的其它码）。
  - 同一名字的新注册不得替代已准入的旧注册（旧 set 仍按旧注册解析；旧注册已移除则 UNKNOWN）。
  - 作用域限制（`restrict`/解除）实时影响 view（限制生效期间不可用，解除后恢复）。
  - 条件为 false：从声明与派发中同时移除。
- 条件抛错 → `ToolActivationError`，code `TOOL_ACTIVATION_FAILED`，外层 turn end 的 error code 用它。
- 绑定参考用例：`packages/core/tools/tests/activation.spec.ts`（6 条），
  agent-loop 侧在阶段 7 接 `toolSet`。
- `system-prompt` 的 `AssembleContext` 新增 `toolSet?`；`ToolsService.schemas(agent, toolSet?)` 只列出准入集合。
- 取消的已准入调用经取消通道结算，并应用 `finalizeContent`（`47b6867566`）；
  wrapper 在取消点返回成功也判 `ABORTED_BEFORE_DISPATCH`。
- `projectToolSchema(definition, detachParameters)`：剥离执行/呈现回调，输出 `{name, description, parameters, deferLoading?}`；
  `parameters` 需要 lossless JSON（`schema.ts` 新增）。

### 5.2 执行器分离（`455686626d`，架构性）

上游把 `ToolRuntime` 拆成「注册表 + 可插拔 `ToolExecutor`」，并把共享管线抽到 `pipeline.ts`
（`ToolExecutionPipeline.prepare/dispatch/settle`）、批执行抽到 `batch.ts`（`executeToolBatch`）、
契约抽到 `contracts.ts`、事件表抽到 `events.ts`。

**本仓决定（保持既有架构）**：不移植执行器插件层（无 `ToolExecutor` 服务、无 executor 选择/卸载语义）。
现有 `ToolRuntime::execute` 保持「注册表 + 执行管线合一」，但必须接受 `ResolvedToolSet?` 并按其 view 派发；
批量驱动仍由 `agent-loop/tool_calls.mbt` 负责。上游依赖 executor 卸载的用例（accepted batch settles through provider）
无对应物，记为偏差。

### 5.3 PTC 迁移（同一重构）

`tools/src/ptc.ts` 迁到 `packages/core/tool-executor-ptc/src/ptc.ts`，schema 文本与 flavor 表基本不变；
变化都在「运行时/管线依赖」。本仓 `tools/ptc_schema.mbt` 是纯 schema 半部（无 runtime），
只需核对 flavor 表、`run_code` 描述、参数 schema 与上游新位置一致；`PtcRuntimeSeam` 保持不变。
PTC 执行器仍不移植（既有偏差）。

## 阶段 6：agent

### 6.1 模型选择归属 Agent（`a9c006f9c3`、`e39b5f58c2`、`8151a0271d`、`6f6aeff14d`）

- `Agent` 新增 `model : Model`；`Model` 接口：`current() -> ModelSelection?`、`select(ModelSelection)`。
- `AgentModel`（`agent/model-selection.ts:110-131`）：
  - `current()`：先读投影 `pending ?? lastUsed`；都没有则用 `AgentOptions.provider/model/reasoningEffort` 回退。
  - `select()`：与已记录值相同则无操作；否则 `session.append('model/selection', ...)`；选项回退值也记录。
- 持久投影 `modelSelectionProjectionDefinition`：key `modelSelection`，**stateVersion 3**，状态
  `{ lastUsed: ModelSelection|null, pending: ModelSelection|null }`：
  - `model/selection` → `pending = data`（相同则原状态）。
  - `request/header` → `lastUsed = selectionOfHeader(header)`（header 的 `adapterDefaults.reasoningEffort === true` 时省略 effort）；
    `pending` 与 lastUsed 相同则清空。
  - wire 视图 `{ lastUsed, next: pending ?? lastUsed }`。
- `agent/pre-step` 载荷新增 `modelSelection`（步骤捕获值，重试沿用）；`installModelSelection` 只保留这一个监听：
  仅当 step 的固定路由与上一条 `request/header` 路由不同才追加 model-switch notice；不再改写
  `system-prompt/assemble` 的 variables、不再挂 `agent/request`。`agent/request` 标记 deprecated。
- `AgentOptions.reasoningEffort` 可为 live accessor；步骤准备时捕获。
- `AgentRegistry` 注入 `sessionProjections`，在 `Service.init` 中注册 `turnBoundaryProjectionDefinition`
  （从 agent-loop 移到 agent 包，stateVersion 2 不变），暴露 `turnBoundaryOf(session)`；
  AgentLoop 通过该 handle 读 turn boundary。
- `types.ts`：`ModelSelection`、`ModelSelectionProjection`、`model/selection` 事件声明。
- 参考用例：`packages/core/agent/tests/model-selection.spec.ts`（含默认值显式选择 `8151a0271d`：
  显式选择与部署默认相同时也必须持久化）。

## 阶段 7：agent-loop

### 7.1 统一初始化（`bf4ab8be26`）

`prepare()` + 两条发布路径合并为 `initializeAgent()`：
1. 取得/构造 Session 与写句柄；
2. `enter` 进 store；
3. 完成 `session/created` 宣告（此时 Session 可接受实时事件）；
4. 等待 `setup`，执行其同步 `commit()`；
5. 注册 Agent → `agent/created`。

失败回滚：清理 scope 与写句柄，但**已提交的 Session 事件保留**，恢复时保留 pending inbox 输入。
`CreateAgentOptions/ResumeAgentOptions` 文档同步（阶段 2 已把写入门禁补齐）。
参考用例：`tests/agent.spec.ts`、`tests/agent-initiator.spec.ts`、`tests/resume.spec.ts`。

### 7.2 模型选择接线

- `AgentLoop` 在 `Service.init` 注册 `modelSelectionProjectionDefinition`（来自 agent 包）与 inbox 投影的
  handle，不再用旧的 `stateOf(session, key)`；`ReactLoopInbox` 改为接收 `readState: () -> InboxState`。
- systemPrompt 变量 `provider`/`model` 优先读 `context.modelSelection`。
- 配置启动/resume 的 agent：`setup` 中调用 `applyConfiguredRoute(agent, options)`——把配置 route 记成
  Session 的 model selection；缺 effort 时继承同路由旧选择的 effort。
- 步骤准备捕获 `agent.model.current()`；没有选择则报错（提示设置 options 或记录选择）。

### 7.3 series-start 前缀（`2676c67f32`）

`SystemPromptProjection`：series start **只有**在最新有效节点文本与本次渲染不同时，才把文本搬回 node 0；
文本相同则不发任何 system 事件（保留 provider 前缀缓存）。其余（incapable route、空渲染）仍归一化。
参考用例：`tests/system-prompt-projection.spec.ts`、`tests/system-prompt-admission.spec.ts`。

### 7.4 请求路由拒绝识别（`b015d18e81`）

`agent/request` 试图改 provider/model 时，错误信息带上 agent id、提议路由、已固定路由，并提示
`use recordModelSelection() before step preparation`。

### 7.5 条件工具接线（`9d0c97b9d2`）

- 步骤准备：`tools.resolve(...)` → 传给 `systemPrompt.assemble({..., toolSet})`；
  拒绝/异常/无步骤 → `toolSet.dispose()`；`PreparedStep` 携带 `toolSet`；
  步骤结束（`step/end` 后）再 dispose。
- `executeToolCalls(...)` 新增 `toolSet` 参数并透传到每次 `tools.execute`。
- 失败步的 turn end：`ToolActivationError` 保留 `TOOL_ACTIVATION_FAILED` code，其余仍 `UNKNOWN`。
- 参考用例：`tests/agent.spec.ts`、`tests/tool-executors.spec.ts`、`tests/tool-calls.spec.ts`。

### 7.6 其它

- `runtime-context.ts` 文档措辞（series 语义）与阶段 7.3 一致。
- `inbox.ts`：私有 `current()` 删除，改由构造注入读取函数；行为不变。

## 验证口径

所有阶段：`moon check --target wasm-gc` 0 错误、`moon test --target wasm-gc` 全绿、
`moon info && moon fmt` 后检查 `.mbti` diff。裸 `moon check`/`moon test` 因 `abi/host.mbt`
既有 27 个 wasm FFI stub 错误失败，不是回归，也不要为了让裸目标通过去改 abi。
