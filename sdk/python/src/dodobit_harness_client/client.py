"""HarnessClient — the Python interface adapter for the harness host service
(sdk/CONTRACT.md §2). Thin, faithful HTTP client: every method maps one
service route, payloads stay JSON-native. HTTP uses the stdlib
(`http.client`); the only runtime dependency is `websocket-client` for the
stream module."""

from __future__ import annotations

import http.client
import json
from typing import Any
from urllib.parse import quote, urlencode, urlsplit

from .errors import HarnessError

#: Query values are stringified; `None` entries are omitted from the URL.
Query = dict[str, str | int | float | None]


class HarnessClient:
    """One Python method per service route (sdk/CONTRACT.md §2).

    Methods return JSON-native payloads (`dict` / `list` / `str` / `int` /
    `float` / `bool` / `None`); `get_attachment` returns raw `bytes`. Any
    failure raises :class:`~dodobit_harness_client.errors.HarnessError`.
    """

    base_url: str
    timeout_s: float

    def __init__(self, base_url: str, timeout_ms: int = 120_000) -> None:
        self.base_url = base_url.rstrip("/")
        # Per-request timeout in seconds (default 120000 ms — a turn can run
        # long).
        self.timeout_s = timeout_ms / 1000.0
        parts = urlsplit(self.base_url)
        if parts.scheme not in ("http", "https") or not parts.hostname:
            raise HarnessError(f"invalid base url: {base_url}")
        self._https = parts.scheme == "https"
        self._host: str = parts.hostname
        self._port = parts.port if parts.port is not None else (443 if self._https else 80)

    # --- core request ---------------------------------------------------------

    @staticmethod
    def _search_params(query: Query | None) -> str:
        """Serialize query entries like URLSearchParams, omitting `None`."""
        if not query:
            return ""
        pairs = [(key, str(value)) for key, value in query.items() if value is not None]
        if not pairs:
            return ""
        return "?" + urlencode(pairs)

    def _request(
        self,
        method: str,
        path: str,
        *,
        query: Query | None = None,
        json_body: Any = None,
        body: bytes | bytearray | None = None,
        content_type: str | None = None,
        want_bytes: bool = False,
    ) -> Any:
        target = path + self._search_params(query)
        headers: dict[str, str] = {}
        payload: bytes | None = None
        if json_body is not None:
            headers["content-type"] = "application/json"
            payload = json.dumps(json_body, ensure_ascii=False).encode("utf-8")
        elif body is not None:
            headers["content-type"] = (
                content_type if content_type is not None else "application/octet-stream"
            )
            payload = bytes(body)
        connection: http.client.HTTPConnection | None = None
        try:
            connection = (
                http.client.HTTPSConnection(self._host, self._port, timeout=self.timeout_s)
                if self._https
                else http.client.HTTPConnection(self._host, self._port, timeout=self.timeout_s)
            )
            connection.request(method, target, body=payload, headers=headers)
            response = connection.getresponse()
            data = response.read()
            status = response.status
        except (OSError, http.client.HTTPException) as error:
            raise HarnessError(f"transport error: {error}") from error
        finally:
            if connection is not None:
                connection.close()
        if want_bytes:
            if not 200 <= status < 300:
                raise HarnessError(f"http {status}", status=status)
            return data
        text = data.decode("utf-8", errors="replace") if data else ""
        envelope: dict[str, Any] | None = None
        if text:
            try:
                parsed = json.loads(text)
            except ValueError:
                parsed = None
            if isinstance(parsed, dict):
                envelope = parsed
        envelope_error = envelope.get("error") if envelope is not None else None
        if not isinstance(envelope_error, str):
            envelope_error = None
        if not 200 <= status < 300:
            raise HarnessError(
                envelope_error if envelope_error is not None else f"http {status}",
                status=status,
                code=envelope_error,
            )
        if envelope is None or envelope.get("ok") is not True:
            raise HarnessError(
                envelope_error if envelope_error is not None else "missing envelope",
                status=status,
                code=envelope_error,
            )
        return envelope.get("data")

    # --- system ---------------------------------------------------------------

    def health(self) -> dict[str, Any]:
        """`GET /healthz` — 200 data carries the unwrapped harness status
        fields (`initialized`, `sessions`, `provider`, `model`, …); 503
        refuses while the worker is not ready."""
        return self._request("GET", "/healthz")

    def status(self) -> Any:
        """`GET /api/status` — ABI status envelope payload."""
        return self._request("GET", "/api/status")

    def set_policy(self, policy: str) -> Any:
        """`PUT /api/policy` — `policy` is `"ask"` or `"never"`."""
        return self._request("PUT", "/api/policy", json_body={"policy": policy})

    def answer_decision(self, id: str, payload: dict[str, Any]) -> Any:
        """`POST /api/decisions/:id` — answer a decision
        (`{action: allow|reject}` or `{answers: [...]}`); 410 when the id is
        stale."""
        return self._request("POST", f"/api/decisions/{quote(id, safe='')}", json_body=payload)

    def restart_service(self) -> Any:
        """`POST /api/service/restart` — 409 `service/busy` while a turn runs."""
        return self._request("POST", "/api/service/restart")

    def get_config(self) -> dict[str, Any]:
        """`GET /api/config` — data omits secrets, has `hasApiKey`."""
        return self._request("GET", "/api/config")

    def update_config(self, patch: dict[str, Any]) -> Any:
        """`PUT /api/config` — body is the patch (`mode`, `model`, `baseUrl`,
        `apiKey`, `headers`, `provider`)."""
        return self._request("PUT", "/api/config", json_body=patch)

    # --- sessions ---------------------------------------------------------------

    def list_sessions(self) -> list[Any]:
        """`GET /api/sessions`."""
        return self._request("GET", "/api/sessions")

    def create_session(self, cwd: str = "") -> dict[str, Any]:
        """`POST /api/sessions` — body `{ cwd }`; data carries `sessionId`."""
        return self._request("POST", "/api/sessions", json_body={"cwd": cwd})

    def get_session_events(self, session_id: str) -> list[Any]:
        """`GET /api/sessions/:id/events` — durable event list."""
        return self._request("GET", f"/api/sessions/{quote(session_id, safe='')}/events")

    def send_message(self, session_id: str, text: str) -> dict[str, Any]:
        """`POST /api/sessions/:id/messages` — body `{ text }`; resolves when
        the whole turn completes."""
        return self._request(
            "POST",
            f"/api/sessions/{quote(session_id, safe='')}/messages",
            json_body={"text": text},
        )

    def send_message_parts(
        self,
        session_id: str,
        text: str,
        parts: list[Any],
    ) -> dict[str, Any]:
        """Same path as :meth:`send_message`, body `{ text, parts }`; parts
        are `{type:"text",text}` or `{type:"image"|"file", receiptId}`."""
        return self._request(
            "POST",
            f"/api/sessions/{quote(session_id, safe='')}/messages",
            json_body={"text": text, "parts": parts},
        )

    def rename_session(self, session_id: str, title: str) -> Any:
        """`POST /api/sessions/:id/rename` — body `{ title }`."""
        return self._request(
            "POST",
            f"/api/sessions/{quote(session_id, safe='')}/rename",
            json_body={"title": title},
        )

    def compact_session(self, session_id: str) -> Any:
        """`POST /api/sessions/:id/compact`."""
        return self._request("POST", f"/api/sessions/{quote(session_id, safe='')}/compact")

    def fork_session(self, session_id: str, at_seq: int | None = None) -> dict[str, Any]:
        """`POST /api/sessions/:id/fork` — body `{ atSeq }` (omitted when
        None); data carries the child `sessionId`."""
        body: dict[str, Any] = {} if at_seq is None else {"atSeq": at_seq}
        return self._request(
            "POST", f"/api/sessions/{quote(session_id, safe='')}/fork", json_body=body
        )

    def set_tool_mode(self, session_id: str, mode: str) -> Any:
        """`POST /api/sessions/:id/tool-mode` — body `{ mode }`.
        Re-declaring a different mode on the same session refuses
        (`ok:false`); toggle on a fresh session instead."""
        return self._request(
            "POST",
            f"/api/sessions/{quote(session_id, safe='')}/tool-mode",
            json_body={"mode": mode},
        )

    def cancel_session(self, session_id: str) -> dict[str, Any]:
        """`POST /api/sessions/:id/cancel` — body `{}`."""
        return self._request(
            "POST", f"/api/sessions/{quote(session_id, safe='')}/cancel", json_body={}
        )

    def delete_session(self, session_id: str) -> Any:
        """`DELETE /api/sessions/:id`."""
        return self._request("DELETE", f"/api/sessions/{quote(session_id, safe='')}")

    def session_ledger_op(self, session_id: str, op: str) -> Any:
        """`POST /api/sessions/:id/:op` for op in `archive|unarchive|pin|unpin`."""
        return self._request("POST", f"/api/sessions/{quote(session_id, safe='')}/{op}")

    # --- uploads & references ---------------------------------------------------

    def upload_file(
        self,
        data: bytes | bytearray,
        name: str,
        session_id: str | None = None,
        media_type: str | None = None,
    ) -> dict[str, Any]:
        """`POST /api/session/uploadFileBinary?name=&sessionId=&mediaType=` —
        raw octet-stream body; data is `{ receiptId, attachment }`."""
        return self._request(
            "POST",
            "/api/session/uploadFileBinary",
            query={"name": name, "sessionId": session_id, "mediaType": media_type},
            body=data,
        )

    def get_attachment(self, attachment_id: str) -> bytes:
        """`GET /api/attachments/:id` — raw bytes."""
        return self._request(
            "GET",
            f"/api/attachments/{quote(attachment_id, safe='')}",
            want_bytes=True,
        )

    def list_references(self, session_id: str | None = None, query: str = "") -> list[Any]:
        """`GET /api/references?sessionId=&q=` — data is `[{ path, kind }]`."""
        return self._request(
            "GET", "/api/references", query={"sessionId": session_id, "q": query}
        )

    # --- skills -------------------------------------------------------------------

    def list_skills(self, session_id: str | None = None) -> list[Any]:
        """`GET /api/skills?sessionId=`."""
        return self._request("GET", "/api/skills", query={"sessionId": session_id})

    def list_managed_skills(self) -> dict[str, Any]:
        """`GET /api/skills/manage`."""
        return self._request("GET", "/api/skills/manage")

    def create_skill(self, draft: dict[str, Any]) -> dict[str, Any]:
        """`POST /api/skills/manage` — draft `{ name, description, whenToUse?,
        body? }` (omit keys instead of passing None, mirroring JSON.stringify)."""
        return self._request("POST", "/api/skills/manage", json_body=draft)

    def import_skill(self, path: str) -> Any:
        """`POST /api/skills/manage/import` — body `{ path }`."""
        return self._request("POST", "/api/skills/manage/import", json_body={"path": path})

    def delete_skill(self, name: str) -> Any:
        """`DELETE /api/skills/manage/:name`."""
        return self._request("DELETE", f"/api/skills/manage/{quote(name, safe='')}")

    # --- workspaces ---------------------------------------------------------------

    def list_workspaces(self) -> Any:
        """`GET /api/workspaces`."""
        return self._request("GET", "/api/workspaces")

    def create_workspace(self, path: str) -> dict[str, Any]:
        """`POST /api/workspaces` — body `{ path }`; data has `workspace.id`."""
        return self._request("POST", "/api/workspaces", json_body={"path": path})

    def initialize_default_workspaces(self) -> dict[str, Any]:
        """`POST /api/workspaces/initialize-default`."""
        return self._request("POST", "/api/workspaces/initialize-default")

    def reorder_workspace(self, id: str, before_id: str | None = None) -> Any:
        """`POST /api/workspaces/reorder` — body `{ id, beforeId? }` (omitted
        when None/empty)."""
        body: dict[str, Any] = {"id": id}
        if before_id:
            body["beforeId"] = before_id
        return self._request("POST", "/api/workspaces/reorder", json_body=body)

    def rename_workspace(self, id: str, title: str) -> Any:
        """`POST /api/workspaces/:id/rename` — body `{ title }`."""
        return self._request(
            "POST", f"/api/workspaces/{quote(id, safe='')}/rename", json_body={"title": title}
        )

    def insert_session_before(
        self,
        workspace_id: str,
        session_id: str,
        before_session_id: str | None = None,
    ) -> Any:
        """`POST /api/workspaces/:id/insert-session` — body `{ sessionId,
        beforeSessionId? }` (omitted when None/empty)."""
        body: dict[str, Any] = {"sessionId": session_id}
        if before_session_id:
            body["beforeSessionId"] = before_session_id
        return self._request(
            "POST",
            f"/api/workspaces/{quote(workspace_id, safe='')}/insert-session",
            json_body=body,
        )

    def delete_workspace(self, id: str) -> Any:
        """`DELETE /api/workspaces/:id`."""
        return self._request("DELETE", f"/api/workspaces/{quote(id, safe='')}")

    # --- plugins & install jobs -----------------------------------------------------

    def list_plugins(self, language: str | None = None) -> list[Any]:
        """`GET /api/plugins?language=`."""
        return self._request("GET", "/api/plugins", query={"language": language})

    def install_plugin(
        self,
        spec: str,
        enabled: bool | None = None,
        request_id: str | None = None,
    ) -> dict[str, Any]:
        """`POST /api/plugins/install` — body `{ spec, enabled?, requestId? }`;
        data is `{ requestId, started }`."""
        body: dict[str, Any] = {"spec": spec}
        if enabled is not None:
            body["enabled"] = enabled
        if request_id is not None:
            body["requestId"] = request_id
        return self._request("POST", "/api/plugins/install", json_body=body)

    def install_status(self, request_id: str) -> dict[str, Any]:
        """`GET /api/plugins/install/:requestId`."""
        return self._request(
            "GET", f"/api/plugins/install/{quote(request_id, safe='')}"
        )

    def cancel_install(self, request_id: str) -> dict[str, Any]:
        """`POST /api/plugins/install/cancel` — body `{ requestId }`."""
        return self._request(
            "POST", "/api/plugins/install/cancel", json_body={"requestId": request_id}
        )

    def inspect_plugin(self, spec: str) -> Any:
        """`POST /api/plugins/install/inspect` — body `{ spec }`."""
        return self._request("POST", "/api/plugins/install/inspect", json_body={"spec": spec})

    def list_plugin_versions(self, name: str) -> list[Any]:
        """`GET /api/plugins/versions?name=` — data.versions, or `[]` when
        absent."""
        data = self._request("GET", "/api/plugins/versions", query={"name": name})
        versions = data.get("versions") if isinstance(data, dict) else None
        return versions if isinstance(versions, list) else []

    def set_plugin_enabled(self, name: str, enabled: bool) -> Any:
        """`POST /api/plugins/:name/enable|disable`."""
        return self._request(
            "POST",
            f"/api/plugins/{quote(name, safe='')}/{'enable' if enabled else 'disable'}",
        )

    def set_plugin_entry_enabled(self, name: str, entry_id: str, enabled: bool) -> Any:
        """`POST /api/plugins/:name/entries/:entryId/enable|disable`."""
        return self._request(
            "POST",
            f"/api/plugins/{quote(name, safe='')}/entries/{quote(entry_id, safe='')}/"
            f"{'enable' if enabled else 'disable'}",
        )

    def plugin_detail(self, name: str, language: str | None = None) -> Any:
        """`GET /api/plugins/:name/detail?language=`."""
        return self._request(
            "GET",
            f"/api/plugins/{quote(name, safe='')}/detail",
            query={"language": language},
        )

    def update_plugin(self, name: str, version: str | None = None) -> Any:
        """`POST /api/plugins/:name/update` — body `{ version? }` (omitted
        when None)."""
        body: dict[str, Any] = {} if version is None else {"version": version}
        return self._request(
            "POST", f"/api/plugins/{quote(name, safe='')}/update", json_body=body
        )

    def remove_plugin(self, name: str) -> Any:
        """`DELETE /api/plugins/:name`."""
        return self._request("DELETE", f"/api/plugins/{quote(name, safe='')}")

    # --- mcp ------------------------------------------------------------------------

    def list_mcp_servers(self) -> dict[str, Any]:
        """`GET /api/mcp` — data has `servers`."""
        return self._request("GET", "/api/mcp")

    def add_mcp_server(self, server: dict[str, Any]) -> dict[str, Any]:
        """`POST /api/mcp` — draft `{ name, command, args?, env?, cwd?,
        enabled? }` (omit keys instead of passing None)."""
        return self._request("POST", "/api/mcp", json_body=server)

    def reconnect_mcp_server(self, name: str) -> Any:
        """`POST /api/mcp/:name/reconnect`."""
        return self._request("POST", f"/api/mcp/{quote(name, safe='')}/reconnect")

    def remove_mcp_server(self, name: str) -> Any:
        """`DELETE /api/mcp/:name`."""
        return self._request("DELETE", f"/api/mcp/{quote(name, safe='')}")

    # --- plugin market ----------------------------------------------------------------

    def list_market_indexes(self, language: str | None = None) -> dict[str, Any]:
        """`GET /api/plugin-market/indexes?language=` — data has `indexes`."""
        return self._request(
            "GET", "/api/plugin-market/indexes", query={"language": language}
        )

    def set_market_indexes(self, urls: list[str]) -> Any:
        """`POST /api/plugin-market/indexes` — body `{ urls }`."""
        return self._request("POST", "/api/plugin-market/indexes", json_body={"urls": urls})

    def search_market(self, url: str, query: str, language: str | None = None) -> Any:
        """`POST /api/plugin-market/search` — body `{ url, query, language? }`."""
        body: dict[str, Any] = {"url": url, "query": query}
        if language is not None:
            body["language"] = language
        return self._request("POST", "/api/plugin-market/search", json_body=body)

    def market_entry_detail(
        self,
        url: str,
        name: str,
        version: str | None = None,
        language: str | None = None,
    ) -> Any:
        """`GET /api/plugin-market/detail?url=&name=&version=&language=`."""
        return self._request(
            "GET",
            "/api/plugin-market/detail",
            query={"url": url, "name": name, "version": version, "language": language},
        )

    # --- providers & endpoint probe -----------------------------------------------------

    def list_providers(self) -> dict[str, Any]:
        """`GET /api/providers` — data has `providers`."""
        return self._request("GET", "/api/providers")

    def update_providers(self, ops: list[Any]) -> dict[str, Any]:
        """`PUT /api/providers` — body `{ ops }`, op in
        `set|unset|set-key|unset-key`."""
        return self._request("PUT", "/api/providers", json_body={"ops": ops})

    def activate_provider(self, route: str, model: str | None = None) -> dict[str, Any]:
        """`POST /api/providers/activate` — body `{ route, model? }`."""
        body: dict[str, Any] = {"route": route}
        if model is not None:
            body["model"] = model
        return self._request("POST", "/api/providers/activate", json_body=body)

    def endpoint_models(self, probe: dict[str, Any]) -> dict[str, Any]:
        """`GET /api/endpoint/models?baseURL=&apiKey=&route=&headers=<json>`."""
        headers = probe.get("headers")
        return self._request(
            "GET",
            "/api/endpoint/models",
            query={
                "baseURL": probe.get("baseURL"),
                "apiKey": probe.get("apiKey"),
                "route": probe.get("route"),
                "headers": json.dumps(headers) if headers else None,
            },
        )
