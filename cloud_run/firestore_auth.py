"""Firestore-backed PersonalOAuth subclass reusing upstream FastMCP/MCP OAuth logic.

Only opaque SHA-256 token digests are stored in Firestore so OAuth grants and
Dot connections survive Cloud Run restarts and scale-to-zero.
"""

from __future__ import annotations

import asyncio
import json
import secrets
import time
from pathlib import Path
from urllib.parse import urlencode, urlsplit

from dots_bridge.auth import PersonalOAuth
from google.cloud import firestore
from mcp.server.auth.provider import (
    AccessToken,
    AuthorizationCode,
    AuthorizationParams,
    AuthorizeError,
    RefreshToken,
    TokenError,
)
from mcp.shared.auth import OAuthClientInformationFull, OAuthToken
from starlette.requests import Request
from starlette.responses import HTMLResponse, RedirectResponse, Response
import html

COL_PENDING = "oauth_pending"
COL_CODES = "oauth_codes"
COL_GRANTS = "oauth_grants"
COL_RETIRED = "oauth_retired_refresh"


class FirestorePersonalOAuth(PersonalOAuth):
    """Stores upstream PersonalOAuth state in Firestore instead of local SQLite."""

    def __init__(
        self,
        *,
        db: firestore.Client,
        public_base_url: str,
        owner_key: str,
        redirect_uri: str | None = None,
        client_id: str = "dots-bridge",
        owner_user_id: str = "owner",
    ) -> None:
        self.db = db
        super().__init__(
            db_path=Path("/tmp/dots-bridge-oauth-firestore-unused.sqlite3"),
            public_base_url=public_base_url,
            owner_key=owner_key,
            redirect_uri=redirect_uri,
            client_id=client_id,
            owner_user_id=owner_user_id,
        )

    def _initialize(self) -> None:
        # Firestore collections are created lazily; never touch local SQLite.
        return

    async def _in_txn(self, fn):
        def run():
            txn = self.db.transaction()
            return firestore.transactional(fn)(txn)

        return await asyncio.to_thread(run)

    def _cleanup_expired_sync(self) -> None:
        now = time.time()
        for col, field in (
            (COL_PENDING, "expires_at"),
            (COL_CODES, "expires_at"),
            (COL_GRANTS, "refresh_expires_at"),
        ):
            for snap in self.db.collection(col).where(field, "<=", now).stream():
                snap.reference.delete()

    async def authorize(
        self, client: OAuthClientInformationFull, params: AuthorizationParams
    ) -> str:
        import re

        if self.redirect_uri is None:
            raise AuthorizeError("temporarily_unavailable", "Configure the callback URI first")
        if client.client_id != self.client_id or str(params.redirect_uri) != self.redirect_uri:
            raise AuthorizeError("invalid_request", "Unregistered client or callback URI")
        if params.resource != self.resource:
            raise AuthorizeError("invalid_target", "The resource must identify this MCP endpoint")
        if not re.fullmatch(r"[A-Za-z0-9_-]{43}", params.code_challenge):
            raise AuthorizeError("invalid_request", "A valid S256 PKCE challenge is required")
        if params.state is not None and len(params.state) > 2048:
            raise AuthorizeError("invalid_request", "The state parameter is too large")
        scopes = params.scopes if params.scopes is not None else list(self.SCOPES)
        if not scopes or not set(scopes).issubset(self.SCOPES):
            raise AuthorizeError("invalid_scope", "Unsupported scope")
        params = params.model_copy(update={"scopes": scopes})
        request_id = secrets.token_urlsafe(32)
        serialized = self._serialize_params(params)

        def save() -> None:
            self._cleanup_expired_sync()
            pending_count = sum(1 for _ in self.db.collection(COL_PENDING).stream())
            if pending_count >= self.MAX_PENDING:
                raise AuthorizeError("temporarily_unavailable", "Too many pending logins")
            self.db.collection(COL_PENDING).document(self._digest(request_id)).set(
                {
                    "params": serialized,
                    "csrf_hash": None,
                    "expires_at": time.time() + self.CONSENT_TTL,
                }
            )

        await asyncio.to_thread(save)
        return f"{self.base}/consent?{urlencode({'request_id': request_id})}"

    async def load_authorization_code(
        self, client: OAuthClientInformationFull, authorization_code: str
    ) -> AuthorizationCode | None:
        def load() -> AuthorizationCode | None:
            if client.client_id != self.client_id:
                return None
            snap = self.db.collection(COL_CODES).document(self._digest(authorization_code)).get()
            if not snap.exists:
                return None
            row = snap.to_dict() or {}
            if row.get("expires_at", 0) <= time.time():
                snap.reference.delete()
                return None
            params = self._deserialize_params(row["params"])
            if params is None:
                return None
            return AuthorizationCode(
                code=authorization_code,
                scopes=params.scopes or [],
                expires_at=row["expires_at"],
                client_id=self.client_id,
                code_challenge=params.code_challenge,
                redirect_uri=params.redirect_uri,
                redirect_uri_provided_explicitly=params.redirect_uri_provided_explicitly,
                resource=params.resource,
                subject=self.owner_user_id,
            )

        return await asyncio.to_thread(load)

    def _issue_txn(self, txn, scopes: list[str], *, grant_id: str | None = None) -> OAuthToken:
        access, refresh = secrets.token_urlsafe(32), secrets.token_urlsafe(32)
        now = int(time.time())
        gid = grant_id or secrets.token_urlsafe(24)
        record = {
            "grant_id": gid,
            "client_id": self.client_id,
            "scopes": json.dumps(scopes),
            "resource": self.resource,
            "subject": self.owner_user_id,
            "access_hash": self._digest(access),
            "refresh_hash": self._digest(refresh),
            "access_expires_at": now + self.ACCESS_TTL,
            "refresh_expires_at": now + self.REFRESH_TTL,
        }
        txn.set(self.db.collection(COL_GRANTS).document(gid), record)
        return OAuthToken(
            access_token=access,
            refresh_token=refresh,
            expires_in=self.ACCESS_TTL,
            scope=" ".join(scopes),
            token_type="Bearer",
        )

    async def exchange_authorization_code(
        self, client: OAuthClientInformationFull, authorization_code: AuthorizationCode
    ) -> OAuthToken:
        def exchange(txn) -> OAuthToken:
            ref = self.db.collection(COL_CODES).document(self._digest(authorization_code.code))
            snap = ref.get(transaction=txn)
            if not snap.exists or client.client_id != self.client_id:
                raise TokenError("invalid_grant", "Invalid or already used authorization code")
            row = snap.to_dict() or {}
            if row.get("expires_at", 0) <= time.time():
                txn.delete(ref)
                raise TokenError("invalid_grant", "Invalid or already used authorization code")
            params = self._deserialize_params(row["params"])
            if params is None:
                raise TokenError("invalid_grant", "Authorization settings have changed")
            txn.delete(ref)
            return self._issue_txn(txn, params.scopes or [])

        return await self._in_txn(exchange)

    async def load_refresh_token(
        self, client: OAuthClientInformationFull, refresh_token: str
    ) -> RefreshToken | None:
        digest = self._digest(refresh_token)

        def load(txn) -> tuple[RefreshToken | None, bool]:
            now = time.time()
            grants = list(
                self.db.collection(COL_GRANTS)
                .where("refresh_hash", "==", digest)
                .stream(transaction=txn)
            )
            matched = next(
                (
                    g.to_dict()
                    for g in grants
                    if (g.to_dict() or {}).get("client_id") == client.client_id
                    and (g.to_dict() or {}).get("refresh_expires_at", 0) > now
                ),
                None,
            )
            if matched is None:
                retired_ref = self.db.collection(COL_RETIRED).document(digest)
                retired_snap = retired_ref.get(transaction=txn)
                if retired_snap.exists:
                    gid = (retired_snap.to_dict() or {}).get("grant_id")
                    if gid:
                        g_ref = self.db.collection(COL_GRANTS).document(gid)
                        g_snap = g_ref.get(transaction=txn)
                        if g_snap.exists and (g_snap.to_dict() or {}).get("client_id") == client.client_id:
                            txn.delete(g_ref)
                            txn.delete(retired_ref)
                            return None, True
                return None, False
            if matched["resource"] != self.resource or matched["subject"] != self.owner_user_id:
                return None, False
            return (
                RefreshToken(
                    token=refresh_token,
                    client_id=matched["client_id"],
                    scopes=json.loads(matched["scopes"]),
                    expires_at=matched["refresh_expires_at"],
                    resource=matched["resource"],
                    subject=matched["subject"],
                ),
                False,
            )

        token, revoked = await self._in_txn(load)
        if revoked and self.on_revoke is not None:
            await self.on_revoke()
        return token

    async def exchange_refresh_token(
        self, client: OAuthClientInformationFull, refresh_token: RefreshToken, scopes: list[str]
    ) -> OAuthToken:
        digest = self._digest(refresh_token.token)

        def exchange(txn) -> OAuthToken:
            grants = list(
                self.db.collection(COL_GRANTS)
                .where("refresh_hash", "==", digest)
                .stream(transaction=txn)
            )
            row = next(
                (
                    g.to_dict()
                    for g in grants
                    if (g.to_dict() or {}).get("client_id") == client.client_id
                ),
                None,
            )
            if row is None:
                raise TokenError("invalid_grant", "Invalid or already used refresh token")
            if not set(scopes).issubset(json.loads(row["scopes"])):
                raise TokenError("invalid_scope", "Cannot expand the granted scopes")
            txn.set(
                self.db.collection(COL_RETIRED).document(digest),
                {"grant_id": row["grant_id"]},
            )
            return self._issue_txn(txn, scopes, grant_id=row["grant_id"])

        return await self._in_txn(exchange)

    async def load_access_token(self, token: str) -> AccessToken | None:
        digest = self._digest(token)

        def load() -> AccessToken | None:
            now = time.time()
            snaps = list(self.db.collection(COL_GRANTS).where("access_hash", "==", digest).stream())
            for snap in snaps:
                row = snap.to_dict() or {}
                if (
                    row.get("access_expires_at", 0) > now
                    and row.get("resource") == self.resource
                    and row.get("subject") == self.owner_user_id
                    and row.get("client_id") == self.client_id
                ):
                    return AccessToken(
                        token=token,
                        client_id=row["client_id"],
                        scopes=json.loads(row["scopes"]),
                        expires_at=row["access_expires_at"],
                        resource=row["resource"],
                        subject=row["subject"],
                        claims={"sub": row["subject"]},
                    )
            return None

        return await asyncio.to_thread(load)

    async def revoke_token(self, token: AccessToken | RefreshToken) -> None:
        digest = self._digest(token.token)

        def revoke() -> None:
            grant_ids: set[str] = set()
            for field in ("access_hash", "refresh_hash"):
                for snap in self.db.collection(COL_GRANTS).where(field, "==", digest).stream():
                    grant_ids.add(snap.id)
                    snap.reference.delete()
            retired = self.db.collection(COL_RETIRED).document(digest).get()
            if retired.exists:
                gid = (retired.to_dict() or {}).get("grant_id")
                if gid:
                    grant_ids.add(gid)
                    self.db.collection(COL_GRANTS).document(gid).delete()
                retired.reference.delete()
            for gid in grant_ids:
                for snap in self.db.collection(COL_RETIRED).where("grant_id", "==", gid).stream():
                    snap.reference.delete()

        await asyncio.to_thread(revoke)
        if self.on_revoke is not None:
            await self.on_revoke()

    async def revoke_all(self) -> None:
        def revoke() -> None:
            for col in (COL_PENDING, COL_CODES, COL_GRANTS, COL_RETIRED):
                for snap in self.db.collection(col).stream():
                    snap.reference.delete()

        await asyncio.to_thread(revoke)
        if self.on_revoke is not None:
            await self.on_revoke()

    async def _consent_get(self, request: Request) -> Response:
        request_id = request.query_params.get("request_id", "")
        csrf = secrets.token_urlsafe(32)

        def load(txn) -> AuthorizationParams | None:
            ref = self.db.collection(COL_PENDING).document(self._digest(request_id))
            snap = ref.get(transaction=txn)
            if not snap.exists:
                return None
            row = snap.to_dict() or {}
            if row.get("expires_at", 0) <= time.time():
                txn.delete(ref)
                return None
            params = self._deserialize_params(row["params"])
            if params is None:
                return None
            txn.update(ref, {"csrf_hash": self._digest(csrf)})
            return params

        params = await self._in_txn(load)
        if params is None:
            return self._error("Invalid or expired login", 403)
        scopes = "".join(f"<li>{html.escape(scope)}</li>" for scope in params.scopes or [])
        response = HTMLResponse(
            "<!doctype html><html><head><title>Connect dots-bridge</title></head>"
            "<body><h1>Connect dots-bridge</h1>"
            "<p>Allow dots to receive your external messages "
            "and send replies or proactive messages.</p>"
            f"<p>Requested permissions:</p><ul>{scopes}</ul>"
            '<form method="post" action="/consent">'
            f'<input type="hidden" name="request_id" value="{html.escape(request_id)}">'
            '<label>Owner key <input type="password" name="owner_key" required '
            'autocomplete="off"></label><button type="submit">Allow</button>'
            "</form></body></html>",
            headers={
                **self.HEADERS,
                "Content-Security-Policy": "default-src 'none'; "
                f"form-action 'self' {self._redirect_origin}; "
                "frame-ancestors 'none'; base-uri 'none'",
            },
        )
        response.set_cookie(
            self.COOKIE,
            csrf,
            max_age=self.CONSENT_TTL,
            httponly=True,
            secure=self.secure_cookie,
            samesite="strict",
            path="/consent",
        )
        return response

    async def _consent_post(self, request: Request) -> Response:
        if request.headers.get("origin") != self.origin:
            return self._error("Invalid request origin", 403)
        try:
            form = await self._consent_form(request)
        except (ValueError, UnicodeError):
            return self._error("Invalid consent form")
        request_id = form.get("request_id", "")
        if not self.check_owner_key(form.get("owner_key", "")):
            return self._error("Invalid or expired login", 403)
        csrf_digest = self._digest(request.cookies.get(self.COOKIE, ""))
        code = secrets.token_urlsafe(32)

        def approve(txn) -> AuthorizationParams | None:
            ref = self.db.collection(COL_PENDING).document(self._digest(request_id))
            snap = ref.get(transaction=txn)
            if not snap.exists:
                return None
            row = snap.to_dict() or {}
            if row.get("expires_at", 0) <= time.time() or not row.get("csrf_hash"):
                return None
            params = self._deserialize_params(row["params"])
            if params is None:
                return None
            if not secrets.compare_digest(csrf_digest, row["csrf_hash"]):
                return None
            txn.delete(ref)
            txn.set(
                self.db.collection(COL_CODES).document(self._digest(code)),
                {"params": row["params"], "expires_at": time.time() + self.CONSENT_TTL},
            )
            return params

        params = await self._in_txn(approve)
        if params is None:
            return self._error("Invalid or expired login", 403)
        query = {"code": code}
        if params.state is not None:
            query["state"] = params.state
        redirect = str(params.redirect_uri)
        separator = "&" if urlsplit(redirect).query else "?"
        response = RedirectResponse(
            redirect + separator + urlencode(query), status_code=302, headers=self.HEADERS
        )
        response.delete_cookie(
            self.COOKIE,
            path="/consent",
            secure=self.secure_cookie,
            httponly=True,
            samesite="strict",
        )
        return response
