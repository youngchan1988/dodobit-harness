"""Adapter unit tests: envelope handling, error mapping, and per-method HTTP
shapes against an in-process mock (sdk/CONTRACT.md §1–2). Mirrors
sdk/typescript/test/unit.test.ts case for case."""

from __future__ import annotations

import json
import sys
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from dodobit_harness_client import HarnessClient, HarnessError

# --- mock service -------------------------------------------------------------

#: route(method, path, request) -> canned reply dict (`{"status", "json"}` or
#: `{"status", "bytes"}`), or None for the 404 no-route envelope.
RouteFn = Callable[[str, str, "RecordedRequest"], dict[str, Any] | None]


class RecordedRequest:
    def __init__(
        self,
        method: str,
        url: str,
        path: str,
        query: dict[str, list[str]],
        headers: dict[str, str],
        body: bytes,
    ) -> None:
        self.method = method
        self.url = url
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body


def envelope(data: Any) -> dict[str, Any]:
    return {"status": 200, "json": {"ok": True, "data": data}}


def _send_json(handler: BaseHTTPRequestHandler, status: int, payload: Any) -> None:
    data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    handler.send_response(status)
    handler.send_header("content-type", "application/json")
    handler.send_header("content-length", str(len(data)))
    handler.end_headers()
    handler.wfile.write(data)


class MockServer:
    """Minimal in-process mock of the harness host for adapter unit tests."""

    def __init__(self, route: RouteFn) -> None:
        self.requests: list[RecordedRequest] = []
        self._route = route
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def _handle(self) -> None:
                length = int(self.headers.get("Content-Length") or 0)
                body = self.rfile.read(length) if length > 0 else b""
                parsed = urlsplit(self.path)
                request = RecordedRequest(
                    method=self.command,
                    url=self.path,
                    path=parsed.path,
                    query=parse_qs(parsed.query),
                    headers={key.lower(): value for key, value in self.headers.items()},
                    body=body,
                )
                outer.requests.append(request)
                reply = outer._route(request.method, request.path, request)
                if reply is None:
                    _send_json(
                        self,
                        404,
                        {"ok": False, "error": f"no route: {request.method} {request.path}"},
                    )
                elif "bytes" in reply:
                    data = bytes(reply["bytes"])
                    self.send_response(reply["status"])
                    self.send_header("content-type", "application/json")
                    self.send_header("content-length", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)
                else:
                    _send_json(self, reply["status"], reply["json"])

            do_GET = _handle
            do_POST = _handle
            do_PUT = _handle
            do_DELETE = _handle

            def log_message(self, *args: Any) -> None:
                pass

        self._server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)
        self._thread.start()
        self.base_url = f"http://127.0.0.1:{self._server.server_address[1]}"

    def close(self) -> None:
        self._server.shutdown()
        self._server.server_close()
        self._thread.join(timeout=5)


def last_request(mock: MockServer) -> RecordedRequest:
    return mock.requests[-1]


def json_body(request: RecordedRequest) -> dict[str, Any]:
    return json.loads(request.body.decode("utf-8"))


# --- tests --------------------------------------------------------------------


