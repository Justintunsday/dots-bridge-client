"""Single-port cloud ASGI entrypoint for uezo/dots-bridge + optional OpenAI Connector.

Designed for Railway, Fly.io, Render, Google Cloud Run, or any VPS with HTTPS termination.
Reuses upstream dots_bridge directly without modifying core protocol or auth logic.
"""

from __future__ import annotations

import os
import sys
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any

import uvicorn
from cryptography.fernet import Fernet
from dots_bridge import Settings, create_app
from dots_bridge.config import write_config
from dots_bridge.connectors import create_openai_connector
from starlette.types import ASGIApp, Receive, Scope, Send


def _parse_bool(value: str | None, *, default: bool = False) -> bool:
    if value is None or not value.strip():
        return default
    return value.strip().lower() in {"1", "true", "yes", "on"}


def _parse_int(
    name: str, default: int, env: dict[str, str] | os._Environ[str] = os.environ
) -> int:
    raw = env.get(name)
    if raw is None or not raw.strip():
        return default
    try:
        return int(raw.strip())
    except ValueError as exc:
        raise SystemExit(f"Invalid integer for environment variable {name}") from exc


def _parse_float(
    name: str, default: float, env: dict[str, str] | os._Environ[str] = os.environ
) -> float:
    raw = env.get(name)
    if raw is None or not raw.strip():
        return default
    try:
        return float(raw.strip())
    except ValueError as exc:
        raise SystemExit(f"Invalid number for environment variable {name}") from exc


def detect_public_base_url(port: int, env: dict[str, str] | os._Environ[str] = os.environ) -> str:
    """Resolve public HTTPS origin from explicit config or platform env variables."""
    if explicit := env.get("PUBLIC_BASE_URL", "").strip():
        return explicit.rstrip("/")
    if railway := env.get("RAILWAY_PUBLIC_DOMAIN", "").strip():
        domain = railway.removeprefix("https://").removeprefix("http://").rstrip("/")
        return f"https://{domain}"
    if render := env.get("RENDER_EXTERNAL_URL", "").strip():
        return render.rstrip("/")
    if fly_app := env.get("FLY_APP_NAME", "").strip():
        return f"https://{fly_app}.fly.dev"
    # Fallback allows local health checks to start before a public domain is attached.
    return f"http://127.0.0.1:{port}"


def load_cloud_settings(
    env: dict[str, str] | os._Environ[str] = os.environ,
) -> tuple[Settings, Path | None]:
    """Load Settings from environment secrets or persistent DATA_DIR/bridge.toml."""
    port = _parse_int("PORT", _parse_int("DOTS_BRIDGE_PORT", 8765, env), env)
    host = env.get("DOTS_BRIDGE_HOST", "0.0.0.0").strip() or "0.0.0.0"
    data_dir = Path(env.get("DATA_DIR", "/data")).expanduser().resolve()
    config_path = Path(env.get("DOTS_BRIDGE_CONFIG", str(data_dir / "bridge.toml"))).expanduser().resolve()
    db_path = Path(env.get("DB_PATH", str(data_dir / "bridge.sqlite3"))).expanduser().resolve()
    public_base_url = detect_public_base_url(port, env)
    redirect_uri = env.get("REDIRECT_URI", "").strip() or None
    client_id = env.get("CLIENT_ID", "dots-bridge").strip() or "dots-bridge"
    owner_user_id = env.get("OWNER_USER_ID", "owner").strip() or "owner"

    owner_key = env.get("DOTS_BRIDGE_OWNER_KEY", "").strip()
    api_key = env.get("DOTS_BRIDGE_API_KEY", "").strip()
    storage_key = env.get("DOTS_BRIDGE_STORAGE_KEY", "").strip()

    has_any_secret_env = bool(owner_key or api_key or storage_key)
    has_all_secret_env = bool(owner_key and api_key and storage_key)

    if has_all_secret_env:
        data_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        settings = Settings(
            public_base_url=public_base_url,
            redirect_uri=redirect_uri,
            client_id=client_id,
            owner_user_id=owner_user_id,
            owner_key=owner_key,
            api_key=api_key,
            storage_key=storage_key,
            db_path=db_path,
            host=host,
            port=port,
            subscription_ttl_seconds=_parse_int("SUBSCRIPTION_TTL_SECONDS", 86400, env),
            reply_timeout_seconds=_parse_int("REPLY_TIMEOUT_SECONDS", 3600, env),
            max_delivery_attempts=_parse_int("MAX_DELIVERY_ATTEMPTS", 5, env),
            retry_base_seconds=_parse_float("RETRY_BASE_SECONDS", 1.0, env),
            worker_interval_seconds=_parse_float("WORKER_INTERVAL_SECONDS", 0.5, env),
        )
        return settings, None

    if config_path.exists():
        # Settings.from_file() applies any DOTS_BRIDGE_* env overrides automatically.
        settings = Settings.from_file(config_path)
        updates: dict[str, Any] = {"host": host, "port": port}
        if env.get("PUBLIC_BASE_URL") or env.get("RAILWAY_PUBLIC_DOMAIN") or env.get("RENDER_EXTERNAL_URL") or env.get("FLY_APP_NAME"):
            updates["public_base_url"] = public_base_url
        if "REDIRECT_URI" in env:
            updates["redirect_uri"] = redirect_uri
        if env.get("CLIENT_ID"):
            updates["client_id"] = client_id
        if env.get("OWNER_USER_ID"):
            updates["owner_user_id"] = owner_user_id
        if env.get("DB_PATH"):
            updates["db_path"] = db_path
        settings = settings.model_copy(update=updates)
        return settings, config_path

    if has_any_secret_env:
        missing = [
            name
            for name, value in (
                ("DOTS_BRIDGE_OWNER_KEY", owner_key),
                ("DOTS_BRIDGE_API_KEY", api_key),
                ("DOTS_BRIDGE_STORAGE_KEY", storage_key),
            )
            if not value
        ]
        raise SystemExit(
            "Missing required secret environment variables: " + ", ".join(missing)
        )

    # First boot with persistent volume and no env secrets: generate private bridge.toml
    # without printing any secret values to container logs.
    config_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    write_config(config_path, public_base_url)
    print(
        f"[dots-bridge-cloud] Generated initial private config at {config_path}. "
        "Secrets were not logged; inspect this file inside the container or set "
        "DOTS_BRIDGE_OWNER_KEY, DOTS_BRIDGE_API_KEY, and DOTS_BRIDGE_STORAGE_KEY.",
        file=sys.stderr,
    )
    settings = Settings.from_file(config_path).model_copy(
        update={
            "host": host,
            "port": port,
            "redirect_uri": redirect_uri,
            "client_id": client_id,
            "owner_user_id": owner_user_id,
            "db_path": db_path,
        }
    )
    return settings, config_path


