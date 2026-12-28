"""Local SQLite persistence for chat history and received-message deduplication."""

from __future__ import annotations

import json
import sqlite3
import time
from contextlib import closing
from pathlib import Path
from typing import Any


class ChatHistoryStore:
    """Stores standalone client conversation history and dedup receipts locally."""

    def __init__(self, db_path: Path) -> None:
        self.db_path = Path(db_path)
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self._init_schema()

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(self.db_path, timeout=10)
        conn.row_factory = sqlite3.Row
        return conn

    def _init_schema(self) -> None:
        with closing(self._connect()) as conn, conn:
            conn.executescript(
                """
                CREATE TABLE IF NOT EXISTS chat_entries (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    role TEXT NOT NULL,
                    text TEXT NOT NULL,
                    request_id TEXT,
                    event_id TEXT,
                    bridge_message_id TEXT UNIQUE,
                    sequence INTEGER,
                    superseded_by TEXT,
                    delivery_status TEXT,
                    reply_status TEXT,
                    error TEXT,
                    transport TEXT,
                    created_at REAL NOT NULL,
                    metadata TEXT NOT NULL DEFAULT '{}'
                );
                CREATE INDEX IF NOT EXISTS idx_chat_request_id ON chat_entries(request_id);
                CREATE TABLE IF NOT EXISTS seen_receipts (
                    message_id TEXT PRIMARY KEY,
                    seen_at REAL NOT NULL
                );
                """
            )

    def has_seen(self, message_id: str) -> bool:
        with closing(self._connect()) as conn:
            row = conn.execute(
                "SELECT 1 FROM seen_receipts WHERE message_id = ?", (message_id,)
            ).fetchone()
            return row is not None

    def mark_seen(self, message_id: str) -> bool:
        """Return True if newly inserted, False if already seen (duplicate)."""
        with closing(self._connect()) as conn, conn:
            cursor = conn.execute(
                "INSERT OR IGNORE INTO seen_receipts (message_id, seen_at) VALUES (?, ?)",
                (message_id, time.time()),
            )
            return cursor.rowcount == 1

    def add_entry(
        self,
        *,
        role: str,
        text: str,
        request_id: str | None = None,
        event_id: str | None = None,
        bridge_message_id: str | None = None,
        sequence: int | None = None,
        superseded_by: str | None = None,
        delivery_status: str | None = None,
        reply_status: str | None = None,
        error: str | None = None,
        transport: str | None = None,
        metadata: dict[str, Any] | None = None,
    ) -> int | None:
        with closing(self._connect()) as conn, conn:
            if bridge_message_id is not None:
                existing = conn.execute(
                    "SELECT id FROM chat_entries WHERE bridge_message_id = ?",
                    (bridge_message_id,),
                ).fetchone()
                if existing:
                    return None
            cur = conn.execute(
                """
                INSERT INTO chat_entries (
                    role, text, request_id, event_id, bridge_message_id,
                    sequence, superseded_by, delivery_status, reply_status,
                    error, transport, created_at, metadata
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    role,
                    text,
                    request_id,
                    event_id,
                    bridge_message_id,
                    sequence,
                    superseded_by,
                    delivery_status,
                    reply_status,
                    error,
                    transport,
                    time.time(),
                    json.dumps(metadata or {}, ensure_ascii=False),
                ),
            )
            return int(cur.lastrowid)

    def update_user_request(
        self,
        request_id: str,
        *,
        delivery_status: str | None = None,
        reply_status: str | None = None,
        error: str | None = None,
        superseded_by: str | None = None,
    ) -> None:
        with closing(self._connect()) as conn, conn:
            conn.execute(
                """
                UPDATE chat_entries
                SET delivery_status = COALESCE(?, delivery_status),
                    reply_status = COALESCE(?, reply_status),
                    error = COALESCE(?, error),
                    superseded_by = COALESCE(?, superseded_by)
                WHERE role = 'user' AND request_id = ?
                """,
                (delivery_status, reply_status, error, superseded_by, request_id),
            )

    def list_entries(self, limit: int = 500) -> list[dict[str, Any]]:
        with closing(self._connect()) as conn:
            rows = conn.execute(
                "SELECT * FROM chat_entries ORDER BY id ASC LIMIT ?", (limit,)
            ).fetchall()
            return [dict(r) for r in rows]

    def clear(self, *, reset_dedup: bool = False) -> None:
        with closing(self._connect()) as conn, conn:
            conn.execute("DELETE FROM chat_entries")
            if reset_dedup:
                conn.execute("DELETE FROM seen_receipts")
