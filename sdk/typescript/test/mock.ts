// Minimal in-process mock of the harness host for adapter unit tests.

import http from 'node:http'

export type RecordedRequest = {
  method: string
  url: string
  path: string
  query: URLSearchParams
  headers: http.IncomingHttpHeaders
  body: Buffer
}

export type MockReply =
  | { status: number; json: unknown }
  | { status: number; bytes: Buffer }

export type MockServer = {
  baseUrl: string
  requests: RecordedRequest[]
  close: () => Promise<void>
}

/// Start a mock service. `route(method, path)` maps a request to a canned
/// reply; unmatched requests answer 404 with the standard no-route envelope.
export async function startMock(
  route: (method: string, path: string, request: RecordedRequest) => MockReply | undefined,
): Promise<MockServer> {
  const requests: RecordedRequest[] = []
  const server = http.createServer((req, res) => {
    const chunks: Buffer[] = []
    req.on('data', (chunk: Buffer) => chunks.push(chunk))
    req.on('end', () => {
      const url = new URL(req.url ?? '/', 'http://127.0.0.1')
      const request: RecordedRequest = {
        method: req.method ?? 'GET',
        url: req.url ?? '/',
        path: url.pathname,
        query: url.searchParams,
        headers: req.headers,
        body: Buffer.concat(chunks),
      }
      requests.push(request)
      const reply = route(request.method, request.path, request)
      if (!reply) {
        res.writeHead(404, { 'content-type': 'application/json' })
        res.end(JSON.stringify({ ok: false, error: `no route: ${request.method} ${request.path}` }))
        return
      }
      res.writeHead(reply.status, { 'content-type': 'application/json' })
      if ('bytes' in reply) res.end(reply.bytes)
      else res.end(JSON.stringify(reply.json))
    })
  })
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve))
  const address = server.address()
  const port = typeof address === 'object' && address ? address.port : 0
  return {
    baseUrl: `http://127.0.0.1:${port}`,
    requests,
    close: () => new Promise((resolve) => server.close(() => resolve())),
  }
}
