"""Real-socket integration tests against live dots-bridge + OpenAI Connector servers.

NOTE: These tests exercise the real dots-bridge HTTP server, SQLite store,
AsyncBridgeClient, OpenAI Connector (REST, SSE, WebSocket), Companion Control API,
restart recovery, deduplication, and secret redaction. They do NOT connect to
OpenAI's cloud Dot service (which requires the user's own ChatGPT OAuth session).
"""

from __future__ import annotations

import asyncio
import base64
import json
import secrets
import socket
import threading
import time
from pathlib import Path

import httpx
import pytest
import uvicorn
from dots_bridge import DotsBridge, Settings, create_app
from dots_bridge.config import write_config
from dots_bridge.connectors import create_openai_connector
from starlette.testclient import TestClient

from dots_bridge_desktop.bridge_session import DotsClientEngine
from dots_bridge_desktop.companion_api import create_companion_app
from dots_bridge_desktop.history import ChatHistoryStore
from dots_bridge_desktop.manager import BridgeProcessManager, redact_secrets


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


class _LiveUvicorn:
    def __init__(self, app, host: str, port: int) -> None:
        self.config = uvicorn.Config(app, host=host, port=port, access_log=False, log_level="error")
        self.server = uvicorn.Server(self.config)
        self.thread = threading.Thread(target=self.server.run, daemon=True)

    def start(self) -> None:
        self.thread.start()
        deadline = time.monotonic() + 10.0
        while not self.server.started:
            if time.monotonic() > deadline:
                raise RuntimeError("uvicorn failed to start in time")
            time.sleep(0.05)

    def stop(self) -> None:
        self.server.should_exit = True
        self.thread.join(timeout=5.0)


async def _fake_webhook_post(url: str, body: bytes, headers: dict[str, str]) -> httpx.Response:
    payload = json.loads(body)
    if payload.get("type") == "verification":
        return httpx.Response(200, json={"challenge": payload["challenge"]})
    return httpx.Response(200, json={"accepted": True})


async def _register_local_subscription(bridge: DotsBridge, channel: str = "default") -> dict:
    secret = "whsec_" + base64.b64encode(secrets.token_bytes(32)).decode("ascii")
    return await bridge.subscribe(
        {
            "name": "app.message.created",
            "arguments": {"channel": channel},
            "delivery": {
                "mode": "webhook",
                "url": "https://example.invalid/dots-webhook",
                "secret": secret,
            },
            "ttlMs": 60_000,
        },
        owner=bridge.owner_user_id,
    )


