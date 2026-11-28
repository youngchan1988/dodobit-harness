# Harness service adapter contract (all languages)

Every language adapter is a client for the harness host service
(`dodobit-desktop/service/host.mjs`): an HTTP + WebSocket JSON API bound to
`127.0.0.1`. All adapters expose the **same surface** with the **same
semantics**, differing only in language naming conventions. This document is
the single source of truth; the TypeScript adapter (`../typescript/`) is the
reference implementation.

## 1. Transport & envelope

- Base URL: `http://127.0.0.1:<port>`; WebSocket: `ws://127.0.0.1:<port>/ws`.
- JSON request bodies are `application/json`; the binary upload is
  `application/octet-stream`.
- Every JSON response carries the envelope `{ ok: boolean, data?: any,
  error?: string }`.
- Adapter behavior:
  - HTTP 2xx + `ok === true` → success carrying `data`.
  - HTTP 2xx + `ok === false` → failure with `error` (service-level refusal,
    e.g. unknown session), no exception for transport, still an adapter error.
  - Non-2xx → failure with the HTTP status and the envelope `error` (or
    `error: "http <status>"` when the body is not an envelope).
  - Transport failure (connect refused, timeout) → its own error kind.
- Data payloads stay **JSON-native** (objects / maps / dynamic values) — the
  adapters are thin, faithful clients, not ORM layers.

## 2. Method surface

Naming per language: TS `camelCase`, Go `PascalCase` methods on `Client`,
Rust `snake_case`, Dart `camelCase`. `sessionId` is the last path segment,
URL-escaped.

### System

| Method | HTTP | Notes |
|---|---|---|
| `health()` | `GET /healthz` | 503 → adapter failure ("worker not ready"); on 200 the adapter returns the unwrapped status fields (`initialized`, `sessions`, `provider`, `model`, …) |
| `status()` | `GET /api/status` | ABI status envelope |
| `setPolicy(policy)` | `PUT /api/policy` | body `{ policy: "ask"\|"never" }` |
| `getConfig()` | `GET /api/config` | `data` omits secrets, has `hasApiKey` |
| `updateConfig(patch)` | `PUT /api/config` | body = patch (`mode`, `model`, `baseUrl`, `apiKey`, `headers`, `provider`) |
| `restartService()` | `POST /api/service/restart` | 409 `service/busy` while a turn runs |
| `answerDecision(id, payload)` | `POST /api/decisions/:id` | body = the decision payload (`{ action: "allow"\|"reject" }` or `{ answers: [...] }`); 410 when the id is stale |

### Sessions

| Method | HTTP |
|---|---|
| `listSessions()` | `GET /api/sessions` |
| `createSession(cwd?)` | `POST /api/sessions` body `{ cwd }` |
| `getSessionEvents(sessionId)` | `GET /api/sessions/:id/events` |
| `sendMessage(sessionId, text)` | `POST /api/sessions/:id/messages` body `{ text }` |
| `sendMessageParts(sessionId, text, parts)` | same path, body `{ text, parts }`; parts are `{type:"text",text}` \| `{type:"image"\|"file", receiptId}` |
| `renameSession(sessionId, title)` | `POST /api/sessions/:id/rename` body `{ title }` |
| `compactSession(sessionId)` | `POST /api/sessions/:id/compact` |
| `forkSession(sessionId, atSeq?)` | `POST /api/sessions/:id/fork` body `{ atSeq? }` (omit when null) |
| `setToolMode(sessionId, mode)` | `POST /api/sessions/:id/tool-mode` body `{ mode }` | the presentation is a per-session composition choice: re-declaring a different mode on the same session refuses (`ok:false`) — toggle on a fresh session instead |
| `cancelSession(sessionId)` | `POST /api/sessions/:id/cancel` |
| `deleteSession(sessionId)` | `DELETE /api/sessions/:id` |
| `sessionLedgerOp(sessionId, op)` | `POST /api/sessions/:id/:op` for op ∈ `archive\|unarchive\|pin\|unpin` |

### Uploads & references

