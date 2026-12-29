"""Cloud Run single-port ASGI server backed permanently by Firestore Enterprise.

Combines upstream uezo/dots-bridge (MCP/OAuth + /api/*) and the optional
OpenAI-compatible connector (/v1/*) on one HTTPS endpoint. All persistent state
(subscriptions, messages, receipts, consumer cursors, OAuth tokens, and runtime
owner/api/storage keys) lives in Google Cloud Firestore Enterprise.
"""

from __future__ import annotations

import json
import os
import secrets
import sys
import types
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit

# Cloud Run's slim python313 base image omits libsqlite3.so.0. All persistence
# lives in Firestore Enterprise; stub sqlite3 only when unavailable so upstream
# dots_bridge modules can be imported purely for their protocol/ASGI logic.
try:
    import sqlite3 as _real_sqlite3  # noqa: F401
except ImportError:
    _stub = types.ModuleType("sqlite3")
    _stub.Connection = object  # type: ignore[attr-defined]
    _stub.Row = object  # type: ignore[attr-defined]
    _stub.Error = Exception  # type: ignore[attr-defined]
    _stub.OperationalError = Exception  # type: ignore[attr-defined]
    _stub.SQLITE_BUSY = 5  # type: ignore[attr-defined]

    def _disabled_connect(*_args: Any, **_kwargs: Any) -> Any:
        raise RuntimeError("SQLite is disabled in Cloud Run Firestore mode")

    _stub.connect = _disabled_connect  # type: ignore[attr-defined]
    sys.modules["sqlite3"] = _stub

import uvicorn
from cryptography.fernet import Fernet
from dots_bridge import DotsBridge, Settings
from dots_bridge.app import RequestGuard
from dots_bridge.connectors import create_openai_connector
from dots_bridge.errors import BridgeError
from dots_bridge.mcp import create_mcp
from dots_bridge.models import MessageInput, ReceivedAcknowledgement, ReceivedQuery
from google.api_core.exceptions import AlreadyExists
from google.cloud import firestore
from pydantic import ValidationError
from starlette.applications import Starlette
from starlette.middleware import Middleware
from starlette.middleware.trustedhost import TrustedHostMiddleware
from starlette.requests import Request
from starlette.responses import JSONResponse
from starlette.routing import Mount, Route
from starlette.types import ASGIApp, Receive, Scope, Send

from firestore_auth import FirestorePersonalOAuth
from firestore_store import FirestoreStore

CONFIG_COLLECTION = "dots_bridge_config"
CONFIG_DOCUMENT = "runtime"


def _parse_bool(value: str | None, *, default: bool = True) -> bool:
    if value is None or not value.strip():
        return default
    return value.strip().lower() in {"1", "true", "yes", "on"}


def _invalid_json() -> None:
    raise ValueError("Non-finite JSON number")