@pytest.mark.asyncio
async def test_native_bridge_lifecycle_progress_reply_push_cancel_dedup_and_restart(tmp_path: Path):
    bridge_port = _free_port()
    config_path = tmp_path / "bridge.toml"
    write_config(config_path, f"http://127.0.0.1:{bridge_port}")
    manager = BridgeProcessManager(config_path)
    settings = manager.update_config_fields({"port": bridge_port})

    bridge = DotsBridge(settings, webhook_post=_fake_webhook_post)
    app = create_app(settings, bridge=bridge, start_worker=True)
    server = _LiveUvicorn(app, "127.0.0.1", bridge_port)
    server.start()

    history = ChatHistoryStore(tmp_path / "client_history.sqlite3")
    received_events: list[dict] = []
    engine = DotsClientEngine(
        bridge_url=f"http://127.0.0.1:{bridge_port}",
        api_key=settings.api_key,
        history=history,
        channel="default",
        consumer_id="test-client-1",
        poll_interval=0.1,
        on_event=received_events.append,
    )

    try:
        # 1. Health OK, 0 subscriptions initially
        health = await engine.check_health()
        assert health["bridge_ok"] is True
        assert health["subscriptions"] == []

        # 2. Sending without subscription must fail with 409 no_subscription
        with pytest.raises(Exception) as exc_info:
            await engine.send_native("Hello before subscribe")
        assert "no_subscription" in str(exc_info.value) or getattr(exc_info.value, "code", "") == "no_subscription"

        # 3. Create active subscription (simulating MCP events/subscribe handshake)
        sub = await _register_local_subscription(bridge)
        assert sub["id"].startswith("sub_")
        health = await engine.check_health()
        assert len(health["subscriptions"]) == 1

        # 4. Send message: HTTP 202 is queued, delivery accepted != replied!
        await engine.start_native_receiver()
        queued = await engine.send_native("Turn 1: plan my day")
        req1 = queued["request_id"]
        assert queued["reply_status"] == "pending"
        assert queued["reply"] is None

        # Wait for delivery worker to mark webhook accepted, verify STILL pending reply
        for _ in range(30):
            status = await engine.inspect_request(req1)
            if status["delivery_status"] == "accepted":
                break
            await asyncio.sleep(0.1)
        assert status["delivery_status"] == "accepted"
        assert status["reply_status"] == "pending"

        # 5. Progress + final reply + proactive push
        await bridge.report_progress(req1, "正在检索日程...", idempotency_key="prog-1")
        await bridge.reply_to_app(req1, "日程已整理完毕。")
        await bridge.send_to_app("主动提醒：下午3点开会。", idempotency_key="push-1", channel="default")

        # Wait for AsyncBridgeClient receiver to ingest & ack all 3 messages
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            roles = [e["role"] for e in history.list_entries()]
            if {"user", "progress", "reply", "push"}.issubset(set(roles)):
                break
            await asyncio.sleep(0.1)

        entries = history.list_entries()
        roles = [e["role"] for e in entries]
        assert "progress" in roles
        assert "reply" in roles
        assert "push" in roles

        # 6. Multi-turn + cancel_request supersession
        q2 = await engine.send_native("Turn 2: old research")
        q3 = await engine.send_native("Turn 3: cancel old and do new research")
        await bridge.cancel_request(q2["request_id"], superseded_by=q3["request_id"])
        await bridge.reply_to_app(q3["request_id"], "已切换并完成新调研。")

        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            roles = [e["role"] for e in history.list_entries()]
            if "cancel" in roles and roles.count("reply") >= 2:
                break
            await asyncio.sleep(0.1)

        entries_before_restart = history.list_entries()
        assert "cancel" in [e["role"] for e in entries_before_restart]
        assert [e["role"] for e in entries_before_restart].count("reply") == 2

        # 7. Restart bridge server on same SQLite DB; verify cursor persists & no duplicates
        await engine.stop()
        server.stop()

        bridge2 = DotsBridge(settings, webhook_post=_fake_webhook_post)
        app2 = create_app(settings, bridge=bridge2, start_worker=True)
        server2 = _LiveUvicorn(app2, "127.0.0.1", bridge_port)
        server2.start()
        try:
            cursor_after_restart = await engine.start_native_receiver()
            assert cursor_after_restart >= 5
            # Send one post-restart push to confirm live recovery
            await bridge2.send_to_app("重启后推送验证成功。", idempotency_key="push-after-restart", channel="default")
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline:
                if any("重启后推送验证成功" in e["text"] for e in history.list_entries()):
                    break
                await asyncio.sleep(0.1)
            texts = [e["text"] for e in history.list_entries()]
            assert texts.count("重启后推送验证成功。") == 1
            assert texts.count("日程已整理完毕。") == 1  # No duplicate replay
        finally:
            await engine.stop()
            server2.stop()
    finally:
        await engine.stop()
        if server.server.started and not server.server.should_exit:
            server.stop()


