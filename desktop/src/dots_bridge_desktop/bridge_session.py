"""Async communication engine reusing upstream dots_bridge.AsyncBridgeClient + OpenAI Connector."""

from __future__ import annotations

import asyncio
import json
import time
import uuid
from collections.abc import Callable
from typing import Any

import httpx
from dots_bridge import AsyncBridgeClient, BridgeError, ReceivedMessage, ReplyTimeoutError
from websockets.asyncio.client import connect as ws_connect

from .history import ChatHistoryStore


class DotsClientEngine:
    """Bridges UI/CLI callers to dots-bridge native API and OpenAI-compatible connector."""

    def __init__(
        self,
        *,
        bridge_url: str,
        api_key: str,
        history: ChatHistoryStore,
        connector_url: str = "http://127.0.0.1:8766",
        channel: str = "default",
        consumer_id: str = "dots-desktop-client",
        subscription_id: str | None = None,
        reply_timeout: float = 600.0,
        poll_interval: float = 0.5,
        on_event: Callable[[dict[str, Any]], None] | None = None,
        on_log: Callable[[str, str, str], None] | None = None,
    ) -> None:
        self.bridge_url = bridge_url.rstrip("/")
        self.connector_url = connector_url.rstrip("/")
        self.api_key = api_key
        self.history = history
        self.channel = channel
        self.consumer_id = consumer_id
        self.subscription_id = subscription_id or None
        self.reply_timeout = reply_timeout
        self.poll_interval = poll_interval
        self._on_event = on_event
        self._on_log = on_log

        self._client: AsyncBridgeClient | None = None
        self._ws_task: asyncio.Task[None] | None = None
        self._ws_socket: Any = None
        self._ws_turn = 0
        self._ws_streams: dict[str, str] = {}
        self._monitor_task: asyncio.Task[None] | None = None
        self._pending_requests: dict[str, float] = {}
        self._running = False

    def _emit(self, event: dict[str, Any]) -> None:
        if self._on_event is not None:
            self._on_event(event)

    def _log(self, level: str, category: str, message: str) -> None:
        if self._on_log is not None:
            self._on_log(level, category, message)

    async def start_native_receiver(self) -> int:
        await self.stop()
        self._client = AsyncBridgeClient(self.bridge_url, api_key=self.api_key, timeout=15.0)
        await self._client.__aenter__()

        @self._client.on_received
        async def _handle(msg: ReceivedMessage) -> None:
            await self._handle_received_message(msg, transport="native_bridge")

        await self._client.start_receiving(
            consumer_id=self.consumer_id,
            channel=self.channel,
            poll_interval=self.poll_interval,
        )
        cursor = await self._client.get_consumer_cursor(self.consumer_id, channel=self.channel)
        self._running = True
        self._monitor_task = asyncio.create_task(self._monitor_pending_loop())
        self._log("INFO", "RECV", f"已启动原生 AsyncBridgeClient 接收器 consumer_id={self.consumer_id} cursor={cursor}")
        self._emit({"type": "receiver_state", "state": "connected", "cursor": cursor})
        return cursor

    async def stop(self) -> None:
        self._running = False
        if self._monitor_task is not None:
            self._monitor_task.cancel()
            await asyncio.gather(self._monitor_task, return_exceptions=True)
            self._monitor_task = None
        if self._ws_task is not None:
            self._ws_task.cancel()
            await asyncio.gather(self._ws_task, return_exceptions=True)
            self._ws_task = None
            self._ws_socket = None
        if self._client is not None:
            await self._client.aclose()
            self._client = None
        self._emit({"type": "receiver_state", "state": "disconnected"})

    async def check_health(self) -> dict[str, Any]:
        result: dict[str, Any] = {"bridge_ok": False, "connector_ok": False, "subscriptions": []}
        async with httpx.AsyncClient(timeout=5.0, follow_redirects=False) as http:
            try:
                r = await http.get(f"{self.bridge_url}/health")
                result["bridge_ok"] = r.status_code == 200 and r.json().get("status") == "ok"
            except Exception as exc:
                self._log("WARN", "HEALTH", f"Bridge /health 不可达: {type(exc).__name__}")
            try:
                r = await http.get(f"{self.connector_url}/health")
                result["connector_ok"] = r.status_code == 200 and r.json().get("status") == "ok"
            except Exception:
                result["connector_ok"] = False
        if result["bridge_ok"] and self.api_key:
            try:
                async with AsyncBridgeClient(self.bridge_url, api_key=self.api_key) as client:
                    result["subscriptions"] = await client.list_subscriptions()
            except Exception as exc:
                self._log("ERROR", "SUBS", f"获取订阅失败: {exc}")
        return result

    async def send_native(self, text: str, *, idempotency_key: str | None = None) -> dict[str, Any]:
        if self._client is None:
            await self.start_native_receiver()
        assert self._client is not None
        key = idempotency_key or f"desktop-{uuid.uuid4().hex}"
        self._log("NET", "SEND", f"POST /api/messages channel={self.channel} len={len(text)}")
        queued = await self._client.send_message(
            text,
            channel=self.channel,
            subscription_id=self.subscription_id,
            metadata={"source": "dots-bridge-desktop", "consumer_id": self.consumer_id},
            idempotency_key=key,
        )
        req_id = queued["request_id"]
        self._pending_requests[req_id] = time.monotonic()
        self.history.add_entry(
            role="user",
            text=text,
            request_id=req_id,
            event_id=queued.get("event_id"),
            delivery_status=queued.get("delivery_status"),
            reply_status=queued.get("reply_status"),
            transport="native_bridge",
        )
        self._log(
            "NET",
            "SEND",
            f"HTTP 202 已入队（并非 Dot 已回复）request_id={req_id} delivery={queued.get('delivery_status')} reply={queued.get('reply_status')}",
        )
        self._emit({"type": "user_sent", "message": queued})
        return queued

    async def inspect_request(self, request_id: str) -> dict[str, Any]:
        """Inspect request status & responses without resending."""
        async with AsyncBridgeClient(self.bridge_url, api_key=self.api_key) as client:
            status = await client.get_message(request_id)
            responses = await client.list_response_messages(request_id)
        self.history.update_user_request(
            request_id,
            delivery_status=status.get("delivery_status"),
            reply_status=status.get("reply_status"),
            error=status.get("error"),
            superseded_by=status.get("superseded_by"),
        )
        for msg in responses:
            await self._handle_received_message(msg, transport="native_bridge")
        self._emit({"type": "request_status", "status": status})
        return status

    async def _handle_received_message(self, msg: ReceivedMessage, *, transport: str) -> None:
        if not self.history.mark_seen(msg.id):
            self._log("INFO", "DEDUP", f"忽略重复收据 msg_id={msg.id} seq={msg.sequence}")
            return
        text = msg.text
        if msg.kind == "cancel":
            text = (
                f"请求 {msg.request_id} 已被新请求 {msg.superseded_by} 取代。"
                if msg.superseded_by
                else f"请求 {msg.request_id} 已取消。"
            )
            if msg.request_id:
                self._pending_requests.pop(msg.request_id, None)
                self.history.update_user_request(
                    msg.request_id,
                    reply_status="cancelled",
                    superseded_by=msg.superseded_by,
                )
        elif msg.kind == "reply" and msg.request_id:
            self._pending_requests.pop(msg.request_id, None)
            self.history.update_user_request(
                msg.request_id,
                delivery_status="accepted",
                reply_status="replied",
            )

        self.history.add_entry(
            role=msg.kind,
            text=text,
            request_id=msg.request_id,
            bridge_message_id=msg.id,
            sequence=msg.sequence,
            superseded_by=msg.superseded_by,
            transport=transport,
            metadata=msg.metadata,
        )
        self._log(
            "EVENT",
            "RECV",
            f"收到 {msg.kind} seq={msg.sequence} msg_id={msg.id} request_id={msg.request_id}",
        )
        self._emit({"type": "received", "message": msg.model_dump(mode="json")})

    async def _monitor_pending_loop(self) -> None:
        while self._running:
            await asyncio.sleep(2.0)
            if not self._pending_requests or self._client is None:
                continue
            now = time.monotonic()
            for req_id, started in list(self._pending_requests.items()):
                try:
                    status = await self._client.get_message(req_id)
                except Exception:
                    continue
                reply_status = status.get("reply_status")
                if reply_status == "pending" and (now - started) > self.reply_timeout:
                    reply_status = "client_timeout"
                    self._pending_requests.pop(req_id, None)
                    self._log("WARN", "TIMEOUT", f"请求 {req_id} 超过客户端等待超时（未取消）")
                elif reply_status in {"replied", "expired", "cancelled"}:
                    self._pending_requests.pop(req_id, None)
                self.history.update_user_request(
                    req_id,
                    delivery_status=status.get("delivery_status"),
                    reply_status=reply_status,
                    error=status.get("error"),
                    superseded_by=status.get("superseded_by"),
                )
                self._emit({"type": "request_status", "status": {**status, "reply_status": reply_status}})

    # --- OpenAI-compatible Connector Protocols (REST / SSE / WebSocket) ---

    async def send_openai_rest(self, text: str) -> dict[str, Any]:
        self._log("NET", "REST", f"POST {self.connector_url}/v1/chat/completions (stream=false)")
        async with httpx.AsyncClient(
            base_url=self.connector_url,
            headers={"Authorization": f"Bearer {self.api_key}"},
            timeout=self.reply_timeout + 30,
            follow_redirects=False,
        ) as http:
            resp = await http.post(
                "/v1/chat/completions",
                json={"model": "dots", "messages": [{"role": "user", "content": text}], "stream": False},
            )
            req_id = resp.headers.get("x-dots-request-id")
            if not resp.is_success:
                raise BridgeError(f"http_{resp.status_code}", resp.text, resp.status_code)
            body = resp.json()
            self.history.add_entry(
                role="user", text=text, request_id=req_id, delivery_status="accepted",
                reply_status="cancelled" if (body.get("dots_bridge") or {}).get("kind") == "cancel" else "replied",
                transport="openai_rest",
            )
            if (body.get("dots_bridge") or {}).get("kind") == "cancel":
                sup = body["dots_bridge"].get("superseded_by")
                self.history.add_entry(
                    role="cancel",
                    text=f"请求 {req_id} 已被 {sup} 取代。",
                    request_id=req_id,
                    superseded_by=sup,
                    transport="openai_rest",
                )
            else:
                answer = body["choices"][0]["message"]["content"]
                self.history.add_entry(role="reply", text=answer, request_id=req_id, transport="openai_rest")
            self._emit({"type": "openai_rest_done", "request_id": req_id, "body": body})
            return body

    async def send_openai_sse(self, text: str) -> list[dict[str, Any]]:
        self._log("NET", "SSE", f"POST {self.connector_url}/v1/chat/completions (stream=true)")
        events: list[dict[str, Any]] = []
        async with httpx.AsyncClient(
            base_url=self.connector_url,
            headers={"Authorization": f"Bearer {self.api_key}"},
            timeout=self.reply_timeout + 30,
            follow_redirects=False,
        ) as http:
            async with http.stream(
                "POST",
                "/v1/chat/completions",
                json={"model": "dots", "messages": [{"role": "user", "content": text}], "stream": True},
            ) as resp:
                req_id = resp.headers.get("x-dots-request-id")
                if not resp.is_success:
                    raw = (await resp.aread()).decode("utf-8", errors="replace")
                    raise BridgeError(f"http_{resp.status_code}", raw, resp.status_code)
                self.history.add_entry(
                    role="user", text=text, request_id=req_id, delivery_status="delivering",
                    reply_status="pending", transport="openai_sse",
                )
                async for line in resp.aiter_lines():
                    if not line.startswith("data: "):
                        continue
                    data = line[6:].strip()
                    if data == "[DONE]":
                        break
                    frame = json.loads(data)
                    if "error" in frame:
                        err = frame["error"]
                        if err.get("code") == "bridge_reply_timeout":
                            raise ReplyTimeoutError(err.get("request_id") or req_id or "unknown")
                        raise BridgeError(err.get("code", "sse_error"), err.get("message", "SSE error"), 502)
                    meta = frame.get("dots_bridge")
                    if not meta:
                        continue
                    events.append(frame)
                    kind = meta.get("kind", "reply")
                    msg_id = meta.get("message_id")
                    seq = meta.get("sequence")
                    if msg_id and not self.history.mark_seen(msg_id):
                        continue
                    content = ((frame.get("choices") or [{}])[0].get("delta") or {}).get("content", "")
                    if kind == "progress":
                        content = content.rstrip("\n")
                    elif kind == "reply" and req_id:
                        self.history.update_user_request(req_id, delivery_status="accepted", reply_status="replied")
                    elif kind == "cancel" and req_id:
                        self.history.update_user_request(
                            req_id, reply_status="cancelled", superseded_by=meta.get("superseded_by")
                        )
                        content = f"请求 {req_id} 已取消（superseded_by={meta.get('superseded_by')}）"
                    self.history.add_entry(
                        role=kind,
                        text=content,
                        request_id=meta.get("request_id") or req_id,
                        bridge_message_id=msg_id,
                        sequence=seq,
                        superseded_by=meta.get("superseded_by"),
                        transport="openai_sse",
                    )
                    self._emit({"type": "openai_sse_event", "kind": kind, "text": content, "meta": meta})
        return events

    async def start_openai_websocket(self) -> None:
        await self.stop()
        self._running = True
        ws_url = self.connector_url.replace("https://", "wss://").replace("http://", "ws://") + "/v1/responses"

        async def runner() -> None:
            attempt = 0
            while self._running:
                try:
                    self._log("NET", "WS", f"连接 {ws_url} (consumer_id={self.consumer_id})")
                    async with ws_connect(
                        ws_url,
                        additional_headers={"Authorization": f"Bearer {self.api_key}"},
                        max_size=1024 * 1024,
                    ) as sock:
                        self._ws_socket = sock
                        attempt = 0
                        await sock.send(json.dumps({"type": "dots.subscribe", "consumer_id": self.consumer_id}))
                        phases: dict[str, str] = {}
                        buffers: dict[str, str] = {}
                        async for raw in sock:
                            ev = json.loads(raw)
                            ev_type = ev.get("type")
                            if ev_type == "dots.subscribed":
                                self._emit({"type": "receiver_state", "state": "connected", "cursor": ev.get("cursor", 0)})
                                self._log("EVENT", "WS", f"dots.subscribed cursor={ev.get('cursor')}")
                            elif ev_type == "dots.push":
                                msg = ReceivedMessage.model_validate(ev["message"])
                                await self._handle_received_message(msg, transport="openai_ws")
                                await sock.send(json.dumps({"type": "dots.push.ack", "message_id": msg.id}))
                            elif ev_type == "response.output_item.added":
                                item = ev.get("item") or {}
                                phases[item["id"]] = item.get("phase", "final_answer")
                                buffers[item["id"]] = ""
                            elif ev_type == "response.output_text.delta":
                                item_id = ev["item_id"]
                                buffers[item_id] = buffers.get(item_id, "") + ev.get("delta", "")
                            elif ev_type == "response.output_item.done":
                                item = ev.get("item") or {}
                                item_id = item["id"]
                                phase = item.get("phase") or phases.pop(item_id, "final_answer")
                                txt = buffers.pop(item_id, "")
                                if phase == "commentary" and txt:
                                    self.history.add_entry(
                                        role="progress", text=txt, request_id=ev.get("stream_id"), transport="openai_ws"
                                    )
                                    self._emit({"type": "ws_progress", "text": txt, "stream_id": ev.get("stream_id")})
                            elif ev_type == "response.completed":
                                resp = ev.get("response") or {}
                                meta = resp.get("metadata") or {}
                                req_id = meta.get("dots_bridge_request_id") or ev.get("stream_id")
                                if resp.get("status") == "cancelled" or meta.get("dots_bridge_kind") == "cancel":
                                    sup = meta.get("dots_bridge_superseded_by")
                                    self.history.add_entry(
                                        role="cancel", text=f"请求已取消（superseded_by={sup}）",
                                        request_id=req_id, superseded_by=sup, transport="openai_ws",
                                    )
                                    self._emit({"type": "ws_cancel", "request_id": req_id, "superseded_by": sup})
                                else:
                                    final_text = ""
                                    for out_item in resp.get("output") or []:
                                        if out_item.get("phase") in (None, "final_answer"):
                                            for part in out_item.get("content") or []:
                                                final_text += part.get("text", "")
                                    self.history.add_entry(
                                        role="reply", text=final_text, request_id=req_id, transport="openai_ws"
                                    )
                                    self._emit({"type": "ws_reply", "request_id": req_id, "text": final_text})
                            elif ev_type in {"response.failed", "error"}:
                                self._log("ERROR", "WS", f"{ev_type}: {json.dumps(ev, ensure_ascii=False)}")
                                self._emit({"type": "ws_error", "event": ev})
                except asyncio.CancelledError:
                    break
                except Exception as exc:
                    self._ws_socket = None
                    attempt += 1
                    delay = min(1.0 * (2 ** min(attempt - 1, 5)), 30.0)
                    self._log("WARN", "WS", f"WebSocket 断开 ({type(exc).__name__})，{delay:.1f}s 后重连")
                    self._emit({"type": "receiver_state", "state": "reconnecting", "attempt": attempt})
                    await asyncio.sleep(delay)

        self._ws_task = asyncio.create_task(runner(), name="dots-desktop-ws")

    async def send_openai_ws_message(self, text: str) -> str:
        if self._ws_socket is None:
            raise RuntimeError("WebSocket 尚未连接，请先启动 WebSocket 接收器。")
        self._ws_turn += 1
        stream_id = f"desktop_turn_{self._ws_turn}"
        self.history.add_entry(
            role="user", text=text, request_id=stream_id, delivery_status="delivering",
            reply_status="pending", transport="openai_ws",
        )
        await self._ws_socket.send(
            json.dumps(
                {"type": "response.create", "model": "dots", "input": text, "stream_id": stream_id},
                ensure_ascii=False,
            )
        )
        self._log("NET", "WS", f"发送 response.create stream_id={stream_id}")
        return stream_id