def load_or_bootstrap_settings(
    db: firestore.Client,
    env: dict[str, str] | os._Environ[str] = os.environ,
) -> Settings:
    """Load secrets and runtime config from env or server-only Firestore doc."""
    port = int(env.get("PORT", "8080"))
    host = env.get("DOTS_BRIDGE_HOST", "0.0.0.0")

    doc_ref = db.collection(CONFIG_COLLECTION).document(CONFIG_DOCUMENT)
    snap = doc_ref.get()
    stored: dict[str, Any] = snap.to_dict() or {} if snap.exists else {}

    if not stored:
        generated = {
            "owner_key": env.get("DOTS_BRIDGE_OWNER_KEY") or secrets.token_urlsafe(32),
            "api_key": env.get("DOTS_BRIDGE_API_KEY") or secrets.token_urlsafe(32),
            "storage_key": env.get("DOTS_BRIDGE_STORAGE_KEY") or Fernet.generate_key().decode(),
            "public_base_url": env.get("PUBLIC_BASE_URL", "").strip().rstrip("/"),
            "redirect_uri": env.get("REDIRECT_URI", "").strip(),
            "client_id": env.get("CLIENT_ID", "dots-bridge").strip() or "dots-bridge",
            "owner_user_id": env.get("OWNER_USER_ID", "owner").strip() or "owner",
        }
        try:
            doc_ref.create(generated)
            stored = generated
            print(
                "[dots-bridge-gcp] Initialized runtime config in Firestore "
                f"({CONFIG_COLLECTION}/{CONFIG_DOCUMENT}). Secrets are never logged.",
                file=sys.stderr,
                flush=True,
            )
        except AlreadyExists:
            stored = doc_ref.get().to_dict() or {}

    owner_key = (env.get("DOTS_BRIDGE_OWNER_KEY") or stored.get("owner_key") or "").strip()
    api_key = (env.get("DOTS_BRIDGE_API_KEY") or stored.get("api_key") or "").strip()
    storage_key = (env.get("DOTS_BRIDGE_STORAGE_KEY") or stored.get("storage_key") or "").strip()

    public_base_url = (
        env.get("PUBLIC_BASE_URL", "").strip().rstrip("/")
        or str(stored.get("public_base_url") or "").strip().rstrip("/")
        or f"http://127.0.0.1:{port}"
    )
    redirect_uri = (
        env["REDIRECT_URI"].strip()
        if "REDIRECT_URI" in env
        else str(stored.get("redirect_uri") or "").strip()
    ) or None
    client_id = (
        env.get("CLIENT_ID", "").strip()
        or str(stored.get("client_id") or "").strip()
        or "dots-bridge"
    )
    owner_user_id = (
        env.get("OWNER_USER_ID", "").strip()
        or str(stored.get("owner_user_id") or "").strip()
        or "owner"
    )

    return Settings(
        public_base_url=public_base_url,
        redirect_uri=redirect_uri,
        client_id=client_id,
        owner_user_id=owner_user_id,
        owner_key=owner_key,
        api_key=api_key,
        storage_key=storage_key,
        db_path=Path("/tmp/unused-firestore-mode.sqlite3"),
        host=host,
        port=port,
        subscription_ttl_seconds=int(env.get("SUBSCRIPTION_TTL_SECONDS", "86400")),
        reply_timeout_seconds=int(env.get("REPLY_TIMEOUT_SECONDS", "3600")),
        max_delivery_attempts=int(env.get("MAX_DELIVERY_ATTEMPTS", "5")),
        retry_base_seconds=float(env.get("RETRY_BASE_SECONDS", "1.0")),
        worker_interval_seconds=float(env.get("WORKER_INTERVAL_SECONDS", "0.5")),
    )


