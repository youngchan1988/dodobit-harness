// HarnessClient — the TypeScript interface adapter for the harness host
// service (sdk/CONTRACT.md §2). Thin, faithful HTTP client: every method maps
// one service route, payloads stay JSON-native.

import { HarnessError } from './errors.ts'
import type {
  ClientOptions,
  EndpointProbe,
  McpServerDraft,
  MessagePart,
  ProviderOp,
  SessionLedgerOp,
  SkillDraft,
  UploadOptions,
} from './types.ts'

type Query = Record<string, string | number | undefined>

function searchParams(query: Query | undefined): string {
  if (!query) return ''
  const params = new URLSearchParams()
  for (const [key, value] of Object.entries(query)) {
    if (value === undefined) continue
    params.set(key, String(value))
  }
  const encoded = params.toString()
  return encoded ? `?${encoded}` : ''
}

export class HarnessClient {
  readonly baseUrl: string
  readonly timeoutMs: number
  readonly #fetch: typeof fetch

  constructor(baseUrl: string, options: ClientOptions = {}) {
    this.baseUrl = baseUrl.replace(/\/+$/, '')
    this.timeoutMs = options.timeoutMs ?? 120_000
    this.#fetch = options.fetchImpl ?? fetch.bind(globalThis)
  }

  // --- core request ---------------------------------------------------------