| Method | HTTP | Notes |
|---|---|---|
| `uploadFile(bytes, name, { sessionId?, mediaType? })` | `POST /api/session/uploadFileBinary?name=&sessionId=&mediaType=` | raw octet-stream body; returns `{ receiptId, attachment }` |
| `getAttachment(attachmentId)` | `GET /api/attachments/:id` | returns raw bytes |
| `listReferences(sessionId?, query?)` | `GET /api/references?sessionId=&q=` | `data` = `[{ path, kind }]` |

### Skills

| Method | HTTP |
|---|---|
| `listSkills(sessionId?)` | `GET /api/skills?sessionId=` |
| `listManagedSkills()` | `GET /api/skills/manage` |
| `createSkill({ name, description, whenToUse?, body? })` | `POST /api/skills/manage` |
| `importSkill(path)` | `POST /api/skills/manage/import` body `{ path }` |
| `deleteSkill(name)` | `DELETE /api/skills/manage/:name` |

### Workspaces

| Method | HTTP |
|---|---|
| `listWorkspaces()` | `GET /api/workspaces` |
| `createWorkspace(path)` | `POST /api/workspaces` body `{ path }` |
| `initializeDefaultWorkspaces()` | `POST /api/workspaces/initialize-default` |
| `reorderWorkspace(id, beforeId?)` | `POST /api/workspaces/reorder` body `{ id, beforeId? }` |
| `renameWorkspace(id, title)` | `POST /api/workspaces/:id/rename` body `{ title }` |
| `insertSessionBefore(workspaceId, sessionId, beforeSessionId?)` | `POST /api/workspaces/:id/insert-session` |
| `deleteWorkspace(id)` | `DELETE /api/workspaces/:id` |

### Plugins & install jobs

| Method | HTTP |
|---|---|
| `listPlugins(language?)` | `GET /api/plugins?language=` |
| `installPlugin(spec, { enabled?, requestId? })` | `POST /api/plugins/install` → `{ requestId, started }` |
| `installStatus(requestId)` | `GET /api/plugins/install/:requestId` |
| `cancelInstall(requestId)` | `POST /api/plugins/install/cancel` body `{ requestId }` |
| `inspectPlugin(spec)` | `POST /api/plugins/install/inspect` body `{ spec }` |
| `listPluginVersions(name)` | `GET /api/plugins/versions?name=` |
| `setPluginEnabled(name, enabled)` | `POST /api/plugins/:name/enable\|disable` |
| `setPluginEntryEnabled(name, entryId, enabled)` | `POST /api/plugins/:name/entries/:entryId/enable\|disable` |
| `pluginDetail(name, language?)` | `GET /api/plugins/:name/detail?language=` |
| `updatePlugin(name, version?)` | `POST /api/plugins/:name/update` body `{ version? }` |
| `removePlugin(name)` | `DELETE /api/plugins/:name` |

### MCP

| Method | HTTP |
|---|---|
| `listMcpServers()` | `GET /api/mcp` |
| `addMcpServer({ name, command, args?, env?, cwd?, enabled? })` | `POST /api/mcp` |
| `reconnectMcpServer(name)` | `POST /api/mcp/:name/reconnect` |
| `removeMcpServer(name)` | `DELETE /api/mcp/:name` |

### Plugin market

| Method | HTTP |
|---|---|
| `listMarketIndexes(language?)` | `GET /api/plugin-market/indexes?language=` |
| `setMarketIndexes(urls)` | `POST /api/plugin-market/indexes` body `{ urls }` |
| `searchMarket(url, query, language?)` | `POST /api/plugin-market/search` body `{ url, query, language? }` |
| `marketEntryDetail(url, name, version?, language?)` | `GET /api/plugin-market/detail?url=&name=&version=&language=` |

### Providers & endpoint probe