def create_firestore_bridge_app(
    settings: Settings,
    db: firestore.Client,
    *,
    extra_allowed_hosts: list[str] | None = None,
    start_worker: bool = True,
) -> Starlette:
    """Assemble upstream FastMCP/Starlette app backed by FirestoreStore & FirestorePersonalOAuth."""
    bridge = DotsBridge(settings)
    bridge.store = FirestoreStore(db, settings.storage_key)

    auth = FirestorePersonalOAuth(
        db=db,
        public_base_url=settings.public_base_url,
        owner_key=settings.owner_key,
        redirect_uri=settings.redirect_uri,
        client_id=settings.client_id,
        owner_user_id=settings.owner_user_id,
    )
    auth.on_revoke = bridge.revoke_subscriptions
    mcp = create_mcp(bridge, auth)

    public = urlsplit(settings.public_base_url)
    local_origins = {
        f"http://127.0.0.1:{settings.port}",
        f"http://localhost:{settings.port}",
        f"http://[::1]:{settings.port}",
    }
    allowed_hosts_set = {public.hostname, "127.0.0.1", "localhost", "::1"}
    for h in extra_allowed_hosts or []:
        if h.strip():
            allowed_hosts_set.add(h.strip())
    allowed_hosts = sorted(h for h in allowed_hosts_set if h)

    mcp_app = mcp.http_app(
        path="/mcp",
        json_response=True,
        stateless_http=True,
        allowed_hosts=allowed_hosts,
        allowed_origins=[settings.public_base_url, *local_origins],
    )

    def authorize(request: Request) -> None:
        scheme, _, token = request.headers.get("authorization", "").partition(" ")
        if scheme.lower() != "bearer" or not secrets.compare_digest(
            token.encode(), settings.api_key.encode()
        ):
            raise BridgeError(
                "unauthorized", "Invalid or missing application API credentials.", 401
            )

    async def root(request: Request) -> JSONResponse:
        return JSONResponse(
            {
                "service": "dots-bridge-cloud",
                "status": "ok",
                "database": "firestore-enterprise",
                "mcp_url": f"{settings.public_base_url}/mcp",
                "oauth_redirect_configured": bool(settings.redirect_uri),
                "openai_connector": "/v1",
            }
        )

    async def health(request: Request) -> JSONResponse:
        return JSONResponse({"status": "ok", "database": "firestore-enterprise"})

    async def subscriptions(request: Request) -> JSONResponse:
        authorize(request)
        return JSONResponse({"subscriptions": await bridge.list_subscriptions()})

    async def parse_json(request: Request) -> Any:
        if request.headers.get("content-type", "").split(";")[0].strip() != "application/json":
            raise BridgeError("invalid_content_type", "Expected application/json.", 415)
        try:
            return json.loads(await request.body(), parse_constant=lambda _v: _invalid_json())
        except (ValueError, UnicodeError, RecursionError):
            raise BridgeError("invalid_json", "Expected a valid JSON request body.", 400) from None

    async def submit(request: Request) -> JSONResponse:
        authorize(request)
        payload = await parse_json(request)
        try:
            message = MessageInput.model_validate(payload)
        except ValidationError:
            raise BridgeError(
                "invalid_message", "Invalid message fields; check text, channel and metadata.", 422
            ) from None
        return JSONResponse(await bridge.submit(message), status_code=202)

    async def get_message(request: Request) -> JSONResponse:
        authorize(request)
        return JSONResponse(await bridge.get_message(request.path_params["request_id"]))

    def query_parameters(request: Request, allowed: set[str]) -> dict[str, str]:
        query = dict(request.query_params)
        if set(query) - allowed or len(query) != len(request.query_params.multi_items()):
            raise BridgeError(
                "invalid_received_query", "Invalid or repeated query parameters.", 422
            )
        return query

    async def response_messages(request: Request) -> JSONResponse:
        authorize(request)
        query = query_parameters(request, {"after", "limit"})
        try:
            validated = ReceivedQuery(
                after=int(query.get("after", 0)), limit=int(query.get("limit", 100))
            )
        except (ValueError, ValidationError):
            raise BridgeError("invalid_received_query", "Invalid after or limit.", 422) from None
        return JSONResponse(
            {
                "messages": await bridge.list_response_messages(
                    request.path_params["request_id"], after=validated.after, limit=validated.limit
                )
            }
        )

    async def received(request: Request) -> JSONResponse:
        authorize(request)
        query = query_parameters(request, {"after", "limit", "channel"})
        try:
            after = int(query.get("after", 0))
            limit = int(query.get("limit", 100))
        except ValueError:
            raise BridgeError(
                "invalid_received_query", "after and limit must be integers.", 422
            ) from None
        return JSONResponse(
            {
                "messages": await bridge.list_received(
                    after=after, limit=limit, channel=query.get("channel")
                )
            }
        )

    async def consumer_cursor(request: Request) -> JSONResponse:
        authorize(request)
        query = query_parameters(request, {"channel"})
        cursor = await bridge.get_consumer_cursor(
            request.path_params["consumer_id"], channel=query.get("channel")
        )
        return JSONResponse({"cursor": cursor})

    async def acknowledge(request: Request) -> JSONResponse:
        authorize(request)
        payload = await parse_json(request)
        try:
            acknowledgement = ReceivedAcknowledgement.model_validate(payload)
        except ValidationError:
            raise BridgeError(
                "invalid_received_cursor", "Invalid sequence or channel.", 422
            ) from None
        cursor = await bridge.acknowledge_received(
            request.path_params["consumer_id"], **acknowledgement.model_dump()
        )
        return JSONResponse({"cursor": cursor})

    async def delete_subscription(request: Request) -> JSONResponse:
        authorize(request)
        await bridge.initialize()
        await bridge.store.delete_subscription(
            request.path_params["subscription_id"], bridge.owner_user_id
        )
        return JSONResponse({})

    async def bridge_error(_request: Request, exc: BridgeError) -> JSONResponse:
        headers = {"WWW-Authenticate": "Bearer"} if exc.status_code == 401 else None
        return JSONResponse(
            {"code": exc.code, "message": exc.message}, exc.status_code, headers=headers
        )

    @asynccontextmanager
    async def lifespan(_app):
        await bridge.initialize()
        async with mcp_app.router.lifespan_context(mcp_app):
            try:
                if start_worker:
                    await bridge.start()
                yield
            finally:
                await bridge.close()

    return Starlette(
        routes=[
            Route("/", root),
            Route("/health", health),
            Route("/api/subscriptions", subscriptions),
            Route("/api/subscriptions/{subscription_id}", delete_subscription, methods=["DELETE"]),
            Route("/api/messages", submit, methods=["POST"]),
            Route("/api/messages/{request_id}", get_message),
            Route("/api/messages/{request_id}/responses", response_messages),
            Route("/api/received", received),
            Route("/api/consumers/{consumer_id}", consumer_cursor),
            Route("/api/consumers/{consumer_id}/ack", acknowledge, methods=["POST"]),
            Mount("/", app=mcp_app),
        ],
        lifespan=lifespan,
        exception_handlers={BridgeError: bridge_error},
        middleware=[
            Middleware(TrustedHostMiddleware, allowed_hosts=allowed_hosts),
            Middleware(RequestGuard, allowed_origins={settings.public_base_url, *local_origins}),
        ],
    )


