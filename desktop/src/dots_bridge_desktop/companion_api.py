"""Optional authenticated Companion Control API allowing the iOS app to control the Bridge host."""

from __future__ import annotations

import argparse
import secrets
from pathlib import Path

import uvicorn
from starlette.applications import Starlette
from starlette.requests import Request
from starlette.responses import JSONResponse
from starlette.routing import Route

from .manager import BridgeProcessManager


def create_companion_app(manager: BridgeProcessManager) -> Starlette:
    def authorize(request: Request) -> JSONResponse | None:
        settings = manager.load_settings()
        if settings is None:
            return JSONResponse({"code": "unconfigured", "message": "bridge.toml 尚未初始化"}, 503)
        scheme, _, token = request.headers.get("authorization", "").partition(" ")
        if scheme.lower() != "bearer" or not secrets.compare_digest(
            token.encode(), settings.api_key.encode()
        ):
            return JSONResponse({"code": "unauthorized", "message": "API Key 无效"}, 401)
        return None

    async def status(request: Request) -> JSONResponse:
        if err := authorize(request):
            return err
        return JSONResponse(manager.status_dict())

    async def bridge_start(request: Request) -> JSONResponse:
        if err := authorize(request):
            return err
        manager.start_bridge()
        return JSONResponse(manager.status_dict())

    async def bridge_stop(request: Request) -> JSONResponse:
        if err := authorize(request):
            return err
        manager.stop_bridge()
        return JSONResponse(manager.status_dict())

    async def connector_start(request: Request) -> JSONResponse:
        if err := authorize(request):
            return err
        manager.start_connector()
        return JSONResponse(manager.status_dict())

    async def connector_stop(request: Request) -> JSONResponse:
        if err := authorize(request):
            return err
        manager.stop_connector()
        return JSONResponse(manager.status_dict())

    async def tunnel_start(request: Request) -> JSONResponse:
        if err := authorize(request):
            return err
        try:
            body = await request.json()
        except Exception:
            body = {}
        provider = body.get("provider", "ngrok") if isinstance(body, dict) else "ngrok"
        try:
            manager.start_tunnel(provider=provider)
        except Exception as exc:
            return JSONResponse({"code": "tunnel_error", "message": str(exc)}, 400)
        return JSONResponse(manager.status_dict())

    async def tunnel_stop(request: Request) -> JSONResponse:
        if err := authorize(request):
            return err
        manager.stop_tunnel()
        return JSONResponse(manager.status_dict())

    return Starlette(
        routes=[
            Route("/control/status", status, methods=["GET"]),
            Route("/control/bridge/start", bridge_start, methods=["POST"]),
            Route("/control/bridge/stop", bridge_stop, methods=["POST"]),
            Route("/control/connector/start", connector_start, methods=["POST"]),
            Route("/control/connector/stop", connector_stop, methods=["POST"]),
            Route("/control/tunnel/start", tunnel_start, methods=["POST"]),
            Route("/control/tunnel/stop", tunnel_stop, methods=["POST"]),
        ]
    )


def main() -> int:
    parser = argparse.ArgumentParser(description="Dots Bridge Companion Control API for iOS client")
    parser.add_argument("--config", default="bridge.toml", help="Path to bridge.toml")
    parser.add_argument("--host", default="0.0.0.0", help="Bind host (default: 0.0.0.0 for LAN)")
    parser.add_argument("--port", type=int, default=8767, help="Bind port (default: 8767)")
    args = parser.parse_args()
    manager = BridgeProcessManager(Path(args.config))
    uvicorn.run(create_companion_app(manager), host=args.host, port=args.port, workers=1, access_log=False)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