  async #request(
    method: string,
    path: string,
    init: {
      query?: Query
      json?: unknown
      body?: Uint8Array | ArrayBuffer
      contentType?: string
      bytes?: boolean
    } = {},
  ): Promise<unknown> {
    const url = `${this.baseUrl}${path}${searchParams(init.query)}`
    const headers: Record<string, string> = {}
    let body: BodyInit | undefined
    if (init.json !== undefined) {
      headers['content-type'] = 'application/json'
      body = JSON.stringify(init.json)
    } else if (init.body !== undefined) {
      headers['content-type'] = init.contentType ?? 'application/octet-stream'
      body = init.body instanceof Uint8Array
        ? new Uint8Array(init.body) // BodyInit-safe view copy
        : init.body
    }
    let response: Response
    try {
      response = await this.#fetch(url, {
        method,
        headers,
        body,
        signal: AbortSignal.timeout(this.timeoutMs),
      })
    } catch (error) {
      throw new HarnessError(`transport error: ${String((error as Error)?.message ?? error)}`)
    }
    if (init.bytes) {
      if (!response.ok) throw new HarnessError(`http ${response.status}`, response.status)
      return new Uint8Array(await response.arrayBuffer())
    }
    const text = await response.text()
    let envelope: { ok?: boolean; data?: unknown; error?: string } | null = null
    try {
      envelope = text ? (JSON.parse(text) as typeof envelope) : null
    } catch {
      envelope = null
    }
    if (!response.ok) {
      throw new HarnessError(envelope?.error ?? `http ${response.status}`, response.status, envelope?.error)
    }
    if (!envelope || envelope.ok !== true) {
      throw new HarnessError(envelope?.error ?? 'missing envelope', response.status, envelope?.error)
    }
    return envelope.data
  }

  // --- system ---------------------------------------------------------------

  async health(): Promise<Record<string, unknown>> {
    return (await this.#request('GET', '/healthz')) as Record<string, unknown>
  }

  async status(): Promise<unknown> {
    return this.#request('GET', '/api/status')
  }

  async setPolicy(policy: 'ask' | 'never'): Promise<unknown> {
    return this.#request('PUT', '/api/policy', { json: { policy } })
  }

  async answerDecision(id: string, payload: Record<string, unknown>): Promise<unknown> {
    return this.#request('POST', `/api/decisions/${encodeURIComponent(id)}`, { json: payload })
  }

  async restartService(): Promise<unknown> {
    return this.#request('POST', '/api/service/restart')
  }

  async getConfig(): Promise<Record<string, unknown>> {
    return (await this.#request('GET', '/api/config')) as Record<string, unknown>
  }

  async updateConfig(patch: Record<string, unknown>): Promise<unknown> {
    return this.#request('PUT', '/api/config', { json: patch })
  }

  // --- sessions ---------------------------------------------------------------

  async listSessions(): Promise<unknown[]> {
    return (await this.#request('GET', '/api/sessions')) as unknown[]
  }

  async createSession(cwd = ''): Promise<Record<string, unknown>> {
    return (await this.#request('POST', '/api/sessions', { json: { cwd } })) as Record<string, unknown>
  }

  async getSessionEvents(sessionId: string): Promise<unknown[]> {
    return (await this.#request('GET', `/api/sessions/${encodeURIComponent(sessionId)}/events`)) as unknown[]
  }

  async sendMessage(sessionId: string, text: string): Promise<Record<string, unknown>> {
    return (await this.#request('POST', `/api/sessions/${encodeURIComponent(sessionId)}/messages`, {
      json: { text },
    })) as Record<string, unknown>
  }

  async sendMessageParts(
    sessionId: string,
    text: string,
    parts: MessagePart[],
  ): Promise<Record<string, unknown>> {
    return (await this.#request('POST', `/api/sessions/${encodeURIComponent(sessionId)}/messages`, {
      json: { text, parts },
    })) as Record<string, unknown>
  }

  async renameSession(sessionId: string, title: string): Promise<unknown> {
    return this.#request('POST', `/api/sessions/${encodeURIComponent(sessionId)}/rename`, {
      json: { title },
    })
  }

  async compactSession(sessionId: string): Promise<unknown> {
    return this.#request('POST', `/api/sessions/${encodeURIComponent(sessionId)}/compact`)
  }

  async forkSession(sessionId: string, atSeq?: number | null): Promise<Record<string, unknown>> {
    const body: Record<string, unknown> = atSeq === undefined || atSeq === null ? {} : { atSeq }
    return (await this.#request('POST', `/api/sessions/${encodeURIComponent(sessionId)}/fork`, {
      json: body,
    })) as Record<string, unknown>
  }

  async setToolMode(sessionId: string, mode: string): Promise<unknown> {
    return this.#request('POST', `/api/sessions/${encodeURIComponent(sessionId)}/tool-mode`, {
      json: { mode },
    })
  }

  async cancelSession(sessionId: string): Promise<Record<string, unknown>> {
    return (await this.#request('POST', `/api/sessions/${encodeURIComponent(sessionId)}/cancel`, {
      json: {},
    })) as Record<string, unknown>
  }

  async deleteSession(sessionId: string): Promise<unknown> {
    return this.#request('DELETE', `/api/sessions/${encodeURIComponent(sessionId)}`)
  }

  async sessionLedgerOp(sessionId: string, op: SessionLedgerOp): Promise<unknown> {
    return this.#request('POST', `/api/sessions/${encodeURIComponent(sessionId)}/${op}`)
  }

  // --- uploads & references ---------------------------------------------------

  async uploadFile(
    bytes: Uint8Array | ArrayBuffer,
    name: string,
    options: UploadOptions = {},
  ): Promise<Record<string, unknown>> {
    return (await this.#request('POST', '/api/session/uploadFileBinary', {
      query: {
        name,
        sessionId: options.sessionId,
        mediaType: options.mediaType,
      },
      body: bytes,
    })) as Record<string, unknown>
  }

  async getAttachment(attachmentId: string): Promise<Uint8Array> {
    return (await this.#request('GET', `/api/attachments/${encodeURIComponent(attachmentId)}`, {
      bytes: true,
    })) as Uint8Array
  }

  async listReferences(sessionId?: string, query = ''): Promise<unknown[]> {
    return (await this.#request('GET', '/api/references', {
      query: { sessionId, q: query },
    })) as unknown[]
  }

  // --- skills -------------------------------------------------------------------

  async listSkills(sessionId?: string): Promise<unknown[]> {
    return (await this.#request('GET', '/api/skills', { query: { sessionId } })) as unknown[]
  }

  async listManagedSkills(): Promise<Record<string, unknown>> {
    return (await this.#request('GET', '/api/skills/manage')) as Record<string, unknown>
  }

  async createSkill(draft: SkillDraft): Promise<Record<string, unknown>> {
    return (await this.#request('POST', '/api/skills/manage', { json: draft })) as Record<string, unknown>
  }

  async importSkill(path: string): Promise<unknown> {
    return this.#request('POST', '/api/skills/manage/import', { json: { path } })
  }

  async deleteSkill(name: string): Promise<unknown> {
    return this.#request('DELETE', `/api/skills/manage/${encodeURIComponent(name)}`)
  }

  // --- workspaces ---------------------------------------------------------------

  async listWorkspaces(): Promise<unknown> {
    return this.#request('GET', '/api/workspaces')
  }

  async createWorkspace(path: string): Promise<Record<string, unknown>> {
    return (await this.#request('POST', '/api/workspaces', { json: { path } })) as Record<string, unknown>
  }

  async initializeDefaultWorkspaces(): Promise<Record<string, unknown>> {
    return (await this.#request('POST', '/api/workspaces/initialize-default')) as Record<string, unknown>
  }

  async reorderWorkspace(id: string, beforeId?: string | null): Promise<unknown> {
    const body: Record<string, unknown> = { id }
    if (beforeId) body.beforeId = beforeId
    return this.#request('POST', '/api/workspaces/reorder', { json: body })
  }

  async renameWorkspace(id: string, title: string): Promise<unknown> {
    return this.#request('POST', `/api/workspaces/${encodeURIComponent(id)}/rename`, {
      json: { title },
    })
  }

  async insertSessionBefore(
    workspaceId: string,
    sessionId: string,
    beforeSessionId?: string | null,
  ): Promise<unknown> {
    const body: Record<string, unknown> = { sessionId }
    if (beforeSessionId) body.beforeSessionId = beforeSessionId
    return this.#request(
      'POST',
      `/api/workspaces/${encodeURIComponent(workspaceId)}/insert-session`,
      { json: body },
    )
  }

  async deleteWorkspace(id: string): Promise<unknown> {
    return this.#request('DELETE', `/api/workspaces/${encodeURIComponent(id)}`)
  }

  // --- plugins & install jobs -----------------------------------------------------

  async listPlugins(language?: string): Promise<unknown[]> {
    return (await this.#request('GET', '/api/plugins', { query: { language } })) as unknown[]
  }

  async installPlugin(
    spec: string,
    options: { enabled?: boolean; requestId?: string } = {},
  ): Promise<Record<string, unknown>> {
    const body: Record<string, unknown> = { spec }
    if (options.enabled !== undefined) body.enabled = options.enabled
    if (options.requestId !== undefined) body.requestId = options.requestId
    return (await this.#request('POST', '/api/plugins/install', { json: body })) as Record<string, unknown>
  }

  async installStatus(requestId: string): Promise<Record<string, unknown>> {
    return (await this.#request('GET', `/api/plugins/install/${encodeURIComponent(requestId)}`)) as Record<string, unknown>
  }

  async cancelInstall(requestId: string): Promise<Record<string, unknown>> {
    return (await this.#request('POST', '/api/plugins/install/cancel', {
      json: { requestId },
    })) as Record<string, unknown>
  }

  async inspectPlugin(spec: string): Promise<unknown> {
    return this.#request('POST', '/api/plugins/install/inspect', { json: { spec } })
  }

  async listPluginVersions(name: string): Promise<unknown[]> {
    const data = (await this.#request('GET', '/api/plugins/versions', { query: { name } })) as Record<string, unknown>
    return (data.versions as unknown[]) ?? []
  }

  async setPluginEnabled(name: string, enabled: boolean): Promise<unknown> {
    return this.#request(
      'POST',
      `/api/plugins/${encodeURIComponent(name)}/${enabled ? 'enable' : 'disable'}`,
    )
  }

  async setPluginEntryEnabled(name: string, entryId: string, enabled: boolean): Promise<unknown> {
    return this.#request(
      'POST',
      `/api/plugins/${encodeURIComponent(name)}/entries/${encodeURIComponent(entryId)}/${enabled ? 'enable' : 'disable'}`,
    )
  }

  async pluginDetail(name: string, language?: string): Promise<unknown> {
    return this.#request('GET', `/api/plugins/${encodeURIComponent(name)}/detail`, { query: { language } })
  }

  async updatePlugin(name: string, version?: string): Promise<unknown> {
    const body: Record<string, unknown> = {}
    if (version !== undefined) body.version = version
    return this.#request('POST', `/api/plugins/${encodeURIComponent(name)}/update`, { json: body })
  }

  async removePlugin(name: string): Promise<unknown> {
    return this.#request('DELETE', `/api/plugins/${encodeURIComponent(name)}`)
  }

  // --- mcp ------------------------------------------------------------------------

  async listMcpServers(): Promise<{ servers: unknown[] }> {
    return (await this.#request('GET', '/api/mcp')) as { servers: unknown[] }
  }

  async addMcpServer(server: McpServerDraft): Promise<Record<string, unknown>> {
    return (await this.#request('POST', '/api/mcp', { json: server })) as Record<string, unknown>
  }

  async reconnectMcpServer(name: string): Promise<unknown> {
    return this.#request('POST', `/api/mcp/${encodeURIComponent(name)}/reconnect`)
  }

  async removeMcpServer(name: string): Promise<unknown> {
    return this.#request('DELETE', `/api/mcp/${encodeURIComponent(name)}`)
  }

  // --- plugin market ----------------------------------------------------------------

  async listMarketIndexes(language?: string): Promise<{ indexes: unknown[] }> {
    return (await this.#request('GET', '/api/plugin-market/indexes', { query: { language } })) as {
      indexes: unknown[]
    }
  }

  async setMarketIndexes(urls: string[]): Promise<unknown> {
    return this.#request('POST', '/api/plugin-market/indexes', { json: { urls } })
  }

  async searchMarket(url: string, query: string, language?: string): Promise<unknown> {
    const body: Record<string, unknown> = { url, query }
    if (language !== undefined) body.language = language
    return this.#request('POST', '/api/plugin-market/search', { json: body })
  }

  async marketEntryDetail(
    url: string,
    name: string,
    version?: string,
    language?: string,
  ): Promise<unknown> {
    return this.#request('GET', '/api/plugin-market/detail', {
      query: { url, name, version, language },
    })
  }

  // --- providers & endpoint probe -----------------------------------------------------

  async listProviders(): Promise<Record<string, unknown>> {
    return (await this.#request('GET', '/api/providers')) as Record<string, unknown>
  }

  async updateProviders(ops: ProviderOp[]): Promise<Record<string, unknown>> {
    return (await this.#request('PUT', '/api/providers', { json: { ops } })) as Record<string, unknown>
  }

  async activateProvider(route: string, model?: string): Promise<Record<string, unknown>> {
    const body: Record<string, unknown> = { route }
    if (model !== undefined) body.model = model
    return (await this.#request('POST', '/api/providers/activate', { json: body })) as Record<string, unknown>
  }

  async endpointModels(probe: EndpointProbe): Promise<Record<string, unknown>> {
    return (await this.#request('GET', '/api/endpoint/models', {
      query: {
        baseURL: probe.baseURL,
        apiKey: probe.apiKey,
        route: probe.route,
        headers: probe.headers ? JSON.stringify(probe.headers) : undefined,
      },
    })) as Record<string, unknown>
  }
}