class CombinedASGI:
    """Routes /v1/* to the OpenAI connector and everything else to dots-bridge."""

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
            async with bridge_router.lifespan_context(self.bridge_app):
                if connector_router is not None:
                    async with connector_router.lifespan_context(self.connector_app):
                        await _handle_lifespan(receive, send)
                else:
                    await _handle_lifespan(receive, send)
            return

        path = scope.get("path", "")
        if self.connector_app is not None and (path == "/v1" or path.startswith("/v1/")):
            await self.connector_app(scope, receive, send)
            return
        await self.bridge_app(scope, receive, send)


async def _handle_lifespan(receive: Receive, send: Send) -> None:
    while True:
        message = await receive()
        if message["type"] == "lifespan.startup":
            await send({"type": "lifespan.startup.complete"})
        elif message["type"] == "lifespan.shutdown":
            await send({"type": "lifespan.shutdown.complete"})
            return


def build_app() -> tuple[ASGIApp, Settings]:
    project_id = os.environ.get("GOOGLE_CLOUD_PROJECT") or os.environ.get("GCP_PROJECT")
    database_id = os.environ.get("FIRESTORE_DATABASE_ID", "dots-bridge-db")
    db = firestore.Client(project=project_id, database=database_id)
    settings = load_or_bootstrap_settings(db)
    extra_hosts = [
        h.strip() for h in os.environ.get("EXTRA_ALLOWED_HOSTS", "").split(",") if h.strip()
    ]
    bridge_app = create_firestore_bridge_app(settings, db, extra_allowed_hosts=extra_hosts)

    enable_connector = _parse_bool(os.environ.get("ENABLE_OPENAI_CONNECTOR"), default=True)
    connector_app: ASGIApp | None = None
    if enable_connector:
        connector_app = create_openai_connector(
            f"http://127.0.0.1:{settings.port}",
            api_key=settings.api_key,
            channel=os.environ.get("CHANNEL", "default").strip() or "default",
            reply_timeout=float(os.environ.get("CONNECTOR_REPLY_TIMEOUT", "600")),
        )
    return CombinedASGI(bridge_app, connector_app), settings


def main() -> int:
    app, settings = build_app()
    print(
        f"[dots-bridge-gcp] Starting on {settings.host}:{settings.port} "
        f"public_base_url={settings.public_base_url} "
        f"redirect_uri={'set' if settings.redirect_uri else 'EMPTY'} "
        f"db=firestore({os.environ.get('FIRESTORE_DATABASE_ID', 'dots-bridge-db')})",
        file=sys.stderr,
        flush=True,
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
