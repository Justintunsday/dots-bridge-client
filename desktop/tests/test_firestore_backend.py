"""Comprehensive tests for FirestoreStore, FirestorePersonalOAuth, and cloud_run/app.py.

Uses an in-memory FakeFirestore enforcing Firestore's transaction read-before-write
invariant so bugs fail loudly before deploying to Google Cloud Run.
"""

from __future__ import annotations

import asyncio
import base64
import hashlib
import json
import secrets
import sys
import time
from pathlib import Path
from typing import Any

import httpx
import pytest
from cryptography.fernet import Fernet
from dots_bridge import DotsBridge
from dots_bridge.models import MessageInput
from mcp.server.auth.provider import AuthorizationParams
from pydantic import AnyUrl

CLOUD_RUN_DIR = Path(__file__).resolve().parents[2] / "cloud_run"
if str(CLOUD_RUN_DIR) not in sys.path:
    sys.path.insert(0, str(CLOUD_RUN_DIR))

import google.cloud.firestore as real_firestore  # noqa: E402
from google.api_core.exceptions import AlreadyExists  # noqa: E402

import app as cloud_app  # noqa: E402
from firestore_auth import FirestorePersonalOAuth  # noqa: E402
from firestore_store import FirestoreStore  # noqa: E402


class _FakeSnapshot:
    def __init__(self, ref: _FakeDocRef, data: dict[str, Any] | None) -> None:
        self.reference = ref
        self.id = ref.id
        self._data = dict(data) if data is not None else None

    @property
    def exists(self) -> bool:
        return self._data is not None

    def to_dict(self) -> dict[str, Any] | None:
        return dict(self._data) if self._data is not None else None


class _FakeDocRef:
    def __init__(self, col: _FakeCollection, doc_id: str) -> None:
        self._col = col
        self.id = doc_id

    def get(self, transaction: _FakeTxn | None = None) -> _FakeSnapshot:
        if transaction is not None:
            transaction._mark_read()
        return _FakeSnapshot(self, self._col._docs.get(self.id))

    def set(self, data: dict[str, Any]) -> None:
        self._col._docs[self.id] = dict(data)

    def create(self, data: dict[str, Any]) -> None:
        if self.id in self._col._docs:
            raise AlreadyExists(f"Document {self.id} already exists")
        self._col._docs[self.id] = dict(data)

    def update(self, data: dict[str, Any]) -> None:
        if self.id not in self._col._docs:
            raise KeyError(self.id)
        self._col._docs[self.id].update(data)

    def delete(self) -> None:
        self._col._docs.pop(self.id, None)


class _FakeQuery:
    def __init__(self, col: _FakeCollection, filters=(), order_by=None, limit=None) -> None:
        self._col = col
        self._filters = list(filters)
        self._order_by = order_by
        self._limit = limit

    def where(self, field: str, op: str, value: Any) -> _FakeQuery:
        return _FakeQuery(self._col, [*self._filters, (field, op, value)], self._order_by, self._limit)

    def order_by(self, field: str) -> _FakeQuery:
        return _FakeQuery(self._col, self._filters, field, self._limit)

    def limit(self, n: int) -> _FakeQuery:
        return _FakeQuery(self._col, self._filters, self._order_by, n)

    def _matches(self, doc: dict[str, Any]) -> bool:
        for field, op, val in self._filters:
            dv = doc.get(field)
            if op == "==" and dv != val:
                return False
            if op == ">" and not (dv is not None and dv > val):
                return False
            if op == "<" and not (dv is not None and dv < val):
                return False
            if op == "<=" and not (dv is not None and dv <= val):
                return False
            if op == "in" and dv not in val:
                return False
        return True

    def stream(self, transaction: _FakeTxn | None = None):
        if transaction is not None:
            transaction._mark_read()
        rows = [
            _FakeSnapshot(_FakeDocRef(self._col, doc_id), data)
            for doc_id, data in list(self._col._docs.items())
            if self._matches(data)
        ]
        if self._order_by:
            rows.sort(key=lambda s: (s.to_dict() or {}).get(self._order_by, 0))
        if self._limit is not None:
            rows = rows[: self._limit]
        return iter(rows)