@pytest.mark.asyncio
async def test_openai_connector_rest_sse_and_websocket_push(tmp_path: Path):
    bridge_port = _free_port()
    connector_port = _free_port()
    config_path = tmp_path / "bridge.toml"
    write_config(config_path, f"http://127.0.0.1:{bridge_port}")
    manager = BridgeProcessManager(config_path)
    settings = manager.update_config_fields({"port": bridge_port})

    bridge = DotsBridge(settings, webhook_post=_fake_webhook_post)
    bridge_app = create_app(settings, bridge=bridge, start_worker=True)
    connector_app = create_openai_connector(
        f"http://127.0.0.1:{bridge_port}",
        api_key=settings.api_key,
        channel="default",
        reply_timeout=15.0,
    )

    bridge_srv = _LiveUvicorn(bridge_app, "127.0.0.1", bridge_port)
    conn_srv = _LiveUvicorn(connector_app, "127.0.0.1", connector_port)
    bridge_srv.start()
    conn_srv.start()

    history = ChatHistoryStore(tmp_path / "openai_history.sqlite3")
    engine = DotsClientEngine(
        bridge_url=f"http://127.0.0.1:{bridge_port}",
        connector_url=f"http://127.0.0.1:{connector_port}",
        api_key=settings.api_key,
        history=history,
        consumer_id="test-openai-client",
        reply_timeout=15.0,
    )

    try:
        await _register_local_subscription(bridge)
        health = await engine.check_health()
        assert health["bridge_ok"] is True
        assert health["connector_ok"] is True

        # Helper responder that replies to any newly created message in SQLite
        async def reply_next_message(progress_text: str | None, final_text: str, known: set[str]):
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline:
                rows = await bridge.store.run(
                    lambda db: [dict(r) for r in db.execute("SELECT request_id FROM messages ORDER BY created_at")]
                )
                for row in rows:
                    rid = row["request_id"]
                    if rid not in known:
                        known.add(rid)
                        if progress_text:
                            await bridge.report_progress(rid, progress_text, idempotency_key=f"p-{rid}")
                            await asyncio.sleep(0.1)
                        await bridge.reply_to_app(rid, final_text)
                        return rid
                await asyncio.sleep(0.05)
            raise AssertionError("No new request appeared in bridge store")

        known_ids: set[str] = set()

        # 1. OpenAI REST
        responder = asyncio.create_task(reply_next_message(None, "REST 最终回复", known_ids))
        rest_body = await engine.send_openai_rest("Hello REST")
        await responder
        assert rest_body["choices"][0]["message"]["content"] == "REST 最终回复"

        # 2. OpenAI SSE (progress + reply)
        responder = asyncio.create_task(reply_next_message("SSE 进度1", "SSE 最终回复", known_ids))
        sse_frames = await engine.send_openai_sse("Hello SSE")
        await responder
        kinds = [f["dots_bridge"]["kind"] for f in sse_frames]
        assert kinds == ["progress", "reply"]

        # 3. OpenAI WebSocket (response.create progress + reply + dots.push)
        ws_events: list[dict] = []
        engine._on_event = ws_events.append
        await engine.start_openai_websocket()
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            if any(e.get("type") == "receiver_state" and e.get("state") == "connected" for e in ws_events):
                break
            await asyncio.sleep(0.05)

        responder = asyncio.create_task(reply_next_message("WS 进度A", "WS 最终回复", known_ids))
        await engine.send_openai_ws_message("Hello WS")
        await responder
        await bridge.send_to_app("WS 主动推送消息", idempotency_key="ws-push-1", channel="default")

        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            types = {e.get("type") for e in ws_events}
            if {"ws_progress", "ws_reply", "received"}.issubset(types):
                break
            await asyncio.sleep(0.05)

        assert any(e.get("type") == "ws_progress" and e.get("text") == "WS 进度A" for e in ws_events)
        assert any(e.get("type") == "ws_reply" and e.get("text") == "WS 最终回复" for e in ws_events)
        assert any(e.get("type") == "received" and e["message"]["kind"] == "push" for e in ws_events)
    finally:
        await engine.stop()
        conn_srv.stop()
        bridge_srv.stop()


def test_companion_api_auth_and_redaction(tmp_path: Path):
    config_path = tmp_path / "bridge.toml"
    write_config(config_path, "https://demo.ngrok.app")
    manager = BridgeProcessManager(config_path)
    settings = manager.load_settings()
    assert settings is not None

    app = create_companion_app(manager)
    client = TestClient(app)

    assert client.get("/control/status").status_code == 401
    assert client.get("/control/status", headers={"Authorization": "Bearer wrong"}).status_code == 401

    ok = client.get("/control/status", headers={"Authorization": f"Bearer {settings.api_key}"})
    assert ok.status_code == 200
    data = ok.json()
    assert data["public_base_url"] == "https://demo.ngrok.app"
    assert data["client_id"] == "dots-bridge"

    redacted = redact_secrets(
        f"Authorization: Bearer {settings.api_key} owner={settings.owner_key}",
        [settings.api_key, settings.owner_key],
    )
    assert settings.api_key not in redacted
    assert settings.owner_key not in redacted