class CombinedBridgeASGI:
    """Routes /v1/* to the OpenAI-compatible connector and all other paths to dots-bridge."""

    def __init__(self, bridge_app: ASGIApp, connector_app: ASGIApp | None) -> None:
        self.bridge_app = bridge_app
        self.connector_app = connector_app

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] == "lifespan":
            bridge_router = getattr(self.bridge_app, "router", None)
            connector_router = (
                getattr(self.connector_app, "router", None)
                if self.connector_app is not None
                else None
            )
            async with _lifespan(bridge_router, self.bridge_app, connector_router, self.connector_app):
                while True:
                    message = await receive()
                    if message["type"] == "lifespan.startup":
                        await send({"type": "lifespan.startup.complete"})
                    elif message["type"] == "lifespan.shutdown":
                        await send({"type": "lifespan.shutdown.complete"})
                        return
            return

        path = scope.get("path", "")
        if self.connector_app is not None and (path == "/v1" or path.startswith("/v1/")):
            await self.connector_app(scope, receive, send)
            return
        await self.bridge_app(scope, receive, send)


@asynccontextmanager
async def _lifespan(
    bridge_router: Any,
    bridge_app: ASGIApp,
    connector_router: Any,
    connector_app: ASGIApp | None,
):
    if bridge_router is not None and hasattr(bridge_router, "lifespan_context"):
        async with bridge_router.lifespan_context(bridge_app):
            if connector_router is not None and hasattr(connector_router, "lifespan_context"):
                async with connector_router.lifespan_context(connector_app):
                    yield
            else:
                yield
    else:
        yield


def create_cloud_app(
    settings: Settings,
    *,
    enable_connector: bool = True,
    channel: str = "default",
    subscription_id: str | None = None,
    connector_reply_timeout: float = 600.0,
    bridge: Any = None,
    connector_bridge_client: Any = None,
) -> ASGIApp:
    """Compose dots-bridge and optional OpenAI connector on a single HTTP/WS port."""
    bridge_app = create_app(settings, bridge=bridge)
    connector_app: ASGIApp | None = None
    if enable_connector:
        connector_app = create_openai_connector(
            f"http://127.0.0.1:{settings.port}",
            api_key=settings.api_key,
            channel=channel,
            subscription_id=subscription_id or None,
            reply_timeout=connector_reply_timeout,
            client=connector_bridge_client,
        )
    return CombinedBridgeASGI(bridge_app, connector_app)


def main() -> int:
    settings, config_path = load_cloud_settings()
    enable_connector = _parse_bool(os.environ.get("ENABLE_OPENAI_CONNECTOR"), default=True)
    channel = os.environ.get("CHANNEL", "default").strip() or "default"
    subscription_id = os.environ.get("SUBSCRIPTION_ID", "").strip() or None
    connector_timeout = _parse_float("CONNECTOR_REPLY_TIMEOUT", 600.0)

    # Validate Fernet key format early without echoing it.
    Fernet(settings.storage_key.encode())

    print(
        f"[dots-bridge-cloud] Starting on {settings.host}:{settings.port} "
        f"public_base_url={settings.public_base_url} "
        f"redirect_uri={'set' if settings.redirect_uri else 'EMPTY'} "
        f"db_path={settings.db_path} "
        f"config={'env' if config_path is None else config_path} "
        f"openai_connector={'enabled' if enable_connector else 'disabled'}",
        file=sys.stderr,
        flush=True,
    )
    if settings.public_base_url.startswith("http://"):
        print(
            "[dots-bridge-cloud] WARNING: public_base_url is HTTP; set PUBLIC_BASE_URL to your "
            "HTTPS domain before registering the plugin in ChatGPT.",
            file=sys.stderr,
            flush=True,
        )
    if not settings.redirect_uri:
        print(
            "[dots-bridge-cloud] WARNING: REDIRECT_URI is empty; OAuth authorize will stay "
            "disabled until you set REDIRECT_URI to the callback URL shown in ChatGPT.",
            file=sys.stderr,
            flush=True,
        )

    app = create_cloud_app(
        settings,
        enable_connector=enable_connector,
        channel=channel,
        subscription_id=subscription_id,
        connector_reply_timeout=connector_timeout,
    )
    uvicorn.run(
        app,
        host=settings.host,
        port=settings.port,
        workers=1,
        access_log=False,
        proxy_headers=True,
        forwarded_allow_ips="*",
        ws_max_size=300 * 1024,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