| Method | HTTP |
|---|---|
| `listProviders()` | `GET /api/providers` |
| `updateProviders(ops)` | `PUT /api/providers` body `{ ops }` (op ∈ `set\|unset\|set-key\|unset-key`) |
| `activateProvider(route, model?)` | `POST /api/providers/activate` body `{ route, model? }` |
| `endpointModels({ baseURL?, apiKey?, route?, headers? })` | `GET /api/endpoint/models?baseURL=&apiKey=&route=&headers=<json>` |

## 3. WebSocket stream client

`connect(url)` returns a stream object. Frames are JSON objects with a
`type` discriminator:

| Frame | Meaning |
|---|---|
| `hello` | first frame after connect (`{ mode, provider, model }`) |
| `session-event` | `{ sessionId, event }`, `event.type` = `user/message`, `assistant/message`, `turn/start`, `turn/end`, `session/title`, `tool/*`, `compaction/*`, … |
| `agent-notification` | `{ sessionId, notification: { name, frame } }` (`assistant-stream` chunks) |
| `decision-request` | `{ id, kind: "approval"\|"questions", body }` — the agent parks waiting for an answer |
| `workspaces-changed`, `plugins-changed`, `mcp-changed`, `session-deleted`, `plugins-install-state`, `plugins-install-log` | broadcast notices |
| `pong` | reply to a client `{"type":"ping"}` frame |

Stream API: subscribe to frames (callback or iterator), `ping()` resolves on
the matching `pong`, `close()`. Provide a `waitFor(predicate, timeoutMs)`
helper that resolves with the first matching frame or times out.

## 4. Conformance scenario

Each adapter ships a conformance runner that drives a **live host** (mock LLM,
env `HARNESS_SERVICE_URL=http://127.0.0.1:<port>`) through the identical
scenario. Assertions:

1. `health()` ok; `status()` ok.
2. `getConfig()` ok (mock mode); policy toggles `ask → never → ask` ok (final
   `ask` — the decision steps below need the approval gate).
3. WS connect → `hello`; `ping()` → `pong`.
4. `createSession(cwd)` → id; session dir contains a seeded file `notes.txt`.
5. `sendMessage(id, "你好 adapter")` → ok; WS saw `turn/start`, `user/message`,
   `assistant/message` echoing the text, `turn/end`.
6. `uploadFile` (file + 1×1 PNG with `mediaType`) → receipts;
   `sendMessageParts` with image+file parts → ok; durable events carry both
   refs; `getAttachment(imageId)` round-trips the exact bytes.
7. `renameSession(id, "<new title>")` → `listSessions()` shows the title;
   WS saw `session/title`.
8. `setToolMode(id, "ptc")` ok, back to `native`.
9. `listReferences(id, "")` contains `notes.txt`; filtered query narrows.
10. `createSkill` → catalog lists it; `deleteSkill` → gone.
11. Workspaces: create → rename → `insertSessionBefore` → `reorderWorkspace`
    → list shows changes → `deleteWorkspace`.
12. `forkSession(id)` → child session id; child events include the source's
    prefix.
13. Decisions on a **fresh native-mode session** (the ptc presentation never
    reaches `host_echo`; `decision-request` frames carry `sessionId: ""`):
    `sendMessage(id, "/run <text>")` → WS `decision-request`
    (kind approval, `body.toolName === "host_echo"`) → answer `{action:"allow"}`
    → turn completes; repeat with `{action:"reject"}` → turn completes too.
14. Cancel: `sendMessage(id, …)` then `cancelSession(id)` → turn ends with a
    cancelled reason.
15. `deleteSession(id)` → gone from listing; WS `session-deleted`.
16. Listings: `listPlugins()`, `listMcpServers()`, `listMarketIndexes()`,
    `listProviders()`, `listWorkspaces()`, `listSessions()` all ok.
17. Providers: `updateProviders` set/unset a profile → appears/leaves;
    `endpointModels({ baseURL: "http://127.0.0.1:1" })` → failure mentioning
    the unreachable endpoint.
18. `installPlugin`/`addMcpServer` against mocks are unit-test territory (the
    live host has no npm network guarantees); unit tests cover their request
    shapes.

Runner exit code 0 = pass; any failed assertion exits non-zero with the list
of failures on stderr.
