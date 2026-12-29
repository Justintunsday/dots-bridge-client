"""Transactional Firestore Enterprise backend matching uezo/dots-bridge Store contract.

Stores subscriptions (with Fernet-encrypted webhook destinations), messages,
received_messages (progress/reply/push/cancel), consumer cursors, and bridge_meta
in Google Cloud Firestore so state survives Cloud Run restarts and scale-to-zero.
"""

from __future__ import annotations

import asyncio
import hashlib
import json
import time
from typing import Any
from uuid import uuid4

from cryptography.fernet import Fernet, InvalidToken
from dots_bridge.errors import BridgeError
from dots_bridge.store import public_received
from google.api_core.exceptions import AlreadyExists
from google.cloud import firestore

COL_META = "bridge_meta"
COL_SUBS = "subscriptions"
COL_MESSAGES = "messages"
COL_RECEIVED = "received_messages"
COL_CONSUMERS = "received_consumers"
COL_IDEMPOTENCY = "message_idempotency"
COL_PUSH_KEYS = "push_idempotency"
COL_PROGRESS_KEYS = "progress_idempotency"


def _doc_key(*parts: str) -> str:
    """Deterministic safe Firestore document ID (never contains '/')."""
    raw = "\x00".join(parts).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


class FirestoreStore:
    """Drop-in async Firestore replacement for dots_bridge.store.Store."""

    def __init__(self, db: firestore.Client, storage_key: str) -> None:
        self.db = db
        self.cipher = Fernet(storage_key.encode())
        self._ready = False
        self._lock = asyncio.Lock()

    async def initialize(self) -> None:
        async with self._lock:
            if self._ready:
                return

            def setup() -> None:
                key_ref = self.db.collection(COL_META).document("key_check")
                snap = key_ref.get()
                if snap.exists:
                    token = (snap.to_dict() or {}).get("value")
                    if not isinstance(token, (bytes, bytearray)):
                        raise BridgeError(
                            "storage_error", "Corrupted database key_check marker.", 500
                        )
                    try:
                        if self.cipher.decrypt(bytes(token)) != b"dots-bridge":
                            raise InvalidToken
                    except InvalidToken:
                        raise BridgeError(
                            "storage_key_mismatch",
                            "Database storage key does not match configuration.",
                            500,
                        ) from None
                else:
                    try:
                        key_ref.create({"value": self.cipher.encrypt(b"dots-bridge")})
                    except AlreadyExists:
                        # Re-verify if a concurrent startup created it first.
                        snap2 = key_ref.get()
                        token2 = (snap2.to_dict() or {}).get("value")
                        try:
                            if not isinstance(token2, (bytes, bytearray)) or (
                                self.cipher.decrypt(bytes(token2)) != b"dots-bridge"
                            ):
                                raise InvalidToken
                        except InvalidToken:
                            raise BridgeError(
                                "storage_key_mismatch",
                                "Database storage key does not match configuration.",
                                500,
                            ) from None

                counter_ref = self.db.collection(COL_META).document("counters")
                if not counter_ref.get().exists:
                    try:
                        counter_ref.create({"received_seq": 0, "message_order": 0})
                    except AlreadyExists:
                        pass

                schema_ref = self.db.collection(COL_META).document("schema")
                if not schema_ref.get().exists:
                    try:
                        schema_ref.create({"value": "firestore-v1"})
                    except AlreadyExists:
                        pass

            await asyncio.to_thread(setup)
            self._ready = True

    def _run_txn(self, fn):
        txn = self.db.transaction()
        return firestore.transactional(fn)(txn)

    async def _in_txn(self, fn):
        return await asyncio.to_thread(self._run_txn, fn)

    def destination(self, subscription: dict[str, Any]) -> dict[str, Any]:
        try:
            raw = subscription["destination"]
            if isinstance(raw, memoryview):
                raw = bytes(raw)
            return json.loads(self.cipher.decrypt(raw))
        except (InvalidToken, ValueError, KeyError, TypeError):
            raise BridgeError(
                "storage_error", "Could not decrypt a stored subscription.", 500
            ) from None

    async def subscription(self, subscription_id: str) -> dict[str, Any] | None:
        def query() -> dict[str, Any] | None:
            snap = self.db.collection(COL_SUBS).document(subscription_id).get()
            return snap.to_dict() if snap.exists else None

        return await asyncio.to_thread(query)

    async def subscriptions(self, owner: str) -> list[dict[str, Any]]:
        def query() -> list[dict[str, Any]]:
            now = time.time()
            docs = self.db.collection(COL_SUBS).where("owner", "==", owner).stream()
            rows = [d.to_dict() for d in docs]
            active = [r for r in rows if r and r.get("expires_at", 0) > now]
            return sorted(active, key=lambda r: r["id"])

        return await asyncio.to_thread(query)

    def _cancel_requests_for_sub(self, txn, subscription_id: str, reason: str) -> None:
        query = self.db.collection(COL_MESSAGES).where("subscription_id", "==", subscription_id)
        for snap in query.stream(transaction=txn):
            row = snap.to_dict() or {}
            updates: dict[str, Any] = {}
            if row.get("reply") is None and not row.get("reply_cancelled"):
                updates["reply_cancelled"] = 1
            if row.get("delivery_status") in {"queued", "delivering"}:
                updates["delivery_status"] = "cancelled"
                updates["error"] = reason
                updates["lease_until"] = None
            if updates:
                txn.update(snap.reference, updates)

    async def save_subscription(self, sub: dict[str, Any]) -> None:
        encrypted = self.cipher.encrypt(json.dumps(sub["destination"]).encode())

        def save(txn) -> None:
            sub_ref = self.db.collection(COL_SUBS).document(sub["id"])
            prev = sub_ref.get(transaction=txn)
            if prev.exists and (prev.to_dict() or {}).get("expires_at", 0) <= time.time():
                self._cancel_requests_for_sub(txn, sub["id"], "subscription_expired")
            txn.set(
                sub_ref,
                {
                    "id": sub["id"],
                    "owner": sub["owner"],
                    "channel": sub["channel"],
                    "destination": encrypted,
                    "expires_at": float(sub["expires_at"]),
                    "verified_at": float(sub["verified_at"]),
                },
            )

        await self._in_txn(save)

    async def delete_subscription(self, subscription_id: str, owner: str) -> None:
        def delete(txn) -> None:
            sub_ref = self.db.collection(COL_SUBS).document(subscription_id)
            snap = sub_ref.get(transaction=txn)
            if not snap.exists or (snap.to_dict() or {}).get("owner") != owner:
                return
            self._cancel_requests_for_sub(txn, subscription_id, "subscription_removed")
            txn.delete(sub_ref)

        await self._in_txn(delete)

    async def revoke_subscriptions(self, owner: str) -> None:
        def revoke(txn) -> None:
            snaps = list(
                self.db.collection(COL_SUBS).where("owner", "==", owner).stream(transaction=txn)
            )
            pending_updates: list[tuple[Any, dict[str, Any]]] = []
            for snap in snaps:
                query = self.db.collection(COL_MESSAGES).where("subscription_id", "==", snap.id)
                for msg_snap in query.stream(transaction=txn):
                    row = msg_snap.to_dict() or {}
                    updates: dict[str, Any] = {}
                    if row.get("reply") is None and not row.get("reply_cancelled"):
                        updates["reply_cancelled"] = 1
                    if row.get("delivery_status") in {"queued", "delivering"}:
                        updates["delivery_status"] = "cancelled"
                        updates["error"] = "authorization_revoked"
                        updates["lease_until"] = None
                    if updates:
                        pending_updates.append((msg_snap.reference, updates))
            for ref, updates in pending_updates:
                txn.update(ref, updates)
            for snap in snaps:
                txn.delete(snap.reference)

        await self._in_txn(revoke)

    async def by_idempotency_key(self, key: str) -> dict[str, Any] | None:
        def query() -> dict[str, Any] | None:
            idx = self.db.collection(COL_IDEMPOTENCY).document(_doc_key(key)).get()
            if not idx.exists:
                return None
            req_id = (idx.to_dict() or {}).get("request_id")
            if not req_id:
                return None
            msg = self.db.collection(COL_MESSAGES).document(req_id).get()
            return msg.to_dict() if msg.exists else None

        return await asyncio.to_thread(query)

    async def insert_message(self, message: dict[str, Any]) -> dict[str, Any]:
        def insert(txn) -> dict[str, Any]:
            idem_key = message.get("idempotency_key")
            idx_ref = None
            if idem_key:
                idx_ref = self.db.collection(COL_IDEMPOTENCY).document(_doc_key(idem_key))
                idx_snap = idx_ref.get(transaction=txn)
                if idx_snap.exists:
                    existing_id = (idx_snap.to_dict() or {}).get("request_id")
                    existing_snap = (
                        self.db.collection(COL_MESSAGES).document(existing_id).get(transaction=txn)
                    )
                    if existing_snap.exists:
                        return existing_snap.to_dict()

            sub_snap = (
                self.db.collection(COL_SUBS)
                .document(message["subscription_id"])
                .get(transaction=txn)
            )
            if not sub_snap.exists or (sub_snap.to_dict() or {}).get("expires_at", 0) <= time.time():
                raise BridgeError(
                    "no_subscription", "The selected dots subscription is no longer active.", 409
                )

            counters_ref = self.db.collection(COL_META).document("counters")
            counters_snap = counters_ref.get(transaction=txn)
            counters = counters_snap.to_dict() if counters_snap.exists else {}
            next_order = int(counters.get("message_order", 0)) + 1
            txn.set(counters_ref, {**counters, "message_order": next_order})

            record = {
                **message,
                "creation_order": next_order,
                "delivery_status": "queued",
                "attempts": 0,
                "lease_until": None,
                "status_code": None,
                "error": None,
                "reply": None,
                "replied_at": None,
                "reply_cancelled": 0,
                "superseded_by": None,
                "cancelled_at": None,
            }
            txn.set(self.db.collection(COL_MESSAGES).document(record["request_id"]), record)
            if idx_ref is not None:
                txn.set(idx_ref, {"request_id": record["request_id"]})
            return record

        return await self._in_txn(insert)

    async def message(self, request_id: str) -> dict[str, Any]:
        def query() -> dict[str, Any]:
            snap = self.db.collection(COL_MESSAGES).document(request_id).get()
            if not snap.exists:
                raise BridgeError("message_not_found", "No matching message.", 404)
            return snap.to_dict()

        return await asyncio.to_thread(query)

    def _require_active_request(self, txn, row: dict[str, Any]) -> None:
        if row.get("superseded_by") is not None:
            raise BridgeError(
                "message_inactive", "This request was replaced by a newer request.", 409
            )
        now = time.time()
        if row.get("expires_at", 0) <= now:
            raise BridgeError("reply_expired", "The reply deadline has passed.", 410)
        sub_snap = self.db.collection(COL_SUBS).document(row["subscription_id"]).get(transaction=txn)
        if (
            not sub_snap.exists
            or (sub_snap.to_dict() or {}).get("expires_at", 0) <= now
            or row.get("reply_cancelled")
            or row.get("delivery_status") in {"failed", "cancelled"}
        ):
            raise BridgeError("message_inactive", "This request is no longer active.", 409)

    def _next_sequence(self, txn) -> int:
        counters_ref = self.db.collection(COL_META).document("counters")
        counters_snap = counters_ref.get(transaction=txn)
        counters = counters_snap.to_dict() if counters_snap.exists else {}
        seq = int(counters.get("received_seq", 0)) + 1
        txn.set(counters_ref, {**counters, "received_seq": seq})
        return seq

    def _write_received(self, txn, row: dict[str, Any]) -> dict[str, Any]:
        # Key document by zero-padded sequence or UUID while storing integer sequence.
        seq = self._next_sequence(txn)
        record = {**row, "sequence": seq}
        txn.set(self.db.collection(COL_RECEIVED).document(f"{seq:020d}"), record)
        return record

    async def save_reply(self, request_id: str, text: str) -> dict[str, Any]:
        def save(txn) -> dict[str, Any]:
            msg_ref = self.db.collection(COL_MESSAGES).document(request_id)
            snap = msg_ref.get(transaction=txn)
            if not snap.exists:
                raise BridgeError("message_not_found", "No matching message.", 404)
            row = snap.to_dict() or {}
            if row.get("reply") is not None:
                if row["reply"] != text:
                    raise BridgeError(
                        "reply_conflict", "A different final reply is already stored.", 409
                    )
                return row
            self._require_active_request(txn, row)
            now = time.time()
            # Perform all transactional reads before writes.
            seq_counters_ref = self.db.collection(COL_META).document("counters")
            seq_snap = seq_counters_ref.get(transaction=txn)
            counters = seq_snap.to_dict() if seq_snap.exists else {}
            seq = int(counters.get("received_seq", 0)) + 1

            txn.set(seq_counters_ref, {**counters, "received_seq": seq})
            updated = {**row, "reply": text, "replied_at": now}
            txn.update(msg_ref, {"reply": text, "replied_at": now})
            txn.set(
                self.db.collection(COL_RECEIVED).document(f"{seq:020d}"),
                {
                    "sequence": seq,
                    "id": str(uuid4()),
                    "kind": "reply",
                    "request_id": request_id,
                    "channel": row["channel"],
                    "text": text,
                    "metadata": row["metadata"],
                    "received_at": now,
                    "idempotency_key": None,
                    "fingerprint": row["fingerprint"],
                    "superseded_by": None,
                },
            )
            return updated

        return await self._in_txn(save)

    async def save_progress(self, request_id: str, text: str, *, idempotency_key: str) -> dict[str, Any]:
        def save(txn) -> dict[str, Any]:
            msg_ref = self.db.collection(COL_MESSAGES).document(request_id)
            req_snap = msg_ref.get(transaction=txn)
            if not req_snap.exists:
                raise BridgeError("message_not_found", "No matching message.", 404)
            request = req_snap.to_dict() or {}

            idx_ref = self.db.collection(COL_PROGRESS_KEYS).document(_doc_key(request_id, idempotency_key))
            idx_snap = idx_ref.get(transaction=txn)
            if idx_snap.exists:
                existing_doc = (idx_snap.to_dict() or {}).get("doc_id")
                existing_snap = self.db.collection(COL_RECEIVED).document(existing_doc).get(transaction=txn)
                existing = existing_snap.to_dict() if existing_snap.exists else None
                if existing is not None:
                    if existing["text"] != text:
                        raise BridgeError(
                            "idempotency_conflict",
                            "This idempotency key was used with different input.",
                            409,
                        )
                    return public_received(existing)

            if request.get("reply") is not None:
                raise BridgeError("reply_completed", "This request already has a final reply.", 409)
            self._require_active_request(txn, request)

            seq_counters_ref = self.db.collection(COL_META).document("counters")
            seq_snap = seq_counters_ref.get(transaction=txn)
            counters = seq_snap.to_dict() if seq_snap.exists else {}
            seq = int(counters.get("received_seq", 0)) + 1
            doc_id = f"{seq:020d}"
            record = {
                "sequence": seq,
                "id": str(uuid4()),
                "kind": "progress",
                "request_id": request_id,
                "channel": request["channel"],
                "text": text,
                "metadata": request["metadata"],
                "received_at": time.time(),
                "idempotency_key": idempotency_key,
                "fingerprint": hashlib.sha256(text.encode("utf-8")).hexdigest(),
                "superseded_by": None,
            }
            txn.set(seq_counters_ref, {**counters, "received_seq": seq})
            txn.set(self.db.collection(COL_RECEIVED).document(doc_id), record)
            txn.set(idx_ref, {"doc_id": doc_id})
            return public_received(record)

        return await self._in_txn(save)

    async def cancel_request(self, request_id: str, *, superseded_by: str) -> dict[str, Any]:
        def cancel(txn) -> dict[str, Any]:
            req_ref = self.db.collection(COL_MESSAGES).document(request_id)
            req_snap = req_ref.get(transaction=txn)
            if not req_snap.exists:
                raise BridgeError("message_not_found", "No matching message.", 404)
            request = req_snap.to_dict() or {}

            # Check existing cancel receipt.
            existing_snaps = list(
                self.db.collection(COL_RECEIVED)
                .where("request_id", "==", request_id)
                .stream(transaction=txn)
            )
            for s in existing_snaps:
                row = s.to_dict() or {}
                if row.get("kind") == "cancel":
                    if row.get("superseded_by") != superseded_by:
                        raise BridgeError(
                            "cancellation_conflict",
                            "This request already has a different replacement.",
                            409,
                        )
                    return public_received(row)

            if request.get("reply") is not None:
                raise BridgeError("reply_completed", "This request already has a final reply.", 409)
            self._require_active_request(txn, request)
            if request_id == superseded_by:
                raise BridgeError("invalid_replacement", "A request cannot replace itself.", 409)

            repl_snap = self.db.collection(COL_MESSAGES).document(superseded_by).get(transaction=txn)
            if not repl_snap.exists:
                raise BridgeError(
                    "replacement_not_found", "The replacement request does not exist.", 404
                )
            replacement = repl_snap.to_dict() or {}
            if (
                replacement.get("channel") != request.get("channel")
                or replacement.get("subscription_id") != request.get("subscription_id")
                or (replacement.get("created_at", 0), replacement.get("creation_order", 0))
                <= (request.get("created_at", 0), request.get("creation_order", 0))
            ):
                raise BridgeError(
                    "invalid_replacement",
                    "The replacement must be newer and use the same channel and subscription.",
                    409,
                )
            try:
                self._require_active_request(txn, replacement)
            except BridgeError:
                raise BridgeError(
                    "invalid_replacement", "The replacement request is no longer active.", 409
                ) from None

            seq_counters_ref = self.db.collection(COL_META).document("counters")
            seq_snap = seq_counters_ref.get(transaction=txn)
            counters = seq_snap.to_dict() if seq_snap.exists else {}
            seq = int(counters.get("received_seq", 0)) + 1
            now = time.time()

            msg_updates: dict[str, Any] = {
                "reply_cancelled": 1,
                "superseded_by": superseded_by,
                "cancelled_at": now,
                "lease_until": None,
            }
            if request.get("delivery_status") in {"queued", "delivering"}:
                msg_updates["delivery_status"] = "cancelled"
                msg_updates["error"] = "request_superseded"
            record = {
                "sequence": seq,
                "id": str(uuid4()),
                "kind": "cancel",
                "request_id": request_id,
                "channel": request["channel"],
                "text": "",
                "metadata": request["metadata"],
                "received_at": now,
                "idempotency_key": None,
                "fingerprint": request["fingerprint"],
                "superseded_by": superseded_by,
            }
            txn.set(seq_counters_ref, {**counters, "received_seq": seq})
            txn.update(req_ref, msg_updates)
            txn.set(self.db.collection(COL_RECEIVED).document(f"{seq:020d}"), record)
            return public_received(record)

        return await self._in_txn(cancel)

    async def save_push(
        self,
        *,
        text: str,
        channel: str,
        metadata: dict[str, Any],
        idempotency_key: str,
        fingerprint: str,
    ) -> dict[str, Any]:
        def save(txn) -> dict[str, Any]:
            idx_ref = self.db.collection(COL_PUSH_KEYS).document(_doc_key(idempotency_key))
            idx_snap = idx_ref.get(transaction=txn)
            if idx_snap.exists:
                doc_id = (idx_snap.to_dict() or {}).get("doc_id")
                existing_snap = self.db.collection(COL_RECEIVED).document(doc_id).get(transaction=txn)
                if existing_snap.exists:
                    row = existing_snap.to_dict() or {}
                    if row.get("fingerprint") != fingerprint:
                        raise BridgeError(
                            "idempotency_conflict",
                            "This idempotency key was already used with different message content.",
                            409,
                        )
                    return public_received(row)

            seq_counters_ref = self.db.collection(COL_META).document("counters")
            seq_snap = seq_counters_ref.get(transaction=txn)
            counters = seq_snap.to_dict() if seq_snap.exists else {}
            seq = int(counters.get("received_seq", 0)) + 1
            doc_id = f"{seq:020d}"
            record = {
                "sequence": seq,
                "id": str(uuid4()),
                "kind": "push",
                "request_id": None,
                "channel": channel,
                "text": text,
                "metadata": json.dumps(metadata, ensure_ascii=False),
                "received_at": time.time(),
                "idempotency_key": idempotency_key,
                "fingerprint": fingerprint,
                "superseded_by": None,
            }
            txn.set(seq_counters_ref, {**counters, "received_seq": seq})
            txn.set(self.db.collection(COL_RECEIVED).document(doc_id), record)
            txn.set(idx_ref, {"doc_id": doc_id})
            return public_received(record)

        return await self._in_txn(save)

    async def list_received(
        self, *, after: int = 0, limit: int = 100, channel: str | None = None
    ) -> list[dict[str, Any]]:
        def query() -> list[dict[str, Any]]:
            # Single-field filter/order avoids composite index requirements.
            items: list[dict[str, Any]] = []
            cursor_seq = after
            while len(items) < limit:
                q = (
                    self.db.collection(COL_RECEIVED)
                    .where("sequence", ">", cursor_seq)
                    .order_by("sequence")
                    .limit(max(limit, 100))
                )
                batch = [d.to_dict() for d in q.stream()]
                if not batch:
                    break
                for row in batch:
                    cursor_seq = max(cursor_seq, int(row["sequence"]))
                    if channel is None or row.get("channel") == channel:
                        items.append(public_received(row))
                        if len(items) >= limit:
                            break
                if len(batch) < max(limit, 100):
                    break
            return items

        return await asyncio.to_thread(query)

    async def list_response_messages(
        self, request_id: str, *, after: int = 0, limit: int = 100
    ) -> list[dict[str, Any]]:
        def query() -> list[dict[str, Any]]:
            if not self.db.collection(COL_MESSAGES).document(request_id).get().exists:
                raise BridgeError("message_not_found", "No matching message.", 404)
            docs = (
                self.db.collection(COL_RECEIVED)
                .where("request_id", "==", request_id)
                .stream()
            )
            rows = [
                d.to_dict()
                for d in docs
                if (d.to_dict() or {}).get("kind") in {"progress", "reply", "cancel"}
                and int((d.to_dict() or {}).get("sequence", 0)) > after
            ]
            rows.sort(key=lambda r: int(r["sequence"]))
            return [public_received(r) for r in rows[:limit]]

        return await asyncio.to_thread(query)

    async def latest_received_sequence(self, *, channel: str | None = None) -> int:
        def query() -> int:
            if channel is None:
                counters_snap = self.db.collection(COL_META).document("counters").get()
                if counters_snap.exists:
                    return int((counters_snap.to_dict() or {}).get("received_seq", 0))
                return 0
            docs = self.db.collection(COL_RECEIVED).where("channel", "==", channel).stream()
            return max((int((d.to_dict() or {}).get("sequence", 0)) for d in docs), default=0)

        return await asyncio.to_thread(query)

    def _consumer_cursor_txn(self, txn, consumer_id: str, channel: str | None) -> tuple[int, Any]:
        ref = self.db.collection(COL_CONSUMERS).document(consumer_id)
        snap = ref.get(transaction=txn)
        if snap.exists:
            row = snap.to_dict() or {}
            if row.get("channel") != channel:
                raise BridgeError(
                    "consumer_channel_conflict",
                    "This consumer ID is already bound to a different channel filter.",
                    409,
                )
            return int(row.get("cursor", 0)), ref
        txn.set(ref, {"consumer_id": consumer_id, "channel": channel, "cursor": 0})
        return 0, ref

    async def get_consumer_cursor(self, consumer_id: str, channel: str | None = None) -> int:
        def query(txn) -> int:
            cursor, _ = self._consumer_cursor_txn(txn, consumer_id, channel)
            return cursor

        return await self._in_txn(query)

    async def acknowledge_received(
        self, consumer_id: str, sequence: int, channel: str | None = None
    ) -> int:
        def acknowledge(txn) -> int:
            if not isinstance(sequence, int) or isinstance(sequence, bool) or sequence < 0:
                raise BridgeError("invalid_received_cursor", "Invalid received message sequence.")
            cursor, ref = self._consumer_cursor_txn(txn, consumer_id, channel)
            if sequence:
                receipt_snap = (
                    self.db.collection(COL_RECEIVED).document(f"{sequence:020d}").get(transaction=txn)
                )
                if not receipt_snap.exists:
                    raise BridgeError(
                        "invalid_received_cursor", "No matching received message at this sequence."
                    )
                row = receipt_snap.to_dict() or {}
                if channel is not None and row.get("channel") != channel:
                    raise BridgeError(
                        "invalid_received_cursor", "No matching received message at this sequence."
                    )
            if sequence > cursor:
                txn.update(ref, {"cursor": sequence})
                return sequence
            return cursor

        return await self._in_txn(acknowledge)

    async def claim(self, max_attempts: int) -> dict[str, Any] | None:
        def do_claim(txn) -> dict[str, Any] | None:
            now = time.time()
            # Read active subscriptions first (single collection, tiny on single-owner bridge).
            sub_snaps = list(self.db.collection(COL_SUBS).stream(transaction=txn))
            active_subs = {
                s.id for s in sub_snaps if (s.to_dict() or {}).get("expires_at", 0) > now
            }

            pending_snaps = list(
                self.db.collection(COL_MESSAGES)
                .where("delivery_status", "in", ["queued", "delivering"])
                .stream(transaction=txn)
            )
            candidates: list[tuple[float, int, Any, dict[str, Any]]] = []
            for snap in pending_snaps:
                row = snap.to_dict() or {}
                if row.get("expires_at", 0) <= now:
                    txn.update(
                        snap.reference,
                        {"delivery_status": "failed", "error": "delivery_expired", "lease_until": None},
                    )
                    continue
                if (
                    row.get("delivery_status") == "delivering"
                    and (row.get("lease_until") or 0) <= now
                    and int(row.get("attempts", 0)) >= max_attempts
                ):
                    txn.update(
                        snap.reference,
                        {
                            "delivery_status": "failed",
                            "error": "attempts_exhausted",
                            "lease_until": None,
                        },
                    )
                    continue
                if row.get("subscription_id") not in active_subs:
                    txn.update(
                        snap.reference,
                        {
                            "delivery_status": "cancelled",
                            "error": "subscription_inactive",
                            "lease_until": None,
                        },
                    )
                    continue
                due = (
                    row.get("delivery_status") == "queued"
                    and float(row.get("next_attempt_at", 0)) <= now
                ) or (
                    row.get("delivery_status") == "delivering"
                    and float(row.get("lease_until") or 0) <= now
                )
                if due and int(row.get("attempts", 0)) < max_attempts:
                    candidates.append(
                        (
                            float(row.get("created_at", 0)),
                            int(row.get("creation_order", 0)),
                            snap.reference,
                            row,
                        )
                    )
            if not candidates:
                return None
            candidates.sort(key=lambda item: (item[0], item[1]))
            _, _, chosen_ref, chosen = candidates[0]
            updates = {
                "delivery_status": "delivering",
                "attempts": int(chosen.get("attempts", 0)) + 1,
                "lease_until": now + 30.0,
            }
            txn.update(chosen_ref, updates)
            return {**chosen, **updates}

        return await self._in_txn(do_claim)

    async def delivery_result(
        self,
        request_id: str,
        status: str,
        status_code: int | None,
        error: str | None,
        next_attempt_at: float,
    ) -> None:
        def update(txn) -> None:
            ref = self.db.collection(COL_MESSAGES).document(request_id)
            snap = ref.get(transaction=txn)
            if not snap.exists or (snap.to_dict() or {}).get("delivery_status") != "delivering":
                return
            txn.update(
                ref,
                {
                    "delivery_status": status,
                    "status_code": status_code,
                    "error": error,
                    "next_attempt_at": float(next_attempt_at),
                    "lease_until": None,
                },
            )

        await self._in_txn(update)

    async def prune(self, older_than: float) -> int:
        def do_prune() -> int:
            snaps = list(
                self.db.collection(COL_MESSAGES).where("expires_at", "<", older_than).stream()
            )
            deleted = 0
            for snap in snaps:
                row = snap.to_dict() or {}
                if row.get("delivery_status") not in {"queued", "delivering"}:
                    snap.reference.delete()
                    deleted += 1
            return deleted

        return await asyncio.to_thread(do_prune)