class _FakeCollection(_FakeQuery):
    def __init__(self, name: str) -> None:
        self.name = name
        self._docs: dict[str, dict[str, Any]] = {}
        super().__init__(self)

    def document(self, doc_id: str) -> _FakeDocRef:
        return _FakeDocRef(self, doc_id)


class _FakeTxn:
    def __init__(self) -> None:
        self._wrote = False
        self._ops: list[tuple[str, _FakeDocRef, dict[str, Any] | None]] = []

    def _mark_read(self) -> None:
        if self._wrote:
            raise AssertionError("Firestore invariant violated: read after write inside transaction!")

    def set(self, ref: _FakeDocRef, data: dict[str, Any]) -> None:
        self._wrote = True
        self._ops.append(("set", ref, dict(data)))

    def update(self, ref: _FakeDocRef, data: dict[str, Any]) -> None:
        self._wrote = True
        self._ops.append(("update", ref, dict(data)))

    def delete(self, ref: _FakeDocRef) -> None:
        self._wrote = True
        self._ops.append(("delete", ref, None))

    def commit(self) -> None:
        for kind, ref, data in self._ops:
            if kind == "set":
                assert data is not None
                ref.set(data)
            elif kind == "update":
                assert data is not None
                ref.update(data)
            elif kind == "delete":
                ref.delete()


class _FakeFirestore:
    def __init__(self) -> None:
        self._cols: dict[str, _FakeCollection] = {}

    def collection(self, name: str) -> _FakeCollection:
        return self._cols.setdefault(name, _FakeCollection(name))

    def transaction(self) -> _FakeTxn:
        return _FakeTxn()


@pytest.fixture(autouse=True)
def patch_transactional(monkeypatch):
    def fake_transactional(fn):
        def wrapper(txn, *args, **kwargs):
            result = fn(txn, *args, **kwargs)
            txn.commit()
            return result

        return wrapper

    monkeypatch.setattr(real_firestore, "transactional", fake_transactional)


async def _fake_webhook_post(url: str, body: bytes, headers: dict[str, str]) -> httpx.Response:
    payload = json.loads(body)
    if payload.get("type") == "verification":
        return httpx.Response(200, json={"challenge": payload["challenge"]})
    return httpx.Response(200, json={"accepted": True})


@pytest.mark.asyncio
async def test_firestore_store_full_bridge_lifecycle_and_restart():
    db = _FakeFirestore()
    settings = cloud_app.load_or_bootstrap_settings(
        db,
        {
            "PUBLIC_BASE_URL": "https://dots-test.run.app",
            "REDIRECT_URI": "https://chatgpt.com/aip/callback",
            "PORT": "8080",
        },
    )
    # Second bootstrap reuses exact same persisted keys from Firestore!
    settings2 = cloud_app.load_or_bootstrap_settings(
        db, {"PUBLIC_BASE_URL": "https://dots-test.run.app", "PORT": "8080"}
    )
    assert settings2.api_key == settings.api_key
    assert settings2.owner_key == settings.owner_key
    assert settings2.storage_key == settings.storage_key
    assert settings2.redirect_uri == "https://chatgpt.com/aip/callback"

    store = FirestoreStore(db, settings.storage_key)
    bridge = DotsBridge(settings, webhook_post=_fake_webhook_post)
    bridge.store = store
    await bridge.initialize()

    # Subscribe twice on two channels to also test revoke read-before-write invariant!
    for ch in ("default", "work"):
        whsec = "whsec_" + base64.b64encode(secrets.token_bytes(32)).decode("ascii")
        await bridge.subscribe(
            {
                "name": "app.message.created",
                "arguments": {"channel": ch},
                "delivery": {"mode": "webhook", "url": f"https://example.invalid/{ch}", "secret": whsec},
                "ttlMs": 60_000,
            },
            owner=bridge.owner_user_id,
        )
    assert len(await bridge.list_subscriptions()) == 2

    # Send message -> claim -> accepted -> progress -> reply -> push -> cancel
    q1 = await bridge.submit(MessageInput(text="你好 Dot", channel="default", idempotency_key="k1"))
    req1 = q1["request_id"]
    assert (await bridge.submit(MessageInput(text="你好 Dot", channel="default", idempotency_key="k1")))["request_id"] == req1

    assert await bridge.process_next() is True
    assert (await bridge.get_message(req1))["delivery_status"] == "accepted"
    assert (await bridge.get_message(req1))["reply_status"] == "pending"

    await bridge.report_progress(req1, "步骤 1", idempotency_key="p1")
    await bridge.reply_to_app(req1, "最终回复 1")
    await bridge.send_to_app("主动推送", idempotency_key="push-1", channel="default")

    q2 = await bridge.submit(MessageInput(text="旧任务", channel="default"))
    q3 = await bridge.submit(MessageInput(text="新任务替代旧任务", channel="default"))
    await bridge.cancel_request(q2["request_id"], superseded_by=q3["request_id"])

    received = await bridge.list_received(after=0, limit=100, channel="default")
    assert [m["kind"] for m in received] == ["progress", "reply", "push", "cancel"]

    assert await bridge.get_consumer_cursor("ios-app", channel="default") == 0
    assert await bridge.acknowledge_received("ios-app", 2, channel="default") == 2
    assert await bridge.get_consumer_cursor("ios-app", channel="default") == 2
    assert len(await bridge.list_received(after=2, limit=100, channel="default")) == 2

    # Multi-subscription revoke must satisfy transaction read-before-write!
    await bridge.revoke_subscriptions()
    assert await bridge.list_subscriptions() == []

    # Storage key mismatch must fail loudly.
    bad_store = FirestoreStore(db, Fernet.generate_key().decode())
    with pytest.raises(Exception) as exc:
        await bad_store.initialize()
    assert getattr(exc.value, "code", "") == "storage_key_mismatch"


