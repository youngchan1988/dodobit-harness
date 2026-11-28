# @dodobit/harness-client (TypeScript)

Reference interface adapter for the dodobit harness host service — see
[`../CONTRACT.md`](../CONTRACT.md) for the shared surface and semantics.
Zero runtime dependencies: global `fetch` + native `WebSocket` (Node ≥ 22,
modern browsers). Sources are plain TypeScript runnable by Node's type
stripping (`node src/index.ts` style imports with `.ts` extensions).

```ts
import { HarnessClient, HarnessStream } from '@dodobit/harness-client'

const client = new HarnessClient('http://127.0.0.1:31080')
const created = await client.createSession('/path/to/project') // { sessionId: ... }
await client.sendMessage(created.sessionId as string, '你好')

const stream = await HarnessStream.connect('ws://127.0.0.1:31080/ws')
await stream.waitFor((frame) => frame.type === 'session-event' && (frame.event as any)?.type === 'assistant/message', 10_000)
```

All methods throw `HarnessError` (`status`, `code`) on failure — envelope
`ok:false`, non-2xx responses, and transport errors alike.

## Test

```bash
npm test                                   # unit tests against an in-process mock
HARNESS_SERVICE_URL=http://127.0.0.1:<port> node conformance.ts   # live-service scenario
```

Layout: `src/client.ts` (HTTP), `src/stream.ts` (WS), `src/errors.ts`,
`src/types.ts`, `test/unit.test.ts`, `conformance.ts`.
