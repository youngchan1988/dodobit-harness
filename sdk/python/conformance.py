#!/usr/bin/env python3
"""Conformance runner (sdk/CONTRACT.md §4): drives a live harness host (mock
LLM) through the shared scenario, mirroring sdk/typescript/conformance.ts
step for step. Env: HARNESS_SERVICE_URL."""

from __future__ import annotations

import base64
import json
import os
import re
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any, Callable

sys.path.insert(0, str(Path(__file__).resolve().parent / "src"))

from dodobit_harness_client import HarnessClient, HarnessError, HarnessStream
from dodobit_harness_client.stream import Frame

base_url = os.environ.get("HARNESS_SERVICE_URL")
if not base_url:
    print("HARNESS_SERVICE_URL is required (e.g. http://127.0.0.1:31080)", file=sys.stderr)
    sys.exit(2)

failures: list[str] = []
client = HarnessClient(base_url)


def check(condition: Any, message: str) -> None:
    if condition:
        print(f"ok: {message}")
    else:
        failures.append(message)
        print(f"FAIL: {message}", file=sys.stderr)


def frame_text(frame: Frame | None) -> str:
    return "" if frame is None else json.dumps(frame, ensure_ascii=False)


def as_str(value: Any) -> str:
    return "" if value is None else str(value)


def _event_type_of(event: Any) -> str:
    if not isinstance(event, dict):
        return ""
    for key in ("type", "eventType"):
        if event.get(key) is not None:
            return str(event[key])
    return ""


def event_type(frame: Frame) -> str:
    return _event_type_of(frame.get("event"))


# 1. health + status (health() returns the unwrapped status fields)
health = client.health()
health_sessions = health.get("sessions")
check(
    health.get("initialized") is True
    and isinstance(health_sessions, (int, float))
    and health_sessions >= 0,
    f"health reports the harness status ({frame_text(health)})",
)
status = client.status()
check(len(frame_text(status)) > 0, "status answers with payload")

# 2. config + policy
config = client.get_config()
check(config.get("mode") == "mock", f"config reports mock mode ({as_str(config.get('mode'))})")
# Toggle the policy and land on "ask" — the decision steps below rely on the
# approval gate being active.
client.set_policy("ask")
client.set_policy("never")
client.set_policy("ask")
print("ok: policy toggled ask → never → ask")

