"""Real-socket tests for the single-port cloud entrypoint (deploy/server.py)."""

from __future__ import annotations

import asyncio
import base64
import importlib.util
import json
import secrets
import socket
import threading
import time
from pathlib import Path

import httpx
import pytest
import uvicorn
from cryptography.fernet import Fernet
from dots_bridge import DotsBridge
from websockets.asyncio.client import connect as ws_connect

DEPLOY_SERVER_PATH = Path(__file__).resolve().parents[2] / "deploy" / "server.py"
SPEC = importlib.util.spec_from_file_location("deploy_server", DEPLOY_SERVER_PATH)
assert SPEC and SPEC.loader
deploy_server = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(deploy_server)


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


def test_detect_public_base_url_priority():
    assert deploy_server.detect_public_base_url(
        8765, {"PUBLIC_BASE_URL": "https://dots.example.com/", "FLY_APP_NAME": "ignored"}
    ) == "https://dots.example.com"
    assert deploy_server.detect_public_base_url(
        8765, {"RAILWAY_PUBLIC_DOMAIN": "dots-prod.up.railway.app"}
    ) == "https://dots-prod.up.railway.app"
    assert deploy_server.detect_public_base_url(
        8765, {"RENDER_EXTERNAL_URL": "https://dots.onrender.com/"}
    ) == "https://dots.onrender.com"
    assert deploy_server.detect_public_base_url(
        8765, {"FLY_APP_NAME": "my-dots"}
    ) == "https://my-dots.fly.dev"
    assert deploy_server.detect_public_base_url(8080, {}) == "http://127.0.0.1:8080"


def test_load_cloud_settings_env_and_auto_generate(tmp_path: Path, capsys):
    owner_key = secrets.token_urlsafe(32)
    api_key = secrets.token_urlsafe(32)
    storage_key = Fernet.generate_key().decode()

    settings, cfg_path = deploy_server.load_cloud_settings(
        {
            "PUBLIC_BASE_URL": "https://dots.example.com",
            "REDIRECT_URI": "https://chatgpt.com/aip/callback",
            "PORT": "8080",
            "DATA_DIR": str(tmp_path / "envdata"),
            "DOTS_BRIDGE_OWNER_KEY": owner_key,
            "DOTS_BRIDGE_API_KEY": api_key,
            "DOTS_BRIDGE_STORAGE_KEY": storage_key,
        }
    )
    assert cfg_path is None
    assert settings.port == 8080
    assert settings.public_base_url == "https://dots.example.com"
    assert settings.redirect_uri == "https://chatgpt.com/aip/callback"

    # Partial secrets must fail fast.
    with pytest.raises(SystemExit):
        deploy_server.load_cloud_settings(
            {"DATA_DIR": str(tmp_path / "bad"), "DOTS_BRIDGE_API_KEY": api_key}
        )

    # Empty data dir auto-generates private bridge.toml without logging secrets.
    auto_dir = tmp_path / "autodata"
    auto_settings, auto_cfg = deploy_server.load_cloud_settings(
        {"DATA_DIR": str(auto_dir), "PUBLIC_BASE_URL": "https://auto.example.com"}
    )
    assert auto_cfg == (auto_dir / "bridge.toml").resolve()
    assert auto_cfg.exists()
    captured = capsys.readouterr().err
    assert auto_settings.api_key not in captured
    assert auto_settings.owner_key not in captured
    assert auto_settings.storage_key not in captured


@pytest.mark.asyncio
async def test_single_port_combined_bridge_and_openai_connector(tmp_path: Path):
    port = _free_port()
    owner_key = secrets.token_urlsafe(32)
    api_key = secrets.token_urlsafe(32)
    storage_key = Fernet.generate_key().decode()

    settings, _ = deploy_server.load_cloud_settings(
        {
            "PUBLIC_BASE_URL": "https://dots.example.com",
            "PORT": str(port),
            "DOTS_BRIDGE_HOST": "127.0.0.1",
            "DATA_DIR": str(tmp_path / "cloud"),
            "DOTS_BRIDGE_OWNER_KEY": owner_key,
            "DOTS_BRIDGE_API_KEY": api_key,
            "DOTS_BRIDGE_STORAGE_KEY": storage_key,
        }
    )
    bridge = DotsBridge(settings, webhook_post=_fake_webhook_post)
    app = deploy_server.create_cloud_app(
        settings,
        enable_connector=True,
        channel="default",
        connector_reply_timeout=15.0,
        bridge=bridge,
    )
    server = _LiveUvicorn(app, "127.0.0.1", port)
    server.start()

    try:
        base_url = f"http://127.0.0.1:{port}"
        auth_headers = {"Authorization": f"Bearer {api_key}"}

        async with httpx.AsyncClient(base_url=base_url, timeout=15.0) as http:
            # 1. Health & OAuth metadata on custom domain
            r = await http.get("/health")
            assert r.status_code == 200
            assert r.json() == {"status": "ok"}

            meta = await http.get(
                "/.well-known/oauth-authorization-server",
                headers={"Host": "dots.example.com"},
            )
            assert meta.status_code == 200
            assert meta.json()["authorization_endpoint"] == "https://dots.example.com/authorize"
            assert meta.json()["token_endpoint"] == "https://dots.example.com/token"

            # 2. Native /api/subscriptions rejects unauthenticated, accepts Bearer key
            assert (await http.get("/api/subscriptions")).status_code == 401
            assert (await http.get("/api/subscriptions", headers=auth_headers)).json() == {
                "subscriptions": []
            }

            # 3. OpenAI /v1/models on the EXACT SAME port
            models = await http.get("/v1/models", headers=auth_headers)
            assert models.status_code == 200
            assert models.json()["data"][0]["id"] == "dots"

            # 4. Register subscription and round-trip POST /v1/chat/completions
            whsec = "whsec_" + base64.b64encode(secrets.token_bytes(32)).decode("ascii")
            await bridge.subscribe(
                {
                    "name": "app.message.created",
                    "arguments": {"channel": "default"},
                    "delivery": {
                        "mode": "webhook",
                        "url": "https://example.invalid/hook",
                        "secret": whsec,
                    },
                    "ttlMs": 60_000,
                },
                owner=bridge.owner_user_id,
            )

            async def reply_first_message():
                deadline = time.monotonic() + 5.0
                while time.monotonic() < deadline:
                    rows = await bridge.store.run(
                        lambda db: [dict(row) for row in db.execute("SELECT request_id FROM messages")]
                    )
                    if rows:
                        await bridge.reply_to_app(rows[0]["request_id"], "云端单端口验证通过")
                        return
                    await asyncio.sleep(0.05)
                raise AssertionError("No queued message appeared")

            responder = asyncio.create_task(reply_first_message())
            comp = await http.post(
                "/v1/chat/completions",
                headers=auth_headers,
                json={"model": "dots", "messages": [{"role": "user", "content": "ping"}], "stream": False},
            )
            await responder
            assert comp.status_code == 200
            assert comp.json()["choices"][0]["message"]["content"] == "云端单端口验证通过"

        # 5. WebSocket /v1/responses + dots.subscribe on the EXACT SAME port
        async with ws_connect(
            f"ws://127.0.0.1:{port}/v1/responses",
            additional_headers=auth_headers,
        ) as sock:
            await sock.send(json.dumps({"type": "dots.subscribe", "consumer_id": "cloud-ws-test"}))
            first = json.loads(await asyncio.wait_for(sock.recv(), timeout=5.0))
            assert first["type"] == "dots.subscribed"
            assert first["consumer_id"] == "cloud-ws-test"
    finally:
        server.stop()