class AdapterUnitTests(unittest.TestCase):
    def run_with_mock(
        self, route: RouteFn, body: Callable[[HarnessClient, MockServer], None]
    ) -> None:
        mock = MockServer(route)
        try:
            body(HarnessClient(mock.base_url), mock)
        finally:
            mock.close()

    def test_health_returns_data_and_surfaces_the_503_not_ready_refusal(self) -> None:
        state = {"health_calls": 0}

        def route(method: str, path: str, request: RecordedRequest) -> dict[str, Any] | None:
            if method == "GET" and path == "/healthz":
                state["health_calls"] += 1
                if state["health_calls"] == 1:
                    return envelope({"uptime_s": 3, "mode": "mock"})
                return {
                    "status": 503,
                    "json": {"ok": False, "error": "harness worker not ready"},
                }
            return None

        def run(client: HarnessClient, mock: MockServer) -> None:
            health = client.health()
            self.assertEqual(health["mode"], "mock")
            with self.assertRaises(HarnessError) as ctx:
                client.health()
            self.assertEqual(ctx.exception.status, 503)
            self.assertEqual(ctx.exception.code, "harness worker not ready")

        self.run_with_mock(route, run)

    def test_ok_false_with_http_200_maps_to_an_adapter_error_carrying_the_code(self) -> None:
        def route(method: str, path: str, request: RecordedRequest) -> dict[str, Any] | None:
            if method == "GET" and path == "/api/sessions":
                return {"status": 200, "json": {"ok": False, "error": "session/unknown"}}
            return None

        def run(client: HarnessClient, mock: MockServer) -> None:
            with self.assertRaises(HarnessError) as ctx:
                client.list_sessions()
            self.assertEqual(ctx.exception.status, 200)
            self.assertEqual(ctx.exception.code, "session/unknown")

        self.run_with_mock(route, run)

    def test_non_envelope_500_body_falls_back_to_the_status_line(self) -> None:
        def route(method: str, path: str, request: RecordedRequest) -> dict[str, Any] | None:
            return {"status": 500, "json": {"dead": "beef"}}

        def run(client: HarnessClient, mock: MockServer) -> None:
            with self.assertRaises(HarnessError) as ctx:
                client.status()
            self.assertEqual(ctx.exception.status, 500)
            self.assertIn("http 500", ctx.exception.message)

        self.run_with_mock(route, run)

    def test_session_methods_hit_their_routes_with_the_right_bodies(self) -> None:
        def route(method: str, path: str, request: RecordedRequest) -> dict[str, Any] | None:
            if method == "GET" and path == "/api/sessions":
                return envelope([{"id": "s1"}])
            if method == "POST" and path == "/api/sessions":
                return envelope({"sessionId": "s-new"})
            if method == "GET" and path == "/api/sessions/a%20b%2Fc/events":
                return envelope([])
            if method == "POST" and path == "/api/sessions/s1/messages":
                return envelope({"status": "completed"})
            if method == "POST" and path == "/api/sessions/s1/rename":
                return envelope({})
            if method == "POST" and path == "/api/sessions/s1/fork":
                return envelope({"sessionId": "s-child"})
            if method == "POST" and path == "/api/sessions/s1/tool-mode":
                return envelope({})
            if method == "POST" and path == "/api/sessions/s1/cancel":
                return envelope({"cancelling": True})
            if method == "POST" and path == "/api/sessions/s1/pin":
                return envelope({})
            if method == "DELETE" and path == "/api/sessions/s1":
                return envelope({})
            return None

        def run(client: HarnessClient, mock: MockServer) -> None:
            self.assertEqual(client.list_sessions(), [{"id": "s1"}])
            self.assertEqual(client.create_session("/tmp/w"), {"sessionId": "s-new"})
            self.assertEqual(json_body(last_request(mock)), {"cwd": "/tmp/w"})
            self.assertEqual(client.get_session_events("a b/c"), [])
            self.assertEqual(
                last_request(mock).path, "/api/sessions/a%20b%2Fc/events"
            )
            self.assertEqual(client.send_message("s1", "你好"), {"status": "completed"})
            self.assertEqual(json_body(last_request(mock)), {"text": "你好"})
            client.rename_session("s1", "标题")
            self.assertEqual(json_body(last_request(mock)), {"title": "标题"})
            self.assertEqual(client.fork_session("s1"), {"sessionId": "s-child"})
            self.assertEqual(json_body(last_request(mock)), {})
            client.fork_session("s1", 7)
            self.assertEqual(json_body(last_request(mock)), {"atSeq": 7})
            client.set_tool_mode("s1", "ptc")
            self.assertEqual(json_body(last_request(mock)), {"mode": "ptc"})
            self.assertEqual(client.cancel_session("s1"), {"cancelling": True})
            client.session_ledger_op("s1", "pin")
            self.assertEqual(last_request(mock).path, "/api/sessions/s1/pin")
            client.delete_session("s1")
            self.assertEqual(last_request(mock).method, "DELETE")

        self.run_with_mock(route, run)

    def test_send_message_parts_posts_the_resolved_part_list(self) -> None:
        def route(method: str, path: str, request: RecordedRequest) -> dict[str, Any] | None:
            if method == "POST" and path == "/api/sessions/s1/messages":
                return envelope({"status": "completed"})
            return None

        def run(client: HarnessClient, mock: MockServer) -> None:
            client.send_message_parts(
                "s1",
                "看图",
                [
                    {"type": "text", "text": "看图"},
                    {"type": "image", "receiptId": "r1"},
                    {"type": "file", "receiptId": "r2"},
                ],
            )
            self.assertEqual(
                json_body(last_request(mock)),
                {
                    "text": "看图",
                    "parts": [
                        {"type": "text", "text": "看图"},
                        {"type": "image", "receiptId": "r1"},
                        {"type": "file", "receiptId": "r2"},
                    ],
                },
            )

        self.run_with_mock(route, run)

    def test_upload_file_posts_raw_bytes_with_query_params_and_returns_the_receipt(
        self,
    ) -> None:
        payload = b"attachment file body"

        def route(method: str, path: str, request: RecordedRequest) -> dict[str, Any] | None:
            if method == "POST" and path == "/api/session/uploadFileBinary":
                return envelope(
                    {"receiptId": "r9", "attachment": {"name": "notes.txt", "bytes": 20}}
                )
            return None

        def run(client: HarnessClient, mock: MockServer) -> None:
            receipt = client.upload_file(
                payload, "notes.txt", session_id="s1", media_type="text/plain"
            )
            self.assertEqual(
                receipt,
                {"receiptId": "r9", "attachment": {"name": "notes.txt", "bytes": 20}},
            )
            request = last_request(mock)
            self.assertEqual(request.query["name"][0], "notes.txt")
            self.assertEqual(request.query["sessionId"][0], "s1")
            self.assertEqual(request.query["mediaType"][0], "text/plain")
            self.assertEqual(request.headers["content-type"], "application/octet-stream")
            self.assertEqual(request.body, b"attachment file body")

        self.run_with_mock(route, run)

    def test_get_attachment_returns_the_raw_bytes_and_refuses_404(self) -> None:
        png = bytes.fromhex("89504e47")

        def route(method: str, path: str, request: RecordedRequest) -> dict[str, Any] | None:
            if method == "GET" and path == "/api/attachments/a1":
                return {"status": 200, "bytes": png}
            if method == "GET" and path == "/api/attachments/nope":
                return {"status": 404, "json": {"ok": False, "error": "no such attachment"}}
            return None

        def run(client: HarnessClient, mock: MockServer) -> None:
            data = client.get_attachment("a1")
            self.assertEqual(data, png)
            with self.assertRaises(HarnessError) as ctx:
                client.get_attachment("nope")
            self.assertEqual(ctx.exception.status, 404)

        self.run_with_mock(route, run)

    def test_references_and_skills_shape_their_queries_and_bodies(self) -> None:
        def route(method: str, path: str, request: RecordedRequest) -> dict[str, Any] | None:
            if method == "GET" and path == "/api/references":
                return envelope([{"path": "a.ts", "kind": "file"}])
            if method == "GET" and path == "/api/skills":
                return envelope([])
            if method == "GET" and path == "/api/skills/manage":
                return envelope({"roots": [], "skills": []})
            if method == "POST" and path == "/api/skills/manage":
                return envelope({"name": "greeter"})
            if method == "POST" and path == "/api/skills/manage/import":
                return envelope({})
            if method == "DELETE" and path == "/api/skills/manage/greeter":
                return envelope({})
            return None

        def run(client: HarnessClient, mock: MockServer) -> None:
            client.list_references("s1", "nested")
            request = last_request(mock)
            self.assertEqual(request.query["sessionId"][0], "s1")
            self.assertEqual(request.query["q"][0], "nested")
            client.list_skills("s2")
            self.assertEqual(last_request(mock).query["sessionId"][0], "s2")
            client.list_managed_skills()
            client.create_skill(
                {"name": "greeter", "description": "Says hello", "body": "# Greeter"}
            )
            self.assertEqual(
                json_body(last_request(mock)),
                {"name": "greeter", "description": "Says hello", "body": "# Greeter"},
            )
            client.import_skill("/tmp/skill")
            self.assertEqual(json_body(last_request(mock)), {"path": "/tmp/skill"})
            client.delete_skill("greeter")
            self.assertEqual(last_request(mock).method, "DELETE")

        self.run_with_mock(route, run)

    def test_workspace_methods_cover_create_rename_insert_reorder_delete(self) -> None:
        def route(method: str, path: str, request: RecordedRequest) -> dict[str, Any] | None:
            if method == "GET" and path == "/api/workspaces":
                return envelope({"accounts": [], "archived": [], "pinned": []})
            if method == "POST" and path == "/api/workspaces":
                return envelope({"workspace": {"id": "w1"}, "created": True})
            if method == "POST" and path == "/api/workspaces/initialize-default":
                return envelope({"created": False})
            if method == "POST" and path == "/api/workspaces/reorder":
                return envelope({})
            if method == "POST" and path == "/api/workspaces/w1/rename":
                return envelope({})
            if method == "POST" and path == "/api/workspaces/w1/insert-session":
                return envelope({})
            if method == "DELETE" and path == "/api/workspaces/w1":
                return envelope({})
            return None

        def run(client: HarnessClient, mock: MockServer) -> None:
            client.list_workspaces()
            client.create_workspace("/tmp/proj")
            self.assertEqual(json_body(last_request(mock)), {"path": "/tmp/proj"})
            client.initialize_default_workspaces()
            client.reorder_workspace("w1", "w0")
            self.assertEqual(json_body(last_request(mock)), {"id": "w1", "beforeId": "w0"})
            client.reorder_workspace("w1")
            self.assertEqual(json_body(last_request(mock)), {"id": "w1"})
            client.rename_workspace("w1", "项目")
            self.assertEqual(json_body(last_request(mock)), {"title": "项目"})
            client.insert_session_before("w1", "s2", "s1")
            self.assertEqual(
                json_body(last_request(mock)),
                {"sessionId": "s2", "beforeSessionId": "s1"},
            )
            client.insert_session_before("w1", "s2")
            self.assertEqual(json_body(last_request(mock)), {"sessionId": "s2"})
            client.delete_workspace("w1")
            self.assertEqual(last_request(mock).method, "DELETE")

        self.run_with_mock(route, run)

    def test_plugin_surfaces_install_job_toggles_detail_update_remove(self) -> None:
        def route(method: str, path: str, request: RecordedRequest) -> dict[str, Any] | None:
            if method == "GET" and path == "/api/plugins":
                return envelope([])
            if method == "POST" and path == "/api/plugins/install":
                return envelope({"requestId": "pi-1", "started": True})
            if method == "GET" and path == "/api/plugins/install/pi-1":
                return envelope({"status": "done"})
            if method == "POST" and path == "/api/plugins/install/cancel":
                return envelope({"status": "not-running"})
            if method == "POST" and path == "/api/plugins/install/inspect":
                return envelope({})
            if method == "GET" and path == "/api/plugins/versions":
                return envelope({"versions": ["1.0.0"]})
            if method == "POST" and path == "/api/plugins/pack/enable":
                return envelope({})
            if method == "POST" and path == "/api/plugins/pack/entries/e1/disable":
                return envelope({})
            if method == "GET" and path == "/api/plugins/pack/detail":
                return envelope({})
            if method == "POST" and path == "/api/plugins/pack/update":
                return envelope({})
            if method == "DELETE" and path == "/api/plugins/pack":
                return envelope({})
            return None

        def run(client: HarnessClient, mock: MockServer) -> None:
            client.list_plugins("go")
            self.assertEqual(last_request(mock).query["language"][0], "go")
            self.assertEqual(
                client.install_plugin("npm:dodobit-time", enabled=True, request_id="pi-1"),
                {"requestId": "pi-1", "started": True},
            )
            self.assertEqual(
                json_body(last_request(mock)),
                {"spec": "npm:dodobit-time", "enabled": True, "requestId": "pi-1"},
            )
            client.install_status("pi-1")
            client.cancel_install("pi-1")
            self.assertEqual(json_body(last_request(mock)), {"requestId": "pi-1"})
            client.inspect_plugin("npm:dodobit-time")
            self.assertEqual(json_body(last_request(mock)), {"spec": "npm:dodobit-time"})
            self.assertEqual(client.list_plugin_versions("pack"), ["1.0.0"])
            self.assertEqual(last_request(mock).query["name"][0], "pack")
            client.set_plugin_enabled("pack", True)
            client.set_plugin_entry_enabled("pack", "e1", False)
            self.assertEqual(
                last_request(mock).path, "/api/plugins/pack/entries/e1/disable"
            )
            client.plugin_detail("pack", "rust")
            self.assertEqual(last_request(mock).query["language"][0], "rust")
            client.update_plugin("pack", "1.1.0")
            self.assertEqual(json_body(last_request(mock)), {"version": "1.1.0"})
            client.update_plugin("pack")
            self.assertEqual(json_body(last_request(mock)), {})
            client.remove_plugin("pack")
            self.assertEqual(last_request(mock).method, "DELETE")

        self.run_with_mock(route, run)

    def test_mcp_and_plugin_market_methods_build_their_requests(self) -> None:
        def route(method: str, path: str, request: RecordedRequest) -> dict[str, Any] | None:
            if method == "GET" and path == "/api/mcp":
                return envelope({"servers": []})
            if method == "POST" and path == "/api/mcp":
                return envelope({"name": "fs", "connected": False})
            if method == "POST" and path == "/api/mcp/fs/reconnect":
                return envelope({})
            if method == "DELETE" and path == "/api/mcp/fs":
                return envelope({})
            if method == "GET" and path == "/api/plugin-market/indexes":
                return envelope({"indexes": []})
            if method == "POST" and path == "/api/plugin-market/indexes":
                return envelope({"indexes": []})
            if method == "POST" and path == "/api/plugin-market/search":
                return envelope({})
            if method == "GET" and path == "/api/plugin-market/detail":
                return envelope({})
            return None

        def run(client: HarnessClient, mock: MockServer) -> None:
            client.list_mcp_servers()
            client.add_mcp_server(
                {"name": "fs", "command": "npx", "args": ["-y", "fs-mcp"], "enabled": False}
            )
            self.assertEqual(
                json_body(last_request(mock)),
                {"name": "fs", "command": "npx", "args": ["-y", "fs-mcp"], "enabled": False},
            )
            client.reconnect_mcp_server("fs")
            client.remove_mcp_server("fs")
            self.assertEqual(last_request(mock).method, "DELETE")
            client.list_market_indexes()
            client.set_market_indexes(["https://example/index.json"])
            self.assertEqual(
                json_body(last_request(mock)), {"urls": ["https://example/index.json"]}
            )
            client.search_market("https://example/index.json", "time", "go")
            self.assertEqual(
                json_body(last_request(mock)),
                {"url": "https://example/index.json", "query": "time", "language": "go"},
            )
            client.market_entry_detail("https://example/index.json", "time", "1.2.0", "dart")
            request = last_request(mock)
            self.assertEqual(request.query["url"][0], "https://example/index.json")
            self.assertEqual(request.query["version"][0], "1.2.0")
            self.assertEqual(request.query["language"][0], "dart")

        self.run_with_mock(route, run)

    def test_providers_endpoint_probe_config_and_policy_build_their_payloads(self) -> None:
        def route(method: str, path: str, request: RecordedRequest) -> dict[str, Any] | None:
            if method == "GET" and path == "/api/providers":
                return envelope({"providers": [], "activeProvider": None})
            if method == "PUT" and path == "/api/providers":
                return envelope({})
            if method == "POST" and path == "/api/providers/activate":
                return envelope({})
            if method == "GET" and path == "/api/endpoint/models":
                return envelope({"url": "http://x/models", "models": []})
            if method == "GET" and path == "/api/config":
                return envelope({"mode": "mock", "hasApiKey": False})
            if method == "PUT" and path == "/api/config":
                return envelope({})
            if method == "PUT" and path == "/api/policy":
                return envelope({})
            if method == "POST" and path == "/api/decisions/d1":
                return envelope({"delivered": True})
            if method == "POST" and path == "/api/service/restart":
                return envelope({"restarted": True})
            return None

        def run(client: HarnessClient, mock: MockServer) -> None:
            client.list_providers()
            client.update_providers(
                [
                    {"op": "set", "route": "starter", "profile": {"baseUrl": "https://starter.example/v1"}},
                    {"op": "set-key", "route": "starter", "apiKey": "sk-1"},
                    {"op": "unset-key", "route": "starter"},
                    {"op": "unset", "route": "starter"},
                ]
            )
            self.assertEqual(
                json_body(last_request(mock)),
                {
                    "ops": [
                        {"op": "set", "route": "starter", "profile": {"baseUrl": "https://starter.example/v1"}},
                        {"op": "set-key", "route": "starter", "apiKey": "sk-1"},
                        {"op": "unset-key", "route": "starter"},
                        {"op": "unset", "route": "starter"},
                    ]
                },
            )
            client.activate_provider("starter", "starter-chat")
            self.assertEqual(
                json_body(last_request(mock)), {"route": "starter", "model": "starter-chat"}
            )
            client.endpoint_models(
                {"baseURL": "http://x/v1", "apiKey": "k", "headers": {"X-Lab": "1"}}
            )
            probe = last_request(mock)
            self.assertEqual(probe.query["baseURL"][0], "http://x/v1")
            self.assertEqual(probe.query["apiKey"][0], "k")
            self.assertEqual(json.loads(probe.query["headers"][0]), {"X-Lab": "1"})
            self.assertEqual(client.get_config()["mode"], "mock")
            client.update_config({"mode": "openai", "model": "deepseek-chat"})
            self.assertEqual(
                json_body(last_request(mock)), {"mode": "openai", "model": "deepseek-chat"}
            )
            client.set_policy("never")
            self.assertEqual(json_body(last_request(mock)), {"policy": "never"})
            client.answer_decision("d1", {"action": "allow"})
            self.assertEqual(last_request(mock).path, "/api/decisions/d1")
            client.restart_service()
            self.assertEqual(last_request(mock).path, "/api/service/restart")

        self.run_with_mock(route, run)


if __name__ == "__main__":
    unittest.main()