pool = ThreadPoolExecutor(max_workers=4)
stream = HarnessStream.connect(re.sub(r"^http", "ws", base_url) + "/ws", 5_000)
try:

    def session_event(session_id: str, kind: str, needle: str | None = None) -> Callable[[Frame], bool]:
        def predicate(frame: Frame) -> bool:
            if frame.get("type") != "session-event" or frame.get("sessionId") != session_id:
                return False
            if event_type(frame) != kind:
                return False
            return needle is None or needle in frame_text(frame)

        return predicate

    # 3. websocket: hello + ping/pong
    hello = stream.wait_for(lambda frame: frame.get("type") == "hello", 5_000)
    check(hello.get("mode") == "mock", f"hello frame received ({frame_text(hello)})")
    stream.ping(5_000)
    print("ok: ping answered with pong")

    # 4. session on a seeded workspace
    workspace = tempfile.mkdtemp(prefix="dodobit-sdk-")
    (Path(workspace) / "notes.txt").write_text("hello world\nsecond line\n", encoding="utf-8")
    created = client.create_session(workspace)
    session_id = as_str(created.get("sessionId"))
    check(len(session_id) > 0, f"session created ({session_id})")

    # 5. message turn with live WS streaming
    client.send_message(session_id, "你好 adapter")
    stream.wait_for(session_event(session_id, "turn/start"), 8_000)
    assistant = stream.wait_for(
        session_event(session_id, "assistant/message", "echo: 你好 adapter"), 8_000
    )
    check("你好 adapter" in frame_text(assistant), "assistant echo streamed over WS")
    stream.wait_for(session_event(session_id, "turn/end"), 8_000)
    print("ok: turn lifecycle streamed (turn/start → assistant/message → turn/end)")
    events = client.get_session_events(session_id)
    event_types = [_event_type_of(event) for event in events]
    check(
        "user/message" in event_types and "assistant/message" in event_types,
        f"durable events recorded ({','.join(event_types)})",
    )

    # 6. uploads + parts + attachment read-back
    tiny_png = base64.b64decode(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
    )
    file_receipt = client.upload_file(b"attachment file body", "notes-upload.txt", session_id=session_id)
    image_receipt = client.upload_file(
        tiny_png, "pixel.png", session_id=session_id, media_type="image/png"
    )
    file_ref = file_receipt.get("attachment") or {}
    image_ref = image_receipt.get("attachment") or {}
    check(
        isinstance(file_receipt.get("receiptId"), str)
        and file_ref.get("name") == "notes-upload.txt",
        f"file upload receipt ({frame_text(file_receipt)})",
    )
    check(
        image_ref.get("mediaType") == "image/png",
        f"image upload staged as png ({frame_text(image_receipt)})",
    )
    client.send_message_parts(
        session_id,
        "看这张图",
        [
            {"type": "text", "text": "看这张图"},
            {"type": "image", "receiptId": str(image_receipt.get("receiptId"))},
            {"type": "file", "receiptId": str(file_receipt.get("receiptId"))},
        ],
    )
    stream.wait_for(session_event(session_id, "turn/end"), 8_000)
    parts_events = client.get_session_events(session_id)
    image_attachment_id = as_str(image_ref.get("attachmentId"))
    user_parts = next(
        (
            event
            for event in parts_events
            if event.get("type") == "user/message"
            and image_attachment_id in frame_text(event)
        ),
        None,
    )
    check(
        user_parts is not None and "notes-upload.txt" in frame_text(user_parts),
        "durable parts event carries both attachment refs",
    )
    round_trip = client.get_attachment(image_attachment_id)
    check(round_trip == tiny_png, "attachment read-back round-trips the bytes")

    # 7. rename reflected in the listing + session/title frame
    client.rename_session(session_id, "适配器会话")
    listed = client.list_sessions()
    renamed_row = next((row for row in listed if row.get("id") == session_id), None)
    check(
        renamed_row is not None and renamed_row.get("title") == "适配器会话",
        f"listing shows the renamed title ({frame_text(renamed_row)})",
    )
    stream.wait_for(lambda frame: frame.get("type") == "session-event" and event_type(frame) == "session/title", 8_000)
    print("ok: rename streamed as session/title")

    # 8. tool mode — the presentation is a per-session composition choice, so
    # switching back on the same session refuses; a fresh session takes native.
    client.set_tool_mode(session_id, "ptc")
    native_session = client.create_session("")
    client.set_tool_mode(as_str(native_session.get("sessionId")), "native")
    print("ok: tool-mode ptc set; a fresh session takes native")

    # 9. references
    all_refs = client.list_references(session_id, "")
    ref_paths = [as_str(ref.get("path")) for ref in all_refs]
    check(
        "notes.txt" in ref_paths,
        f"references list the seeded file ({','.join(ref_paths)})",
    )
    filtered = client.list_references(session_id, "notes")
    check(
        len(filtered) >= 1 and all("notes" in as_str(ref.get("path")) for ref in filtered),
        f"reference query filters ({frame_text(filtered)})",
    )

    # 10. skills: create → catalog → delete
    created_skill = client.create_skill(
        {"name": "sdk-greeter", "description": "Says hello from the sdk conformance run"}
    )
    check(
        created_skill.get("ok") is not False,
        f"skill created ({frame_text(created_skill)})",
    )
    catalog = client.list_skills(session_id)
    check(
        any(skill.get("name") == "sdk-greeter" for skill in catalog),
        "created skill appears in the catalog",
    )
    managed = client.list_managed_skills()
    check("sdk-greeter" in frame_text(managed), "managed browse list sees the skill")
    client.delete_skill("sdk-greeter")
    catalog_after = client.list_skills(session_id)
    check(
        not any(skill.get("name") == "sdk-greeter" for skill in catalog_after),
        "deleted skill leaves the catalog",
    )

    # 11. workspaces — a session joins a workspace account at creation time
    # (same cwd), so the workspace must exist before the member session.
    workspace_created = client.create_workspace(workspace)
    workspace_row = workspace_created.get("workspace") or {}
    workspace_id = as_str(workspace_row.get("id"))
    check(
        len(workspace_id) > 0,
        f"workspace created ({frame_text(workspace_created)})",
    )
    client.rename_workspace(workspace_id, "SDK 工作区")
    member_session = client.create_session(workspace)
    member_session_id = as_str(member_session.get("sessionId"))
    client.insert_session_before(workspace_id, member_session_id)
    client.reorder_workspace(workspace_id)
    workspaces = client.list_workspaces()
    workspaces_json = frame_text(workspaces)
    check(
        "SDK 工作区" in workspaces_json and member_session_id in workspaces_json,
        "workspace rename + session membership visible in the listing",
    )
    client.delete_workspace(workspace_id)
    print("ok: workspace lifecycle complete")

    # 12. fork
    forked = client.fork_session(session_id)
    child_id = as_str(forked.get("sessionId"))
    check(
        len(child_id) > 0 and child_id != session_id,
        f"session forked ({child_id})",
    )
    child_events = client.get_session_events(child_id)
    check(
        any(event.get("type") == "user/message" for event in child_events),
        "forked child inherits the conversation prefix",
    )

    # 13. decisions: approval allow + reject. Runs on a fresh native-mode
    # session (the ptc presentation from step 8 never reaches host_echo). Note
    # decision-request frames carry no usable sessionId (""), so no filtering.
    decision_session = client.create_session("")
    decision_id = as_str(decision_session.get("sessionId"))

    def next_decision(from_index: int) -> Frame:
        return stream.wait_for(
            lambda frame: frame.get("type") == "decision-request", 15_000, from_index
        )

    cursor = len(stream.frames)
    allow_run = pool.submit(client.send_message, decision_id, "/run 审批回声")
    approval = next_decision(cursor)
    approval_body = approval.get("body") if isinstance(approval.get("body"), dict) else {}
    check(
        approval.get("kind") == "approval" and approval_body.get("toolName") == "host_echo",
        f"approval decision requested ({frame_text(approval)})",
    )
    client.answer_decision(str(approval.get("id")), {"action": "allow"})
    allow_result = allow_run.result()
    check(
        allow_result.get("ok") is not False,
        f"approved turn completed ({frame_text(allow_result)})",
    )
    stream.wait_for(session_event(decision_id, "assistant/message", "审批回声"), 8_000)
    print("ok: approval allow flow completed")
    cursor = len(stream.frames)
    reject_run = pool.submit(client.send_message, decision_id, "/run 不要通过")
    rejection = next_decision(cursor)
    check(rejection.get("kind") == "approval", "second approval requested")
    client.answer_decision(str(rejection.get("id")), {"action": "reject"})
    check(reject_run.result().get("ok") is not False, "rejected turn still completes")
    stream.wait_for(session_event(decision_id, "assistant/message", "tool:"), 8_000)
    print("ok: approval reject flow completed")

    # 14. cancel mid-turn
    cursor = len(stream.frames)
    cancelled_run = pool.submit(client.send_message, decision_id, "别跑完")
    stream.wait_for(session_event(decision_id, "turn/start"), 8_000)
    client.cancel_session(decision_id)
    check(cancelled_run.result().get("ok") is not False, "cancelled call returns ok")
    cancel_events = client.get_session_events(decision_id)
    last_turn_end = next(
        (event for event in reversed(cancel_events) if _event_type_of(event) == "turn/end"),
        None,
    )
    check(
        last_turn_end is not None and "cancelled" in frame_text(last_turn_end),
        f"cancelled turn surfaces the abort ({frame_text(last_turn_end)})",
    )

    # 15. delete
    client.delete_session(session_id)
    listed_after_delete = client.list_sessions()
    check(
        not any(row.get("id") == session_id for row in listed_after_delete),
        "deleted session gone from the listing",
    )
    stream.wait_for(
        lambda frame: frame.get("type") == "session-deleted"
        and frame.get("sessionId") == session_id,
        5_000,
    )
    print("ok: delete broadcast received")

    # 16. remaining listings
    check(isinstance(client.list_plugins(), list), "plugins listing ok")
    mcp = client.list_mcp_servers()
    check(isinstance(mcp.get("servers"), list), "mcp listing ok")
    market = client.list_market_indexes()
    check(isinstance(market.get("indexes"), list), "market indexes listing ok")
    print("ok: plugin/mcp/market listings answer")

    # 17. providers + endpoint probe failure path
    providers = client.list_providers()
    check(isinstance(providers.get("providers"), list), "providers listing ok")
    client.update_providers(
        [{"op": "set", "route": "sdk-conformance", "profile": {"baseUrl": "https://sdk.example/v1"}}]
    )
    providers_after_set = client.list_providers()
    check(
        "sdk-conformance" in frame_text(providers_after_set),
        "provider profile stored",
    )
    client.update_providers([{"op": "unset", "route": "sdk-conformance"}])
    providers_after_unset = client.list_providers()
    check(
        "sdk-conformance" not in frame_text(providers_after_unset),
        "provider profile removed",
    )
    probe_error = ""
    try:
        client.endpoint_models({"baseURL": "http://127.0.0.1:1"})
    except HarnessError as error:
        probe_error = error.message
    check(
        "could not reach" in probe_error,
        f"unreachable endpoint probe fails ({probe_error})",
    )
    print("ok: providers + endpoint probe behavior verified")
finally:
    stream.close()
    pool.shutdown(wait=True)

if failures:
    print(f"\n{len(failures)} conformance failure(s):", file=sys.stderr)
    for failure in failures:
        print(f" - {failure}", file=sys.stderr)
    sys.exit(1)
print("\nconformance: all checks passed")