@pytest.mark.asyncio
async def test_firestore_oauth_flow_persists_grants_and_rotates_refresh():
    db = _FakeFirestore()
    owner_key = secrets.token_urlsafe(32)
    auth = FirestorePersonalOAuth(
        db=db,
        public_base_url="https://dots-test.run.app",
        owner_key=owner_key,
        redirect_uri="https://chatgpt.com/aip/callback",
    )
    client = await auth.get_client("dots-bridge")
    assert client is not None

    verifier = secrets.token_urlsafe(32)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    consent_url = await auth.authorize(
        client,
        AuthorizationParams(
            state="xyz",
            scopes=["events:read", "messages:reply"],
            code_challenge=challenge,
            redirect_uri=AnyUrl("https://chatgpt.com/aip/callback"),
            redirect_uri_provided_explicitly=True,
            resource="https://dots-test.run.app/mcp",
        ),
    )
    assert consent_url.startswith("https://dots-test.run.app/consent?request_id=")
    req_id = consent_url.split("request_id=", 1)[1]

    # Simulate consent GET + POST in Firestore using Starlette TestClient-like manual calls
    pending_col = db.collection("oauth_pending")
    pending_doc = pending_col.document(auth._digest(req_id))
    pending_doc.update({"csrf_hash": auth._digest("csrf_tok")})

    # Write authorization code directly as _consent_post does
    code = secrets.token_urlsafe(32)
    params_json = pending_doc.get().to_dict()["params"]
    pending_doc.delete()
    db.collection("oauth_codes").document(auth._digest(code)).set(
        {"params": params_json, "expires_at": time.time() + 300}
    )

    loaded_code = await auth.load_authorization_code(client, code)
    assert loaded_code is not None
    tokens = await auth.exchange_authorization_code(client, loaded_code)
    assert (await auth.load_access_token(tokens.access_token)) is not None

    # Refresh token rotates cleanly and retired token reuse revokes grant.
    rt = await auth.load_refresh_token(client, tokens.refresh_token)
    assert rt is not None
    tokens2 = await auth.exchange_refresh_token(client, rt, ["events:read"])
    assert (await auth.load_access_token(tokens2.access_token)) is not None

    revoked_flag = []

    async def on_revoke():
        revoked_flag.append(True)

    auth.on_revoke = on_revoke
    assert await auth.load_refresh_token(client, tokens.refresh_token) is None
    assert revoked_flag == [True]
    assert await auth.load_access_token(tokens2.access_token) is None
