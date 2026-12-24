from __future__ import annotations

import base64
import fcntl
import hashlib
import hmac
import json
import os
import re
import secrets
import sqlite3
import threading
import time
from contextlib import contextmanager
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable, Iterator, Mapping
from urllib.parse import urlparse

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

from .strict_json import loads_strict_json
from .strava_client import (
    StravaAthleteRoutePage,
    StravaClient,
    StravaClientError,
    StravaRouteMetadata,
    StravaTokenResponse,
    StravaTransport,
    validate_strava_route_id,
)


STRAVA_ROUTE_CACHE_SECONDS = 7 * 24 * 60 * 60
STRAVA_OAUTH_SESSION_SECONDS = 10 * 60
STRAVA_REFRESH_LEASE_SECONDS = 20
STRAVA_TOKEN_REFRESH_MARGIN_SECONDS = 5 * 60
# A token handed to the app must outlive one upload and its status checks.
# Strava issues a new token only within an hour of expiry, so this stays below it.
STRAVA_UPLOAD_TOKEN_MINIMUM_SECONDS = 15 * 60
STRAVA_ACTIVITY_UPLOAD_SCOPE = "activity:write"
STRAVA_ACTIVITY_UPLOAD_MODES = ("off", "development", "on")
# ``connect`` is the one sign-in of apps that name it: it asks for every
# permission route import and ride upload need, and is always held for the
# app's confirmation. The other two are served as before for older apps.
STRAVA_OAUTH_PURPOSES = ("routeImport", "rideUpload", "connect")
# Who must confirm every sign-in: Bicino Dev installations only (the default),
# or everyone.
STRAVA_SIGN_IN_CONFIRMATION_MODES = ("development", "on")
# How long the app has, after Strava's redirect, to confirm that the sign-in
# it started is the one that just finished.
STRAVA_SIGN_IN_CONFIRMATION_SECONDS = 5 * 60
STRAVA_SIGN_IN_CONFIRMATION_HEADER = "X-Bicino-Strava-Sign-In-Confirmation"
STRAVA_SIGN_IN_CONFIRMATION_PATTERN = re.compile(r"[A-Za-z0-9_-]{43}")
STRAVA_CONNECTION_IDLE_DAYS = 30
# A phone that has not used Bicino's server for this long counts as
# disconnected. The deployment chooses the value up to this limit.
STRAVA_CONNECTION_IDLE_MAXIMUM_DAYS = 180
# After a Strava authorization is deleted, only its own ID, why it ended and
# when are kept, so a phone that was away can still be told.
STRAVA_ENDED_AUTHORIZATION_RETENTION_SECONDS = 90 * 24 * 60 * 60
STRAVA_AUTHORIZATION_ID_PATTERN = re.compile(r"auth_[A-Za-z0-9_-]{32}")
STRAVA_ENDING_REASONS = ("disconnected", "disconnectedEverywhere", "idle", "revoked")
STRAVA_PENDING_REVOCATION_SECONDS = 30 * 24 * 60 * 60
STRAVA_STORAGE_SCHEMA_VERSION = 2
STRAVA_KEY_ID_PATTERN = re.compile(r"[A-Za-z0-9._-]{1,64}")
STRAVA_SESSION_ID_PATTERN = re.compile(r"oauth_[A-Za-z0-9_-]{24,128}")
STRAVA_STATE_PATTERN = re.compile(r"[A-Za-z0-9_-]{32,256}")
STRAVA_INSTALLATION_ID_PATTERN = re.compile(r"inst_v2_[0-9a-f]{32}")
STRAVA_ACTIVITY_READ_SCOPES = ("activity:read", "activity:read_all")
_KNOWN_CALLBACK_SCOPES = frozenset(
    {"read", "read_all", *STRAVA_ACTIVITY_READ_SCOPES, STRAVA_ACTIVITY_UPLOAD_SCOPE}
)
# Released apps reject a connection status that names any other scope, so the
# upload permission is reported through its own field instead.
_STATUS_SCOPES = frozenset({"read", "read_all"})
_SHARED_OWNER_GRANT = "strava_shared_owner"
_ATHLETE_GRANT_PREFIX = "strava_athlete_"
_OWNER_LINKS = "shared_owner_links"
_ATHLETE_LINKS = "strava_athlete_links"
_LINK_TABLES = (_ATHLETE_LINKS, _OWNER_LINKS)
_PROVIDER_LOCK_WAIT_SECONDS = 1.0


class StravaIntegrationError(RuntimeError):
    _MESSAGES = {
        "invalid_strava_route_id": "The Strava route URL is invalid.",
        "installation_credential_required": "A Bicino installation credential is required.",
        "strava_not_connected": "Connect Bicino to Strava to continue.",
        "strava_sign_in_unconfirmed": "Connect Strava again on this iPhone to continue.",
        "strava_send_unknown": "This upload is not known.",
        "strava_ride_request_invalid": "The ride request is invalid.",
        "strava_scope_required": "Reconnect Strava with private-route permission.",
        "strava_activity_scope_required": "Reconnect Strava and allow uploading activities.",
        "strava_activity_upload_unavailable": "Ride upload to Strava is not available.",
        "strava_route_not_importable": "This route is not available for Bicino cycling navigation.",
        "strava_route_unavailable": "This Strava route is unavailable.",
        "strava_oauth_session_invalid": "The Strava authorization session expired. Try again.",
        "strava_app_update_required": "Update Bicino to connect Strava.",
        "strava_route_too_large": "This Strava route is too large to import.",
        "strava_rate_limited": "Strava is rate limiting requests. Try again later.",
        "strava_invalid_response": "Strava returned an invalid response.",
        "strava_temporarily_unavailable": "Strava is temporarily unavailable.",
    }

    def __init__(
        self,
        code: str,
        *,
        status_code: int,
        retry_after_seconds: int | None = None,
    ):
        super().__init__(code)
        self.code = code
        self.status_code = status_code
        self.retry_after_seconds = retry_after_seconds
        self.safe_message = self._MESSAGES.get(
            code,
            "The Strava request could not be completed.",
        )


@dataclass(frozen=True)
class StravaTokenBundle:
    athlete_id: str
    granted_scopes: tuple[str, ...]
    access_token: str
    refresh_token: str
    expires_at: int


@dataclass(frozen=True)
class StravaConnectionRecord:
    installation_id: str
    bundle: StravaTokenBundle
    connected_at: float
    last_used_at: float
    token_revision: int
    state: str
    # The upload consent of a connection owned by one installation. It is read
    # with the tokens, so the two always describe the same sign-in.
    allows_activity_upload: bool = False
    # Bicino's own random ID of this authorization. It stays while the server
    # holds the authorization and is never derived from anything of Strava's.
    authorization_id: str | None = None


@dataclass(frozen=True)
class StravaOAuthSession:
    session_id: str
    installation_id: str
    deployment_channel: str
    created_at: float
    expires_at: float
    # True when this installation asked to upload rides, or already could.
    activity_upload: bool = False
    # The sign-in takes effect only once the app that started it confirms it.
    confirmation_required: bool = False
    # The one sign-in (purpose ``connect``): every permission was asked for.
    full_access: bool = False


@dataclass(frozen=True)
class StravaConnectionAccess:
    connection_id: str | None
    allows_private: bool
    allows_activity_upload: bool
    # The connection belongs to this installation alone. Its upload consent
    # then lives on the connection itself, not on a link.
    owned: bool = False
    # This installation was linked by a sign-in that its own app confirmed.
    sign_in_confirmed: bool = False


@dataclass(frozen=True)
class StravaConnectionEnding:
    """Why an authorization a phone knew ended, and when the server deleted it."""

    reason: str
    ended_at: float
    deleted_at: float | None


@dataclass(frozen=True)
class StravaActivityUploadToken:
    access_token: str = field(repr=False)
    expires_at: str = ""


@dataclass(frozen=True)
class StravaOAuthStart:
    session_id: str
    app_authorization_url: str
    web_authorization_url: str
    callback_scheme: str
    expires_at: str


@dataclass(frozen=True)
class StravaOAuthCallbackResult:
    session_id: str | None
    result: str
    return_scheme: str | None = None
    # Handed only to the browser that finished the sign-in, for its return to
    # the app. Nothing of the sign-in takes effect until the app presents it.
    confirmation: str | None = field(default=None, repr=False)


@dataclass(frozen=True)
class StravaHeldSignIn:
    """A sign-in Strava's page approved, waiting for its app's confirmation."""

    session: StravaOAuthSession
    code: str = field(repr=False)
    scopes: str


@dataclass(frozen=True)
class StravaRouteDownload:
    route_id: str
    gpx: bytes
    fetched_at: str
    delete_after: str


@dataclass(frozen=True)
class StravaRouteValidation:
    route_id: str
    checked_at: str


@dataclass(frozen=True)
class StravaTokenKeyRing:
    current_key_id: str
    keys: Mapping[str, bytes]

    def __post_init__(self) -> None:
        if STRAVA_KEY_ID_PATTERN.fullmatch(self.current_key_id) is None:
            raise ValueError("Strava token key ID is invalid")
        if self.current_key_id not in self.keys:
            raise ValueError("Strava current token key is missing")
        if any(
            STRAVA_KEY_ID_PATTERN.fullmatch(key_id) is None or len(key) != 32
            for key_id, key in self.keys.items()
        ):
            raise ValueError("Strava token keys must be uniquely named 32-byte keys")

    @classmethod
    def from_environment(cls) -> StravaTokenKeyRing:
        current_key_id = os.environ.get(
            "MAP_PLATFORM_STRAVA_TOKEN_KEY_ID",
            "",
        ).strip()
        current_key = _decode_key(
            os.environ.get("MAP_PLATFORM_STRAVA_TOKEN_KEY_BASE64", "")
        )
        keys: dict[str, bytes] = {current_key_id: current_key}
        previous = os.environ.get(
            "MAP_PLATFORM_STRAVA_PREVIOUS_TOKEN_KEYS",
            "",
        ).strip()
        for key_id, encoded in _previous_key_values(previous).items():
            if key_id in keys:
                raise ValueError("Strava token key IDs must be unique")
            keys[key_id] = _decode_key(encoded)
        return cls(current_key_id=current_key_id, keys=keys)

    def encrypt(
        self,
        installation_id: str,
        bundle: StravaTokenBundle,
    ) -> tuple[str, bytes, bytes]:
        key_id = self.current_key_id
        nonce = os.urandom(12)
        plaintext = _encode_bundle(bundle)
        ciphertext = AESGCM(self.keys[key_id]).encrypt(
            nonce,
            plaintext,
            _token_aad(installation_id, key_id),
        )
        return key_id, nonce, ciphertext

    def decrypt(
        self,
        installation_id: str,
        key_id: str,
        nonce: bytes,
        ciphertext: bytes,
    ) -> StravaTokenBundle:
        try:
            key = self.keys[key_id]
            plaintext = AESGCM(key).decrypt(
                nonce,
                ciphertext,
                _token_aad(installation_id, key_id),
            )
            return _decode_bundle(plaintext)
        except (InvalidTag, KeyError, ValueError, TypeError, StravaClientError) as exc:
            raise StravaIntegrationError(
                "strava_not_connected",
                status_code=401,
            ) from exc

    def seal_held_sign_in(
        self, session_id: str, code: str, scopes: str,
    ) -> tuple[str, bytes, bytes]:
        """Encrypt the authorization code of a sign-in that waits for its app."""
        key_id = self.current_key_id
        nonce = os.urandom(12)
        plaintext = json.dumps(
            {"code": code, "scopes": scopes}, sort_keys=True, separators=(",", ":"),
        ).encode("utf-8")
        return key_id, nonce, AESGCM(self.keys[key_id]).encrypt(
            nonce, plaintext, _held_sign_in_aad(session_id, key_id),
        )

    def open_held_sign_in(
        self, session_id: str, key_id: str, nonce: bytes, ciphertext: bytes,
    ) -> tuple[str, str]:
        try:
            plaintext = AESGCM(self.keys[key_id]).decrypt(
                nonce, ciphertext, _held_sign_in_aad(session_id, key_id),
            )
            document = loads_strict_json(plaintext, description="held Strava sign-in")
        except (InvalidTag, KeyError, ValueError, TypeError) as exc:
            raise StravaIntegrationError(
                "strava_oauth_session_invalid", status_code=409,
            ) from exc
        if (
            not isinstance(document, dict)
            or set(document) != {"code", "scopes"}
            or not isinstance(document["code"], str)
            or not isinstance(document["scopes"], str)
        ):
            raise StravaIntegrationError("strava_oauth_session_invalid", status_code=409)
        return document["code"], document["scopes"]


@dataclass(frozen=True)
class StravaIntegrationConfig:
    enabled: bool
    deployment_channel: str
    client_id: str | None
    client_secret: str | None
    redirect_uri: str | None
    return_scheme: str
    key_ring: StravaTokenKeyRing | None
    connection_idle_days: int
    activity_upload_mode: str = "off"
    sign_in_confirmation_mode: str = "development"

    @classmethod
    def from_environment(
        cls,
        deployment_channel: str,
    ) -> StravaIntegrationConfig:
        if deployment_channel not in {"development", "production"}:
            raise ValueError("Strava deployment channel is invalid")
        enabled = _environment_flag("MAP_PLATFORM_STRAVA_ENABLED", default=False)
        activity_upload_mode = strava_activity_upload_mode_from_environment()
        sign_in_confirmation_mode = strava_sign_in_confirmation_mode_from_environment()
        sensitive_names = (
            "MAP_PLATFORM_STRAVA_CLIENT_ID",
            "MAP_PLATFORM_STRAVA_CLIENT_SECRET",
            "MAP_PLATFORM_STRAVA_REDIRECT_URI",
            "MAP_PLATFORM_STRAVA_TOKEN_KEY_ID",
            "MAP_PLATFORM_STRAVA_TOKEN_KEY_BASE64",
            "MAP_PLATFORM_STRAVA_PREVIOUS_TOKEN_KEYS",
        )
        configured = enabled or any(os.environ.get(name, "").strip() for name in sensitive_names)
        return_scheme = (
            "bikecomputer-dev" if deployment_channel == "development" else "bikecomputer"
        )
        idle_days = _bounded_integer_environment(
            "MAP_PLATFORM_STRAVA_CONNECTION_IDLE_TTL_DAYS",
            default=STRAVA_CONNECTION_IDLE_DAYS,
            minimum=1,
            maximum=STRAVA_CONNECTION_IDLE_MAXIMUM_DAYS,
        )
        if not configured:
            return cls(
                enabled=False,
                deployment_channel=deployment_channel,
                client_id=None,
                client_secret=None,
                redirect_uri=None,
                return_scheme=return_scheme,
                key_ring=None,
                connection_idle_days=idle_days,
                activity_upload_mode=activity_upload_mode,
                sign_in_confirmation_mode=sign_in_confirmation_mode,
            )
        client_id = os.environ.get("MAP_PLATFORM_STRAVA_CLIENT_ID", "").strip()
        client_secret = os.environ.get("MAP_PLATFORM_STRAVA_CLIENT_SECRET", "")
        redirect_uri = os.environ.get("MAP_PLATFORM_STRAVA_REDIRECT_URI", "").strip()
        if not client_id.isascii() or not client_id.isdigit() or int(client_id) <= 0:
            raise ValueError("Strava client ID is invalid")
        if not client_secret:
            raise ValueError("Strava client secret is missing")
        expected_host = (
            "maps-dev.8o.vc" if deployment_channel == "development" else "maps.8o.vc"
        )
        parsed_redirect = urlparse(redirect_uri)
        if (
            parsed_redirect.scheme != "https"
            or parsed_redirect.hostname != expected_host
            or parsed_redirect.port is not None
            or parsed_redirect.path != "/v1/integrations/strava/oauth/callback"
            or parsed_redirect.params
            or parsed_redirect.query
            or parsed_redirect.fragment
            or parsed_redirect.username is not None
            or parsed_redirect.password is not None
        ):
            raise ValueError("Strava redirect URI does not match the deployment channel")
        return cls(
            enabled=enabled,
            deployment_channel=deployment_channel,
            client_id=client_id,
            client_secret=client_secret,
            redirect_uri=redirect_uri,
            return_scheme=return_scheme,
            key_ring=StravaTokenKeyRing.from_environment(),
            connection_idle_days=idle_days,
            activity_upload_mode=activity_upload_mode,
            sign_in_confirmation_mode=sign_in_confirmation_mode,
        )

    @property
    def is_fully_configured(self) -> bool:
        return all(
            value is not None
            for value in (
                self.client_id,
                self.client_secret,
                self.redirect_uri,
                self.key_ring,
            )
        )


class StravaIntegrationStore:
    def __init__(
        self,
        path: Path,
        *,
        key_ring: StravaTokenKeyRing | None,
        clock: Callable[[], float] = time.time,
    ):
        self.path = path
        self._key_ring = key_ring
        self._clock = clock
        self._schema_lock = threading.Lock()
        path.parent.mkdir(parents=True, exist_ok=True)
        self._initialize()

    def create_oauth_session(
        self,
        *,
        session_id: str,
        state: str,
        installation_id: str,
        deployment_channel: str,
        created_at: float,
        expires_at: float,
        activity_upload: bool = False,
        confirmation_required: bool = False,
        full_access: bool = False,
    ) -> None:
        _validate_session_values(session_id, state, installation_id)
        if full_access and not confirmation_required:
            raise ValueError("the one Strava sign-in is always held for confirmation")
        with self._transaction() as connection:
            connection.execute(
                """
                INSERT INTO oauth_sessions(
                    session_id, state_hash, installation_id,
                    deployment_channel, created_at, expires_at,
                    consumed_at, terminal_result, activity_upload,
                    confirmation_required, full_access
                ) VALUES (?, ?, ?, ?, ?, ?, NULL, NULL, ?, ?, ?)
                """,
                (
                    session_id,
                    _state_hash(state),
                    installation_id,
                    deployment_channel,
                    created_at,
                    expires_at,
                    bool(activity_upload),
                    bool(confirmation_required),
                    bool(full_access),
                ),
            )

    def consume_oauth_session(self, state: str) -> StravaOAuthSession:
        if STRAVA_STATE_PATTERN.fullmatch(state) is None:
            raise StravaIntegrationError(
                "strava_oauth_session_invalid",
                status_code=409,
            )
        now = self._clock()
        connection = self._connect()
        try:
            connection.execute("BEGIN IMMEDIATE")
            row = connection.execute(
                """
                SELECT session_id, installation_id, deployment_channel,
                       created_at, expires_at, consumed_at, activity_upload,
                       confirmation_required, full_access
                FROM oauth_sessions
                WHERE state_hash = ?
                """,
                (_state_hash(state),),
            ).fetchone()
            if row is None or row[5] is not None or float(row[4]) <= now:
                connection.rollback()
                raise StravaIntegrationError(
                    "strava_oauth_session_invalid",
                    status_code=409,
                )
            updated = connection.execute(
                """
                UPDATE oauth_sessions
                SET consumed_at = ?
                WHERE session_id = ? AND consumed_at IS NULL
                """,
                (now, row[0]),
            )
            if updated.rowcount != 1:
                connection.rollback()
                raise StravaIntegrationError(
                    "strava_oauth_session_invalid",
                    status_code=409,
                )
            connection.commit()
            return StravaOAuthSession(
                session_id=str(row[0]),
                installation_id=str(row[1]),
                deployment_channel=str(row[2]),
                created_at=float(row[3]),
                expires_at=float(row[4]),
                activity_upload=bool(row[6]),
                confirmation_required=bool(row[7]),
                full_access=bool(row[8]),
            )
        finally:
            connection.close()

    def hold_sign_in(
        self,
        session: StravaOAuthSession,
        *,
        code: str,
        scopes: str,
        confirmation: str,
    ) -> None:
        """Keep an approved sign-in, unused, until its app confirms it.

        Nothing about the athlete is known or stored: the authorization code
        is kept encrypted and exchanged only after the confirmation.
        """
        if self._key_ring is None:
            raise StravaIntegrationError("strava_temporarily_unavailable", status_code=503)
        key_id, nonce, ciphertext = self._key_ring.seal_held_sign_in(
            session.session_id, code, scopes,
        )
        now = self._clock()
        with self._transaction() as connection:
            updated = connection.execute(
                """
                UPDATE oauth_sessions
                SET terminal_result = 'approved', confirmation_hash = ?,
                    held_key_id = ?, held_nonce = ?, held_ciphertext = ?,
                    expires_at = MAX(expires_at, ?)
                WHERE session_id = ? AND installation_id = ? AND deployment_channel = ?
                  AND consumed_at IS NOT NULL AND terminal_result IS NULL
                """,
                (
                    _state_hash(confirmation), key_id, nonce, ciphertext,
                    now + STRAVA_SIGN_IN_CONFIRMATION_SECONDS,
                    session.session_id, session.installation_id, session.deployment_channel,
                ),
            )
            if updated.rowcount != 1:
                raise StravaIntegrationError("strava_oauth_session_invalid", status_code=409)

    def redeem_held_sign_in(
        self,
        *,
        session_id: str,
        installation_id: str,
        deployment_channel: str,
        confirmation: str,
    ) -> StravaHeldSignIn | None:
        """Use up a held sign-in of this installation and return its code.

        A sign-in gets one attempt: a wrong or late value ends it as well.
        Another installation's attempt finds nothing and leaves it intact.
        """
        if (
            self._key_ring is None
            or STRAVA_SESSION_ID_PATTERN.fullmatch(session_id) is None
            or STRAVA_SIGN_IN_CONFIRMATION_PATTERN.fullmatch(confirmation) is None
        ):
            return None
        now = self._clock()
        connection = self._connect()
        try:
            connection.execute("BEGIN IMMEDIATE")
            row = connection.execute(
                """
                SELECT created_at, expires_at, consumed_at, activity_upload,
                       confirmation_hash, held_key_id, held_nonce, held_ciphertext,
                       full_access
                FROM oauth_sessions
                WHERE session_id = ? AND installation_id = ? AND deployment_channel = ?
                  AND terminal_result = 'approved'
                  AND confirmation_hash IS NOT NULL
                """,
                (session_id, installation_id, deployment_channel),
            ).fetchone()
            if row is None:
                connection.rollback()
                return None
            connection.execute(
                """
                UPDATE oauth_sessions
                SET terminal_result = 'confirming', confirmation_hash = NULL,
                    held_key_id = NULL, held_nonce = NULL, held_ciphertext = NULL
                WHERE session_id = ?
                """,
                (session_id,),
            )
            connection.commit()
        finally:
            connection.close()
        (
            created_at, expires_at, consumed_at, activity_upload, expected,
            key_id, nonce, sealed, full_access,
        ) = row
        if (
            consumed_at is None
            or float(consumed_at) + STRAVA_SIGN_IN_CONFIRMATION_SECONDS <= now
            or not hmac.compare_digest(str(expected), _state_hash(confirmation))
            or key_id is None or nonce is None or sealed is None
        ):
            self.mark_oauth_result(session_id, "invalid")
            return None
        try:
            code, scopes = self._key_ring.open_held_sign_in(
                session_id, str(key_id), bytes(nonce), bytes(sealed),
            )
        except StravaIntegrationError:
            self.mark_oauth_result(session_id, "invalid")
            return None
        return StravaHeldSignIn(
            session=StravaOAuthSession(
                session_id=session_id,
                installation_id=installation_id,
                deployment_channel=deployment_channel,
                created_at=float(created_at),
                expires_at=float(expires_at),
                activity_upload=bool(activity_upload),
                confirmation_required=True,
                full_access=bool(full_access),
            ),
            code=code,
            scopes=scopes,
        )

    def mark_oauth_result(self, session_id: str, result: str) -> None:
        bounded_result = result if re.fullmatch(r"[a-z_]{1,64}", result) else "failed"
        with self._transaction() as connection:
            connection.execute(
                "UPDATE oauth_sessions SET terminal_result = ? WHERE session_id = ?",
                (bounded_result, session_id),
            )

    def prune_oauth_sessions(self, *, now: float | None = None) -> int:
        cutoff = self._clock() if now is None else now
        with self._transaction() as connection:
            cursor = connection.execute(
                """
                DELETE FROM oauth_sessions
                WHERE expires_at <= ?
                   OR (consumed_at IS NOT NULL AND consumed_at <= ?)
                """,
                (cutoff, cutoff - 24 * 60 * 60),
            )
            return max(cursor.rowcount, 0)

    def put_connection(
        self,
        installation_id: str,
        bundle: StravaTokenBundle,
        *,
        connected_at: float,
        link: tuple[str, str] | None = None,
        previous_link: tuple[str, str] | None = None,
        migrate_production_links: bool = False,
        end_upload_consents: bool = False,
        confirmed: bool = False,
    ) -> None:
        """Store a sign-in's tokens.

        A sign-in never turns uploads on by itself: every link or connection it
        writes starts without the upload consent, which only
        ``allow_activity_upload`` records. ``confirmed`` says that the app which
        started the sign-in confirmed it; only such a link is recorded as one.

        The authorization keeps its ID while the server holds it for the same
        athlete. A row that had ended, or that held another athlete, gets a new
        one, and the old one is recorded as ended and deleted.
        """
        key_id, nonce, ciphertext = self._encrypt(installation_id, bundle)
        grants_activity_upload = STRAVA_ACTIVITY_UPLOAD_SCOPE in bundle.granted_scopes
        with self._transaction() as connection:
            authorization_id = self._continuing_authorization_id(
                connection, installation_id, bundle.athlete_id, now=connected_at,
            )
            updated = connection.execute(
                """
                INSERT INTO connections(
                    installation_id, key_id, nonce, ciphertext,
                    token_revision, connected_at, last_used_at,
                    state, refresh_lease_id, refresh_lease_expires_at,
                    updated_at, revocation_started_at, allows_activity_upload,
                    authorization_id
                ) VALUES (?, ?, ?, ?, 1, ?, ?, 'active', NULL, NULL, ?, NULL, 0, ?)
                ON CONFLICT(installation_id) DO UPDATE SET
                    allows_activity_upload = 0,
                    authorization_id = excluded.authorization_id,
                    key_id = excluded.key_id,
                    nonce = excluded.nonce,
                    ciphertext = excluded.ciphertext,
                    token_revision = connections.token_revision + 1,
                    connected_at = excluded.connected_at,
                    last_used_at = excluded.last_used_at,
                    state = 'active',
                    refresh_lease_id = NULL,
                    refresh_lease_expires_at = NULL,
                    updated_at = excluded.updated_at,
                    revocation_started_at = NULL
                WHERE ? OR connections.state = 'active'
                """,
                (
                    installation_id,
                    key_id,
                    nonce,
                    ciphertext,
                    connected_at,
                    connected_at,
                    connected_at,
                    authorization_id,
                    link is None or migrate_production_links,
                ),
            )
            if migrate_production_links:
                self._migrate_production_links(connection, installation_id, bundle.athlete_id)
            if previous_link is not None:
                self._remove_link(connection, *previous_link, now=connected_at)
            if link is not None:
                if not updated.rowcount:
                    raise StravaIntegrationError("strava_oauth_session_invalid", status_code=409)
                channel, linked_installation = link
                self._remove_link(
                    connection, channel, linked_installation, now=connected_at,
                    keep_grant=installation_id,
                )
                table = _OWNER_LINKS if installation_id == _SHARED_OWNER_GRANT else _ATHLETE_LINKS
                connection.execute(
                    f"""
                    INSERT INTO {table}(
                        deployment_channel, installation_id, grant_id, last_used_at,
                        allows_private_routes, allows_activity_upload, sign_in_confirmed
                    ) VALUES (?, ?, ?, ?, ?, 0, ?)
                    ON CONFLICT(deployment_channel, installation_id) DO UPDATE SET
                        grant_id = excluded.grant_id, last_used_at = excluded.last_used_at,
                        allows_private_routes = excluded.allows_private_routes,
                        allows_activity_upload = 0,
                        sign_in_confirmed = excluded.sign_in_confirmed
                    """,
                    (channel, linked_installation, installation_id, connected_at,
                     "read_all" in bundle.granted_scopes, bool(confirmed)),
                )
                if not grants_activity_upload or end_upload_consents:
                    # The newest provider token cannot upload, or the one before
                    # it could not. No installation sharing this grant may keep
                    # an upload consent from before that.
                    connection.execute(
                        f"UPDATE {table} SET allows_activity_upload = 0 WHERE grant_id = ?",
                        (installation_id,),
                    )
                if "read_all" not in bundle.granted_scopes:
                    # The provider may rotate its refresh token on this exchange.
                    # Persist the latest grant and record the reduced consent.
                    connection.execute(
                        f"UPDATE {table} SET allows_private_routes = 0 WHERE grant_id = ?",
                        (installation_id,),
                    )
                if channel == "production":
                    if migrate_production_links:
                        # Same-athlete legacy rows have already been consolidated.
                        # A remaining row belongs to a prior connection.
                        ended = connection.execute(
                            """
                            UPDATE connections
                            SET state = 'pending_revocation', revocation_started_at = ?,
                                refresh_lease_id = NULL, refresh_lease_expires_at = NULL, updated_at = ?
                            WHERE installation_id = ? AND state = 'active'
                            RETURNING authorization_id
                            """,
                            (connected_at, connected_at, linked_installation),
                        ).fetchone()
                        if ended is not None:
                            self._end_authorization(
                                connection, ended[0], "disconnected", now=connected_at,
                            )
                    else:
                        removed = connection.execute(
                            """
                            DELETE FROM connections WHERE installation_id = ?
                            RETURNING authorization_id
                            """,
                            (linked_installation,),
                        ).fetchone()
                        if removed is not None:
                            self._end_authorization(
                                connection, removed[0], "disconnected",
                                now=connected_at, deleted=True,
                            )

    def _continuing_authorization_id(
        self, connection: sqlite3.Connection, grant_id: str, athlete_id: str, *, now: float,
    ) -> str:
        """The ID the authorization stored under ``grant_id`` has after this sign-in."""
        row = connection.execute(
            """
            SELECT authorization_id, state, key_id, nonce, ciphertext
            FROM connections WHERE installation_id = ?
            """,
            (grant_id,),
        ).fetchone()
        if row is None:
            return _new_authorization_id()
        previous_id, state, key_id, nonce, ciphertext = row
        same_athlete = False
        try:
            same_athlete = self._decrypt(
                installation_id=grant_id, key_id=str(key_id),
                nonce=bytes(nonce), ciphertext=bytes(ciphertext),
            ).athlete_id == athlete_id
        except StravaIntegrationError:
            same_athlete = False
        if previous_id is not None and state == "active" and same_athlete:
            return str(previous_id)
        if previous_id is not None:
            # The authorization this row held has ended: it was being revoked,
            # or it was another athlete's. Its tokens are replaced now.
            self._end_authorization(
                connection, previous_id, "disconnected", now=now, deleted=True,
            )
        return _new_authorization_id()

    @staticmethod
    def _end_authorization(
        connection: sqlite3.Connection,
        authorization_id: object,
        reason: str,
        *,
        now: float,
        deleted: bool = False,
    ) -> None:
        """Record that an authorization ended, and when its data was deleted.

        The first reason recorded stands. A deletion is recorded once.
        """
        if authorization_id is None:
            return
        if reason not in STRAVA_ENDING_REASONS:
            raise ValueError("Strava ending reason is invalid")
        connection.execute(
            """
            INSERT INTO strava_ended_authorizations(
                authorization_id, reason, ended_at, deleted_at
            ) VALUES (?, ?, ?, ?)
            ON CONFLICT(authorization_id) DO UPDATE SET
                deleted_at = COALESCE(strava_ended_authorizations.deleted_at, excluded.deleted_at)
            """,
            (str(authorization_id), reason, now, now if deleted else None),
        )
        # The ending answers every phone now; why each phone left is not needed.
        connection.execute(
            "DELETE FROM strava_link_departures WHERE authorization_id = ?", (str(authorization_id),),
        )
        # No phone can send under an authorization that ended, so its rides,
        # their sends and any hold on its sends go with it at once.
        connection.execute(
            "DELETE FROM strava_rides WHERE authorization_id = ?", (str(authorization_id),),
        )
        connection.execute(
            "DELETE FROM strava_limit_holds WHERE scope = ?", ("auth:" + str(authorization_id),),
        )
        connection.execute(
            "DELETE FROM strava_usage_checks WHERE authorization_id = ?", (str(authorization_id),),
        )
        connection.execute(
            "DELETE FROM strava_events WHERE authorization_id = ?", (str(authorization_id),),
        )
        connection.execute(
            "DELETE FROM strava_event_budget WHERE authorization_id = ?", (str(authorization_id),),
        )

    def _migrate_production_links(
        self, connection: sqlite3.Connection, grant_id: str, athlete_id: str,
    ) -> None:
        # Existing production connections are keyed by installation. Consolidate
        # this athlete's copies without sending provider deauthorization.
        rows = connection.execute(
            """
            SELECT installation_id, key_id, nonce, ciphertext, last_used_at, state
            FROM connections WHERE installation_id GLOB 'inst_v2_*'
            """
        ).fetchall()
        for installation, key_id, nonce, ciphertext, last_used, state in rows:
            try:
                bundle = self._decrypt(
                    installation_id=installation, key_id=key_id, nonce=nonce, ciphertext=ciphertext,
                )
            except StravaIntegrationError:
                # Preserve an unreadable legacy row for its existing lifecycle.
                continue
            if bundle.athlete_id != athlete_id:
                continue
            if state == "active":
                table = _OWNER_LINKS if grant_id == _SHARED_OWNER_GRANT else _ATHLETE_LINKS
                connection.execute(
                    f"""
                    INSERT INTO {table}(
                        deployment_channel, installation_id, grant_id, last_used_at, allows_private_routes
                    ) SELECT 'production', ?, ?, ?, ?
                      WHERE NOT EXISTS (
                          SELECT 1 FROM strava_installation_links
                          WHERE deployment_channel = 'production' AND installation_id = ?
                      )
                    """,
                    (installation, grant_id, last_used, "read_all" in bundle.granted_scopes, installation),
                )
            connection.execute("DELETE FROM connections WHERE installation_id = ?", (installation,))

    def use_connection_link(self, channel: str, installation_id: str) -> tuple[str, bool] | None:
        with self._transaction() as connection:
            for table in _LINK_TABLES:
                row = connection.execute(
                    f"""
                    UPDATE {table} SET last_used_at = ?
                    WHERE deployment_channel = ? AND installation_id = ?
                    RETURNING grant_id, allows_private_routes
                    """,
                    (self._clock(), channel, installation_id),
                ).fetchone()
                if row is not None:
                    return str(row[0]), bool(row[1])
        return None

    @staticmethod
    def linked_authorization(
        connection: sqlite3.Connection,
        channel: str,
        installation_id: str,
        authorization_id: str,
        *,
        allow_owned: bool = False,
    ) -> sqlite3.Row | None:
        """Check the phone and its grant in the same transaction as the ride."""
        for table in _LINK_TABLES:
            link = connection.execute(
                f"""
                SELECT c.authorization_id, c.token_revision, l.grant_id,
                       l.sign_in_confirmed, l.allows_private_routes
                FROM {table} l LEFT JOIN connections c
                  ON l.grant_id = c.installation_id AND c.state = 'active'
                WHERE l.deployment_channel = ? AND l.installation_id = ?
                """,
                (channel, installation_id),
            ).fetchone()
            if link is not None:
                return link if link["authorization_id"] == authorization_id else None
        if allow_owned:
            return connection.execute(
                """
                SELECT authorization_id, token_revision, installation_id AS grant_id,
                       0 AS sign_in_confirmed, 0 AS allows_private_routes
                FROM connections
                WHERE installation_id = ? AND authorization_id = ? AND state = 'active'
                  AND NOT EXISTS (
                      SELECT 1 FROM strava_installation_links WHERE grant_id = connections.installation_id
                  )
                """,
                (installation_id, authorization_id),
            ).fetchone()
        return None

    def use_connection_link_access(
        self, channel: str, installation_id: str,
    ) -> tuple[str, bool, bool, bool] | None:
        """Return the grant, private-route consent, upload consent and whether
        the link's sign-in was confirmed by its own app."""
        with self._transaction() as connection:
            for table in _LINK_TABLES:
                row = connection.execute(
                    f"""
                    UPDATE {table} SET last_used_at = ?
                    WHERE deployment_channel = ? AND installation_id = ?
                    RETURNING grant_id, allows_private_routes, allows_activity_upload,
                              sign_in_confirmed
                    """,
                    (self._clock(), channel, installation_id),
                ).fetchone()
                if row is not None:
                    return str(row[0]), bool(row[1]), bool(row[2]), bool(row[3])
        return None

    def allow_activity_upload(self, channel: str, installation_id: str, grant_id: str) -> bool:
        """Record one installation's upload consent, if it still uses that grant."""
        with self._transaction() as connection:
            if grant_id == installation_id:
                # A connection owned by this installation alone.
                updated = connection.execute(
                    """
                    UPDATE connections SET allows_activity_upload = 1
                    WHERE installation_id = ? AND state = 'active'
                      AND NOT EXISTS (
                        SELECT 1 FROM strava_installation_links
                        WHERE deployment_channel = ? AND installation_id = ?
                      )
                    """,
                    (installation_id, channel, installation_id),
                )
                return updated.rowcount == 1
            for table in _LINK_TABLES:
                updated = connection.execute(
                    f"""
                    UPDATE {table} SET allows_activity_upload = 1
                    WHERE deployment_channel = ? AND installation_id = ? AND grant_id = ?
                    """,
                    (channel, installation_id, grant_id),
                )
                if updated.rowcount == 1:
                    return True
        return False

    def expire_connection_links(self, *, cutoff: float) -> None:
        now = self._clock()
        with self._transaction() as connection:
            for table in _LINK_TABLES:
                connection.execute(
                    f"""
                    INSERT OR REPLACE INTO strava_link_departures(
                        deployment_channel, installation_id, authorization_id, reason, departed_at
                    )
                    SELECT links.deployment_channel, links.installation_id,
                           connections.authorization_id, 'idle', ?
                    FROM {table} AS links
                    JOIN connections ON connections.installation_id = links.grant_id
                    WHERE links.last_used_at <= ? AND connections.authorization_id IS NOT NULL
                    """,
                    (now, cutoff),
                )
                connection.execute(f"DELETE FROM {table} WHERE last_used_at <= ?", (cutoff,))

    def unlink_connection(self, channel: str, installation_id: str) -> bool:
        """Remove one link and queue provider revocation only after the last link."""
        with self._transaction() as connection:
            return self._remove_link(
                connection, channel, installation_id, now=self._clock(), departure="disconnected",
            )

    def remove_all_links(self, grant_id: str, *, reason: str) -> str | None:
        """End an authorization for every phone. Returns its ID if it was active.

        The authorization is queued for revocation at once, so no phone can use
        it again, whatever happens to the revocation request that follows.
        """
        now = self._clock()
        with self._transaction() as connection:
            for table in _LINK_TABLES:
                connection.execute(f"DELETE FROM {table} WHERE grant_id = ?", (grant_id,))
            ended = connection.execute(
                """
                UPDATE connections
                SET state = 'pending_revocation', revocation_started_at = ?,
                    refresh_lease_id = NULL, refresh_lease_expires_at = NULL,
                    updated_at = ?
                WHERE installation_id = ? AND state = 'active'
                RETURNING authorization_id
                """,
                (now, now, grant_id),
            ).fetchone()
            if ended is None:
                return None
            self._end_authorization(connection, ended[0], reason, now=now)
            return None if ended[0] is None else str(ended[0])

    def other_link_count(self, grant_id: str, channel: str, installation_id: str) -> int:
        """How many other phones use this authorization."""
        with self._transaction() as connection:
            row = connection.execute(
                """
                SELECT COUNT(*) FROM strava_installation_links
                WHERE grant_id = ?
                  AND NOT (deployment_channel = ? AND installation_id = ?)
                """,
                (grant_id, channel, installation_id),
            ).fetchone()
        return int(row[0]) if row is not None else 0

    def active_grant_for_authorization(self, authorization_id: str) -> str | None:
        """The grant that holds this authorization, while it is active."""
        if STRAVA_AUTHORIZATION_ID_PATTERN.fullmatch(authorization_id) is None:
            return None
        with self._transaction() as connection:
            row = connection.execute(
                """
                SELECT installation_id FROM connections
                WHERE authorization_id = ? AND state = 'active'
                """,
                (authorization_id,),
            ).fetchone()
        return None if row is None else str(row[0])

    def ending(self, authorization_id: str) -> StravaConnectionEnding | None:
        if STRAVA_AUTHORIZATION_ID_PATTERN.fullmatch(authorization_id) is None:
            return None
        with self._transaction() as connection:
            row = connection.execute(
                """
                SELECT reason, ended_at, deleted_at FROM strava_ended_authorizations
                WHERE authorization_id = ?
                """,
                (authorization_id,),
            ).fetchone()
        if row is None:
            return None
        return StravaConnectionEnding(
            reason=str(row[0]),
            ended_at=float(row[1]),
            deleted_at=None if row[2] is None else float(row[2]),
        )

    def departure(
        self, channel: str, installation_id: str, authorization_id: str,
    ) -> tuple[str, float] | None:
        """Why and when this phone left an authorization that lives on."""
        with self._transaction() as connection:
            row = connection.execute(
                """
                SELECT reason, departed_at FROM strava_link_departures
                WHERE deployment_channel = ? AND installation_id = ? AND authorization_id = ?
                """,
                (channel, installation_id, authorization_id),
            ).fetchone()
        return None if row is None else (str(row[0]), float(row[1]))

    def prune_endings(self, *, cutoff: float) -> int:
        """Forget endings whose deletion is older than the retention period."""
        with self._transaction() as connection:
            cursor = connection.execute(
                """
                DELETE FROM strava_ended_authorizations
                WHERE COALESCE(deleted_at, ended_at) <= ?
                  AND (
                      deleted_at IS NOT NULL
                      OR NOT EXISTS (
                          SELECT 1 FROM connections
                          WHERE connections.authorization_id
                              = strava_ended_authorizations.authorization_id
                      )
                  )
                """,
                (cutoff,),
            )
            connection.execute(
                "DELETE FROM strava_link_departures WHERE departed_at <= ?", (cutoff,),
            )
            return max(cursor.rowcount, 0)

    @staticmethod
    def _remove_link(
        connection: sqlite3.Connection, channel: str, installation_id: str, *, now: float,
        keep_grant: str | None = None, departure: str | None = None,
    ) -> bool:
        detached = []
        for table in _LINK_TABLES:
            removed = connection.execute(
                f"""
                DELETE FROM {table}
                WHERE deployment_channel = ? AND installation_id = ?
                  AND (? IS NULL OR grant_id != ?)
                RETURNING grant_id
                """,
                (channel, installation_id, keep_grant, keep_grant),
            ).fetchone()
            if removed is not None:
                detached.append(removed[0])
        if departure is not None:
            for grant_id in detached:
                connection.execute(
                    """
                    INSERT OR REPLACE INTO strava_link_departures(
                        deployment_channel, installation_id, authorization_id, reason, departed_at
                    )
                    SELECT ?, ?, authorization_id, ?, ?
                    FROM connections
                    WHERE installation_id = ? AND authorization_id IS NOT NULL
                    """,
                    (channel, installation_id, departure, now, grant_id),
                )
        pending = False
        for grant_id in detached:
            ended = connection.execute(
                """
                UPDATE connections
                SET state = 'pending_revocation', revocation_started_at = ?,
                    refresh_lease_id = NULL, refresh_lease_expires_at = NULL,
                    updated_at = ?
                WHERE installation_id = ? AND state = 'active'
                  AND NOT EXISTS (SELECT 1 FROM strava_installation_links WHERE grant_id = ?)
                RETURNING authorization_id
                """,
                (now, now, grant_id, grant_id),
            ).fetchone()
            if ended is not None:
                pending = True
                # The last phone left. The phone knows why; the record is for
                # the server's later confirmation that the data is deleted.
                StravaIntegrationStore._end_authorization(
                    connection, ended[0], "disconnected", now=now,
                )
        return pending

    def connection(
        self,
        installation_id: str,
        *,
        include_pending: bool = False,
    ) -> StravaConnectionRecord | None:
        state_clause = "state IN ('active', 'pending_revocation')" if include_pending else "state = 'active'"
        with self._transaction() as connection:
            row = connection.execute(
                f"""
                SELECT installation_id, key_id, nonce, ciphertext,
                       token_revision, connected_at, last_used_at, state,
                       allows_activity_upload, authorization_id
                FROM connections
                WHERE installation_id = ? AND {state_clause}
                """,
                (installation_id,),
            ).fetchone()
        if row is None:
            return None
        bundle = self._decrypt(
            installation_id=str(row[0]),
            key_id=str(row[1]),
            nonce=bytes(row[2]),
            ciphertext=bytes(row[3]),
        )
        record = StravaConnectionRecord(
            installation_id=str(row[0]),
            bundle=bundle,
            token_revision=int(row[4]),
            connected_at=float(row[5]),
            last_used_at=float(row[6]),
            state=str(row[7]),
            allows_activity_upload=bool(row[8]),
            authorization_id=None if row[9] is None else str(row[9]),
        )
        if self._key_ring is not None and row[1] != self._key_ring.current_key_id:
            self._reencrypt(record)
        return record

    def athlete_grant_id(self, athlete_id: str) -> str | None:
        # Athlete identity stays inside the encrypted bundle.
        with self._transaction() as connection:
            rows = connection.execute(
                """
                SELECT installation_id, key_id, nonce, ciphertext
                FROM connections
                WHERE installation_id = ? OR installation_id GLOB ?
                """,
                (_SHARED_OWNER_GRANT, _ATHLETE_GRANT_PREFIX + "*"),
            ).fetchall()
        for grant_id, key_id, nonce, ciphertext in rows:
            try:
                bundle = self._decrypt(
                    installation_id=grant_id, key_id=key_id, nonce=nonce, ciphertext=ciphertext,
                )
            except StravaIntegrationError:
                continue
            if bundle.athlete_id == athlete_id:
                return grant_id
        return None

    def connection_exists(self, installation_id: str) -> bool:
        with self._transaction() as connection:
            return connection.execute(
                "SELECT 1 FROM connections WHERE installation_id = ?",
                (installation_id,),
            ).fetchone() is not None

    def connection_authorization_id(
        self,
        installation_id: str,
        *,
        include_pending: bool = False,
    ) -> str | None:
        state_clause = "state IN ('active', 'pending_revocation')" if include_pending else "state = 'active'"
        with self._transaction() as connection:
            row = connection.execute(
                f"""
                SELECT authorization_id
                FROM connections
                WHERE installation_id = ? AND {state_clause}
                """,
                (installation_id,),
            ).fetchone()
        if row is None or row[0] is None:
            return None
        return str(row[0])

    def touch_connection(self, installation_id: str, *, now: float) -> None:
        with self._transaction() as connection:
            connection.execute(
                """
                UPDATE connections
                SET last_used_at = ?, updated_at = ?
                WHERE installation_id = ? AND state = 'active'
                """,
                (now, now, installation_id),
            )

    def claim_refresh(
        self,
        installation_id: str,
        *,
        expected_revision: int,
        lease_id: str,
        now: float,
    ) -> bool:
        with self._transaction() as connection:
            cursor = connection.execute(
                """
                UPDATE connections
                SET refresh_lease_id = ?, refresh_lease_expires_at = ?, updated_at = ?
                WHERE installation_id = ?
                  AND state = 'active'
                  AND token_revision = ?
                  AND (
                      refresh_lease_id IS NULL
                      OR refresh_lease_expires_at IS NULL
                      OR refresh_lease_expires_at <= ?
                  )
                """,
                (
                    lease_id,
                    now + STRAVA_REFRESH_LEASE_SECONDS,
                    now,
                    installation_id,
                    expected_revision,
                    now,
                ),
            )
            return cursor.rowcount == 1

    def complete_refresh(
        self,
        installation_id: str,
        *,
        expected_revision: int,
        lease_id: str,
        bundle: StravaTokenBundle,
        now: float,
    ) -> bool:
        key_id, nonce, ciphertext = self._encrypt(installation_id, bundle)
        with self._transaction() as connection:
            cursor = connection.execute(
                """
                UPDATE connections
                SET key_id = ?, nonce = ?, ciphertext = ?,
                    token_revision = token_revision + 1,
                    refresh_lease_id = NULL,
                    refresh_lease_expires_at = NULL,
                    last_used_at = ?, updated_at = ?
                WHERE installation_id = ?
                  AND state = 'active'
                  AND token_revision = ?
                  AND refresh_lease_id = ?
                """,
                (
                    key_id,
                    nonce,
                    ciphertext,
                    now,
                    now,
                    installation_id,
                    expected_revision,
                    lease_id,
                ),
            )
            return cursor.rowcount == 1

    def release_refresh(self, installation_id: str, lease_id: str) -> None:
        with self._transaction() as connection:
            connection.execute(
                """
                UPDATE connections
                SET refresh_lease_id = NULL,
                    refresh_lease_expires_at = NULL,
                    updated_at = ?
                WHERE installation_id = ? AND refresh_lease_id = ?
                """,
                (self._clock(), installation_id, lease_id),
            )

    def mark_pending_revocation(
        self,
        installation_id: str,
        *,
        started_at: float | None = None,
        reason: str = "disconnected",
    ) -> bool:
        now = self._clock()
        revocation_started_at = now if started_at is None else started_at
        with self._transaction() as connection:
            ended = connection.execute(
                """
                UPDATE connections
                SET state = 'pending_revocation',
                    refresh_lease_id = NULL,
                    refresh_lease_expires_at = NULL,
                    revocation_started_at = CASE
                        WHEN state = 'active' OR revocation_started_at IS NULL THEN ?
                        ELSE revocation_started_at
                    END,
                    updated_at = ?
                WHERE installation_id = ?
                  AND NOT EXISTS (
                      SELECT 1 FROM strava_installation_links WHERE grant_id = connections.installation_id
                  )
                RETURNING authorization_id
                """,
                (revocation_started_at, now, installation_id),
            ).fetchone()
            if ended is None:
                return False
            self._end_authorization(connection, ended[0], reason, now=now)
            return True

    def delete_connection(self, installation_id: str, *, reason: str = "disconnected") -> bool:
        """Delete an authorization and everything kept with it.

        ``reason`` applies only when no ending was recorded before.
        """
        now = self._clock()
        with self._transaction() as connection:
            removed = connection.execute(
                "DELETE FROM connections WHERE installation_id = ? RETURNING authorization_id",
                (installation_id,),
            ).fetchone()
            if removed is None:
                return False
            self._end_authorization(connection, removed[0], reason, now=now, deleted=True)
            return True

    def delete_rejected_connection(self, record: StravaConnectionRecord) -> None:
        """Delete an authorization whose refresh token Strava refused for good."""
        now = self._clock()
        with self._transaction() as connection:
            removed = connection.execute(
                """
                DELETE FROM connections
                WHERE installation_id = ? AND token_revision = ? AND connected_at = ?
                  AND state = 'active'
                RETURNING authorization_id
                """,
                (record.installation_id, record.token_revision, record.connected_at),
            ).fetchone()
            if removed is not None:
                self._end_authorization(connection, removed[0], "revoked", now=now, deleted=True)

    def pending_revocation_ids(self) -> tuple[str, ...]:
        with self._transaction() as connection:
            rows = connection.execute(
                """
                SELECT installation_id
                FROM connections
                WHERE state = 'pending_revocation'
                ORDER BY COALESCE(revocation_started_at, updated_at), installation_id
                """
            ).fetchall()
        return tuple(str(row[0]) for row in rows)

    def expired_pending_revocation_ids(self, *, cutoff: float) -> tuple[str, ...]:
        with self._transaction() as connection:
            rows = connection.execute(
                """
                SELECT installation_id
                FROM connections
                WHERE state = 'pending_revocation'
                  AND COALESCE(revocation_started_at, updated_at) <= ?
                ORDER BY COALESCE(revocation_started_at, updated_at), installation_id
                """,
                (cutoff,),
            ).fetchall()
        return tuple(str(row[0]) for row in rows)

    def delete_pending_connections(self, installation_ids: tuple[str, ...]) -> int:
        if not installation_ids:
            return 0
        with self._transaction() as connection:
            deleted = 0
            now = self._clock()
            for installation_id in installation_ids:
                removed = connection.execute(
                    """
                    DELETE FROM connections
                    WHERE installation_id = ? AND state = 'pending_revocation'
                    RETURNING authorization_id
                    """,
                    (installation_id,),
                ).fetchone()
                if removed is not None:
                    deleted += 1
                    self._end_authorization(
                        connection, removed[0], "disconnected", now=now, deleted=True,
                    )
            return deleted

    def idle_connection_ids(self, *, cutoff: float) -> tuple[str, ...]:
        with self._transaction() as connection:
            rows = connection.execute(
                """
                SELECT installation_id
                FROM connections
                WHERE state = 'active' AND last_used_at <= ?
                  AND NOT EXISTS (
                      SELECT 1 FROM strava_installation_links WHERE grant_id = connections.installation_id
                  )
                ORDER BY last_used_at, installation_id
                """,
                (cutoff,),
            ).fetchall()
        return tuple(str(row[0]) for row in rows)

    def _initialize(self) -> None:
        with self._schema_lock:
            connection = self._connect()
            try:
                connection.execute("PRAGMA journal_mode=WAL")
                connection.execute("BEGIN IMMEDIATE")
                connection.execute(
                    """
                    CREATE TABLE IF NOT EXISTS strava_schema(
                        singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
                        schema_version INTEGER NOT NULL
                    )
                    """
                )
                connection.execute(
                    "INSERT OR IGNORE INTO strava_schema(singleton, schema_version) VALUES (1, 1)"
                )
                version = connection.execute(
                    "SELECT schema_version FROM strava_schema WHERE singleton = 1"
                ).fetchone()
                if (
                    version is None
                    or int(version[0]) < 1
                    or int(version[0]) > STRAVA_STORAGE_SCHEMA_VERSION
                ):
                    raise ValueError("unsupported Strava integration database schema")
                connection.execute(
                    """
                    CREATE TABLE IF NOT EXISTS oauth_sessions(
                        session_id TEXT PRIMARY KEY,
                        state_hash TEXT NOT NULL UNIQUE,
                        installation_id TEXT NOT NULL,
                        deployment_channel TEXT NOT NULL,
                        created_at REAL NOT NULL,
                        expires_at REAL NOT NULL,
                        consumed_at REAL,
                        terminal_result TEXT
                    )
                    """
                )
                connection.execute(
                    "CREATE INDEX IF NOT EXISTS oauth_sessions_expiry ON oauth_sessions(expires_at)"
                )
                # Added without a schema-version change: the previous controller
                # names its columns on insert, so it keeps working after a
                # rollback and leaves the default (no upload) in place.
                self._add_column_if_missing(
                    connection, "oauth_sessions", "activity_upload",
                    "INTEGER NOT NULL DEFAULT 0 CHECK(activity_upload IN (0, 1))",
                )
                # A sign-in that waits for its app's confirmation: the hash of
                # the confirmation and the encrypted authorization code.
                self._add_column_if_missing(
                    connection, "oauth_sessions", "confirmation_required",
                    "INTEGER NOT NULL DEFAULT 0 CHECK(confirmation_required IN (0, 1))",
                )
                for column, definition in (
                    ("confirmation_hash", "TEXT"), ("held_key_id", "TEXT"),
                    ("held_nonce", "BLOB"), ("held_ciphertext", "BLOB"),
                ):
                    self._add_column_if_missing(connection, "oauth_sessions", column, definition)
                # The one sign-in, which asked for every permission.
                self._add_column_if_missing(
                    connection, "oauth_sessions", "full_access",
                    "INTEGER NOT NULL DEFAULT 0 CHECK(full_access IN (0, 1))",
                )
                connection.execute(
                    """
                    CREATE TABLE IF NOT EXISTS connections(
                        installation_id TEXT PRIMARY KEY,
                        key_id TEXT NOT NULL,
                        nonce BLOB NOT NULL,
                        ciphertext BLOB NOT NULL,
                        token_revision INTEGER NOT NULL,
                        connected_at REAL NOT NULL,
                        last_used_at REAL NOT NULL,
                        state TEXT NOT NULL CHECK(state IN ('active', 'pending_revocation')),
                        refresh_lease_id TEXT,
                        refresh_lease_expires_at REAL,
                        updated_at REAL NOT NULL
                    )
                    """
                )
                connection.execute(
                    "CREATE INDEX IF NOT EXISTS connections_maintenance ON connections(state, last_used_at)"
                )
                if int(version[0]) == 1:
                    connection.execute(
                        "ALTER TABLE connections ADD COLUMN revocation_started_at REAL"
                    )
                    connection.execute(
                        "UPDATE strava_schema SET schema_version = ? WHERE singleton = 1",
                        (STRAVA_STORAGE_SCHEMA_VERSION,),
                    )
                columns = {
                    str(row[1])
                    for row in connection.execute("PRAGMA table_info(connections)").fetchall()
                }
                if "revocation_started_at" not in columns:
                    raise ValueError("Strava integration database schema is incomplete")
                # The upload consent of a connection owned by one installation.
                # Shared grants keep one consent per link instead.
                self._add_column_if_missing(
                    connection, "connections", "allows_activity_upload",
                    "INTEGER NOT NULL DEFAULT 0 CHECK(allows_activity_upload IN (0, 1))",
                )
                # The previous controller can still read and write the owner
                # table. It must never interpret another athlete's link as the owner's.
                for table in _LINK_TABLES:
                    connection.execute(
                        f"""
                        CREATE TABLE IF NOT EXISTS {table}(
                            deployment_channel TEXT NOT NULL
                                CHECK(deployment_channel IN ('development', 'production')),
                            installation_id TEXT NOT NULL,
                            grant_id TEXT NOT NULL REFERENCES connections(installation_id)
                                ON DELETE CASCADE,
                            last_used_at REAL NOT NULL,
                            allows_private_routes INTEGER NOT NULL CHECK(allows_private_routes IN (0, 1)),
                            PRIMARY KEY(deployment_channel, installation_id)
                        )
                        """
                    )
                    connection.execute(
                        f"CREATE INDEX IF NOT EXISTS {table}_grant ON {table}(grant_id)"
                    )
                    self._add_column_if_missing(
                        connection, table, "allows_activity_upload",
                        "INTEGER NOT NULL DEFAULT 0 CHECK(allows_activity_upload IN (0, 1))",
                    )
                    # Set only by a sign-in that the phone's own app confirmed.
                    # The previous controller leaves the default when it writes.
                    self._add_column_if_missing(
                        connection, table, "sign_in_confirmed",
                        "INTEGER NOT NULL DEFAULT 0 CHECK(sign_in_confirmed IN (0, 1))",
                    )
                # Bicino's own ID of each authorization. A row the previous
                # controller wrote has none until the next start fills it in.
                self._add_column_if_missing(connection, "connections", "authorization_id", "TEXT")
                connection.execute(
                    """
                    CREATE UNIQUE INDEX IF NOT EXISTS connections_authorization
                    ON connections(authorization_id) WHERE authorization_id IS NOT NULL
                    """
                )
                for (grant_id,) in connection.execute(
                    "SELECT installation_id FROM connections WHERE authorization_id IS NULL"
                ).fetchall():
                    connection.execute(
                        "UPDATE connections SET authorization_id = ? WHERE installation_id = ?",
                        (_new_authorization_id(), grant_id),
                    )
                # What is left of an authorization once it ended: its own ID,
                # why it ended and when its data was deleted. Nothing of Strava's.
                connection.execute(
                    """
                    CREATE TABLE IF NOT EXISTS strava_ended_authorizations(
                        authorization_id TEXT PRIMARY KEY,
                        reason TEXT NOT NULL CHECK(reason IN (
                            'disconnected', 'disconnectedEverywhere', 'idle', 'revoked'
                        )),
                        ended_at REAL NOT NULL,
                        deleted_at REAL
                    )
                    """
                )
                # A phone that left an authorization other phones still use:
                # why it left (it disconnected, or was away too long) and when.
                connection.execute(
                    """
                    CREATE TABLE IF NOT EXISTS strava_link_departures(
                        deployment_channel TEXT NOT NULL,
                        installation_id TEXT NOT NULL,
                        authorization_id TEXT NOT NULL,
                        reason TEXT NOT NULL CHECK(reason IN ('disconnected', 'idle')),
                        departed_at REAL NOT NULL,
                        PRIMARY KEY (deployment_channel, installation_id, authorization_id)
                    )
                    """
                )
                _create_ride_tables(connection)
                # Where the server's reads of a send stand.
                for column, definition in (
                    ("request_id", "TEXT"),
                    ("origin_workout_id", "TEXT"),
                    # What the request said of earlier sends. None on a send
                    # from before the column.
                    ("earlier_send_started", "INTEGER CHECK (earlier_send_started IN (0, 1))"),
                    ("status_reads", "INTEGER NOT NULL DEFAULT 0"),
                    ("list_reads", "INTEGER NOT NULL DEFAULT 0"),
                    ("status_gone", "INTEGER NOT NULL DEFAULT 0 CHECK (status_gone IN (0, 1))"),
                    ("next_read_at", "REAL"),
                    ("retries", "INTEGER NOT NULL DEFAULT 0"),
                    # Strava's upload IDs go seven days after Strava gave them,
                    # each by its own clock (a resend gets its own seven days).
                    ("upload_id_given_at", "REAL"),
                ):
                    self._add_column_if_missing(connection, "strava_ride_sends", column, definition)
                connection.execute(
                    """
                    CREATE UNIQUE INDEX IF NOT EXISTS strava_send_request
                    ON strava_ride_sends(deployment_channel, installation_id, record_id, request_id)
                    WHERE request_id IS NOT NULL
                    """
                )
                # Sends from before the column: Strava gave their upload ID no
                # later than the report, so their seven days start there.
                connection.execute(
                    """
                    UPDATE strava_ride_sends
                    SET upload_id_given_at = COALESCE(reported_at, granted_at)
                    WHERE upload_id IS NOT NULL AND upload_id_given_at IS NULL
                    """
                )
                _create_settle_tables(connection)
                self._add_column_if_missing(connection, "strava_rides", "confirmed_send_id", "TEXT")
                # When the rider's open rides section last asked to look again.
                for column in ("look_requested_at", "looked_at"):
                    self._add_column_if_missing(connection, "strava_rides", column, "REAL")
                connection.execute(
                    """
                    CREATE TABLE IF NOT EXISTS strava_events (
                        event_id INTEGER PRIMARY KEY,
                        authorization_id TEXT NOT NULL,
                        kind TEXT NOT NULL CHECK (kind IN ('create', 'delete', 'deauthorized')),
                        activity_id TEXT,
                        received_at REAL NOT NULL,
                        attempts INTEGER NOT NULL DEFAULT 0,
                        next_attempt_at REAL NOT NULL
                    )
                    """
                )
                # The same event twice is one event.
                connection.execute(
                    """
                    CREATE UNIQUE INDEX IF NOT EXISTS strava_events_once
                    ON strava_events(authorization_id, kind, COALESCE(activity_id, ''))
                    """
                )
                # What events may cost one rider: reads per day, and when a
                # revoked-access event last made the server ask Strava.
                connection.execute(
                    """
                    CREATE TABLE IF NOT EXISTS strava_event_budget (
                        authorization_id TEXT PRIMARY KEY,
                        day_end REAL NOT NULL,
                        reads INTEGER NOT NULL DEFAULT 0,
                        deauthorization_checked_at REAL
                    )
                    """
                )
                connection.execute(
                    """
                    CREATE VIEW IF NOT EXISTS strava_installation_links AS
                    SELECT deployment_channel, installation_id, grant_id FROM strava_athlete_links
                    UNION ALL
                    SELECT deployment_channel, installation_id, grant_id FROM shared_owner_links
                    """
                )
                connection.execute(
                    """
                    CREATE INDEX IF NOT EXISTS connections_revocation_expiry
                    ON connections(state, revocation_started_at)
                    """
                )
                connection.commit()
            finally:
                connection.close()

    @staticmethod
    def _add_column_if_missing(
        connection: sqlite3.Connection, table: str, column: str, definition: str,
    ) -> None:
        columns = {
            str(row[1]) for row in connection.execute(f"PRAGMA table_info({table})").fetchall()
        }
        if column not in columns:
            connection.execute(f"ALTER TABLE {table} ADD COLUMN {column} {definition}")

    def _encrypt(
        self,
        installation_id: str,
        bundle: StravaTokenBundle,
    ) -> tuple[str, bytes, bytes]:
        if self._key_ring is None:
            raise StravaIntegrationError("strava_not_connected", status_code=401)
        return self._key_ring.encrypt(installation_id, bundle)

    def _decrypt(
        self,
        *,
        installation_id: str,
        key_id: str,
        nonce: bytes,
        ciphertext: bytes,
    ) -> StravaTokenBundle:
        if self._key_ring is None:
            raise StravaIntegrationError("strava_not_connected", status_code=401)
        return self._key_ring.decrypt(installation_id, key_id, nonce, ciphertext)

    def _reencrypt(self, record: StravaConnectionRecord) -> None:
        key_id, nonce, ciphertext = self._encrypt(
            record.installation_id,
            record.bundle,
        )
        with self._transaction() as connection:
            connection.execute(
                """
                UPDATE connections
                SET key_id = ?, nonce = ?, ciphertext = ?, updated_at = ?
                WHERE installation_id = ? AND token_revision = ?
                """,
                (
                    key_id,
                    nonce,
                    ciphertext,
                    self._clock(),
                    record.installation_id,
                    record.token_revision,
                ),
            )

    def _connect(self) -> sqlite3.Connection:
        connection = sqlite3.connect(self.path, timeout=5)
        connection.execute("PRAGMA busy_timeout=5000")
        connection.execute("PRAGMA foreign_keys=ON")
        return connection

    @contextmanager
    def serialize_provider_mutations(self, *, maintenance: bool = False) -> Iterator[None]:
        # The API and maintenance use the same volume. OAuth does not know
        # the provider athlete until exchange, so serialize it with grant mutations.
        # Only the dedicated maintenance process may wait for the lock indefinitely.
        with self.path.with_suffix(".oauth.lock").open("a") as lock:
            if maintenance:
                fcntl.flock(lock, fcntl.LOCK_EX)
            else:
                deadline = time.monotonic() + _PROVIDER_LOCK_WAIT_SECONDS
                while True:
                    try:
                        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        break
                    except BlockingIOError:
                        if time.monotonic() >= deadline:
                            raise StravaIntegrationError(
                                "strava_temporarily_unavailable", status_code=503, retry_after_seconds=1,
                            ) from None
                        time.sleep(0.025)
            yield

    @contextmanager
    def _transaction(self) -> Iterator[sqlite3.Connection]:
        connection = self._connect()
        try:
            with connection:
                yield connection
        finally:
            connection.close()


class StravaIntegrationService:
    def __init__(
        self,
        *,
        config: StravaIntegrationConfig,
        store: StravaIntegrationStore,
        client: StravaClient | None,
        clock: Callable[[], float] = time.time,
        development_owner: tuple[str, str] | None = None,
        development_open: bool = False,
    ):
        self.config = config
        self.store = store
        self.client = client
        self._clock = clock
        self._development_owner = development_owner
        self._development_open = development_open
        self._refresh_locks_guard = threading.Lock()
        self._refresh_locks: dict[str, threading.Lock] = {}

    @classmethod
    def from_environment(
        cls,
        *,
        data_root: Path,
        deployment_channel: str,
        transport: StravaTransport | None = None,
        clock: Callable[[], float] = time.time,
        development_owner: tuple[str, str] | None = None,
        development_open: bool = False,
    ) -> StravaIntegrationService:
        config = StravaIntegrationConfig.from_environment(deployment_channel)
        store = StravaIntegrationStore(
            data_root / "strava-integrations.sqlite3",
            key_ring=config.key_ring,
            clock=clock,
        )
        client: StravaClient | None = None
        if config.is_fully_configured:
            assert config.client_id is not None
            assert config.client_secret is not None
            assert config.redirect_uri is not None
            client = StravaClient(
                client_id=config.client_id,
                client_secret=config.client_secret,
                redirect_uri=config.redirect_uri,
                transport=transport,
            )
        store.prune_oauth_sessions()
        if (development_owner is not None or development_open) and (
            deployment_channel != "production" or not config.enabled
        ):
            raise ValueError("Strava development bridge requires the enabled production registration")
        if development_owner is not None:
            known_grant = store.connection(_SHARED_OWNER_GRANT, include_pending=True)
            if known_grant is not None and known_grant.bundle.athlete_id != development_owner[1]:
                raise ValueError("Strava development bridge cannot replace the shared athlete")
        return cls(
            config=config,
            store=store,
            client=client,
            clock=clock,
            development_owner=development_owner,
            development_open=development_open,
        )

    def capability(self) -> dict[str, object]:
        return {
            "enabled": self.config.enabled,
            "providerID": "strava.route",
            "maximumCacheSeconds": STRAVA_ROUTE_CACHE_SECONDS,
        }

    def _activity_upload_permitted(self, development: bool) -> bool:
        """Whether this caller may ask for, or use, the upload permission."""
        if not self.config.enabled:
            return False
        mode = self.config.activity_upload_mode
        return mode == "on" or (
            mode == "development"
            and (development or self.config.deployment_channel == "development")
        )

    def _sign_in_confirmation_required(self, development: bool) -> bool:
        """Whether every sign-in of this caller waits for its app to confirm it.

        Strava's redirect ends in whichever browser opened the sign-in link.
        Until the app that started a sign-in confirms it, a link opened by
        another rider must give that app nothing and change nothing for them.
        Released apps cannot confirm, so production keeps applying their
        sign-ins at the callback until the switch is ``on``.
        """
        mode = self.config.sign_in_confirmation_mode
        return mode == "on" or (
            mode == "development"
            and (development or self.config.deployment_channel == "development")
        )

    def start_oauth(
        self,
        installation_id: str,
        *,
        development: bool = False,
        purpose: str | None = None,
    ) -> StravaOAuthStart:
        """Begin a Strava sign-in.

        ``purpose`` is None for apps released before ride upload. Those apps
        accept an authorization URL only with exactly the two route scopes, so
        nothing more is ever requested for them. They cannot confirm a sign-in
        either, so a caller whose sign-ins must be confirmed has to name one.
        """
        client = self._require_enabled()
        _validate_installation_id(installation_id)
        if purpose is not None and purpose not in STRAVA_OAUTH_PURPOSES:
            raise StravaIntegrationError("strava_oauth_session_invalid", status_code=409)
        channel = self._caller_channel(installation_id, development)
        must_confirm = self._sign_in_confirmation_required(development)
        if must_confirm and purpose is None:
            # Refused before anyone is sent to Strava's page for nothing.
            raise StravaIntegrationError("strava_app_update_required", status_code=403)
        upload_permitted = self._activity_upload_permitted(development)
        if purpose == "rideUpload" and not upload_permitted:
            raise StravaIntegrationError("strava_activity_upload_unavailable", status_code=404)
        full_access = purpose == "connect"
        grant_uploads, installation_uploads = (
            self._current_activity_upload(installation_id, development)
            if purpose is not None and not full_access
            and self.config.activity_upload_mode != "off"
            else (False, False)
        )
        # The installation consents when it asks now, or keeps a consent it has.
        # The one sign-in records no per-link consent: upload is a switch in the
        # app, and the send grants that replace the upload token go to any phone
        # whose own sign-in was confirmed. Until then it gets no upload token.
        activity_upload = upload_permitted and (purpose == "rideUpload" or installation_uploads)
        # Strava keeps one authorization per athlete, shared by every
        # installation of that athlete. A route-only reconnect here must not take
        # another installation's uploads away, so the scope stays requested once
        # the grant has it, even for a caller that may not upload itself.
        request_upload_scope = activity_upload or grant_uploads
        return_scheme = "bikecomputer-dev" if development else self.config.return_scheme
        now = self._clock()
        session_id = f"oauth_{secrets.token_urlsafe(32)}"
        state = secrets.token_urlsafe(48)
        expires_at = now + STRAVA_OAUTH_SESSION_SECONDS
        self.store.create_oauth_session(
            session_id=session_id,
            state=state,
            installation_id=installation_id,
            deployment_channel=channel,
            created_at=now,
            expires_at=expires_at,
            activity_upload=activity_upload,
            # A consent to upload is only ever recorded through a confirmation,
            # and the one sign-in is always held.
            confirmation_required=must_confirm or activity_upload or full_access,
            full_access=full_access,
        )
        # Only a "connect" sign-in asks for the activity reads. Apps from
        # before the one sign-in accept only their own scope lists, so any
        # other sign-in is served as before and can still narrow the shared
        # grant (plan, decision 14 and test T8) until an app that accepts the
        # full list is the only one in use.
        urls = client.authorization_urls(
            state, activity_upload=request_upload_scope, full_access=full_access,
        )
        return StravaOAuthStart(
            session_id=session_id,
            app_authorization_url=urls.app_url,
            web_authorization_url=urls.web_url,
            callback_scheme=return_scheme,
            expires_at=_iso_timestamp(expires_at),
        )

    def complete_oauth(
        self,
        *,
        state: str,
        code: str | None,
        scope: str | None,
        denied: bool,
    ) -> StravaOAuthCallbackResult:
        try:
            session = self.store.consume_oauth_session(state)
        except StravaIntegrationError:
            return StravaOAuthCallbackResult(session_id=None, result="invalid")
        development = (
            self.config.deployment_channel == "production"
            and session.deployment_channel == "development"
        )
        try:
            channel = self._caller_channel(session.installation_id, development)
        except StravaIntegrationError:
            channel = None
        if channel != session.deployment_channel:
            self.store.mark_oauth_result(session.session_id, "invalid")
            return StravaOAuthCallbackResult(session.session_id, "invalid")
        return_scheme = "bikecomputer-dev" if development else self.config.return_scheme
        if denied:
            self.store.mark_oauth_result(session.session_id, "denied")
            return StravaOAuthCallbackResult(session.session_id, "denied", return_scheme)
        if session.confirmation_required or self._sign_in_confirmation_required(development):
            return self._hold_sign_in(session, code, scope, return_scheme)
        # An app that cannot confirm, where the switch still allows it: the
        # sign-in is applied here, and it never turns uploads on.
        result = "failed"
        try:
            if code is None or scope is None:
                raise StravaIntegrationError(
                    "strava_oauth_session_invalid", status_code=409
                )
            scopes = _normalize_scopes(scope)
            with self.store.serialize_provider_mutations():
                self._exchange_oauth(session, code, scopes, development)
            result = "connected"
        except Exception:
            result = "failed"
        self.store.mark_oauth_result(session.session_id, result)
        return StravaOAuthCallbackResult(session.session_id, result, return_scheme)

    def _hold_sign_in(
        self,
        session: StravaOAuthSession,
        code: str | None,
        scope: str | None,
        return_scheme: str,
    ) -> StravaOAuthCallbackResult:
        """Keep an approved sign-in until the app that started it confirms it.

        Strava's redirect ends in whichever browser opened the sign-in link,
        which need not be on the phone that started it. So the code is not
        exchanged here: no athlete is linked, no grant or consent changes and
        Strava is not asked for tokens. Only this browser's return to the app
        carries the confirmation that finishes the sign-in.
        """
        try:
            if code is None or scope is None or not 1 <= len(code) <= 512:
                raise StravaIntegrationError("strava_oauth_session_invalid", status_code=409)
            scopes = ",".join(_normalize_scopes(scope))
            confirmation = secrets.token_urlsafe(32)
            self.store.hold_sign_in(
                session, code=code, scopes=scopes, confirmation=confirmation,
            )
        except Exception:
            self.store.mark_oauth_result(session.session_id, "failed")
            return StravaOAuthCallbackResult(session.session_id, "failed", return_scheme)
        return StravaOAuthCallbackResult(
            session.session_id, "connected", return_scheme, confirmation,
        )

    def _exchange_oauth(
        self,
        session: StravaOAuthSession,
        code: str,
        scopes: tuple[str, ...],
        development: bool,
    ) -> str | None:
        """Store the sign-in. Returns the grant to record the upload consent for, if any."""
        client = self._require_enabled()
        owner_athlete = self._development_owner[1] if self._development_owner else None
        development_grant = (
            self.store.connection(_SHARED_OWNER_GRANT, include_pending=True)
            if development and not self._development_open else None
        )
        if development_grant is not None and (
            development_grant.state != "active"
            or development_grant.bundle.athlete_id != owner_athlete
            or not (
                set(development_grant.bundle.granted_scopes) - {STRAVA_ACTIVITY_UPLOAD_SCOPE}
            ).issubset(scopes)
        ):
            # A shared grant must not be replaced during revocation or silently
            # lose route permissions because a second client requested fewer
            # scopes. The upload scope is the exception: an app released before
            # ride upload can only ask for the route scopes and must still be
            # able to sign in. Losing it ends every upload consent on the grant.
            raise StravaIntegrationError("strava_oauth_session_invalid", status_code=409)
        token = client.exchange_code(code)
        if token.athlete_id is None or (
            development and not self._development_open and token.athlete_id != owner_athlete
        ):
            raise StravaIntegrationError("strava_oauth_session_invalid", status_code=403)
        upload_consent = session.activity_upload and self._activity_upload_permitted(development)
        grant_id = self.store.athlete_grant_id(token.athlete_id)
        if grant_id is None and token.athlete_id == owner_athlete:
            if self.store.connection_exists(_SHARED_OWNER_GRANT):
                raise StravaIntegrationError("strava_oauth_session_invalid", status_code=409)
            grant_id = _SHARED_OWNER_GRANT
        # The one sign-in always uses the athlete's shared authorization, so
        # that every phone of the rider stands under the same one.
        shared = grant_id is not None or self._development_open or session.full_access
        if not shared and not upload_consent:
            # Nobody else uses a connection owned by one installation, so it
            # records only what that installation asked for.
            scopes = tuple(scope for scope in scopes if scope != STRAVA_ACTIVITY_UPLOAD_SCOPE)
        bundle = StravaTokenBundle(
            athlete_id=token.athlete_id,
            granted_scopes=scopes,
            access_token=token.access_token,
            refresh_token=token.refresh_token,
            expires_at=token.expires_at,
        )
        if shared:
            previous = None
            if grant_id is None:
                grant_id = _ATHLETE_GRANT_PREFIX + secrets.token_hex(16)
            else:
                previous = self.store.connection(grant_id, include_pending=True)
            self.store.put_connection(
                grant_id,
                bundle,
                connected_at=self._clock(),
                link=(session.deployment_channel, session.installation_id),
                migrate_production_links=self._development_open,
                # Only a held sign-in reaches here after its app confirmed it.
                confirmed=session.confirmation_required,
                # A consent is only good while the grant keeps the scope. The
                # controller before ride upload drops the scope without ending
                # the consents, so a grant that regains it starts with none.
                end_upload_consents=(
                    previous is None
                    or STRAVA_ACTIVITY_UPLOAD_SCOPE not in previous.bundle.granted_scopes
                ),
            )
        else:
            grant_id = session.installation_id
            self.store.put_connection(
                session.installation_id,
                bundle,
                connected_at=self._clock(),
                previous_link=(session.deployment_channel, session.installation_id),
            )
        if upload_consent and STRAVA_ACTIVITY_UPLOAD_SCOPE in scopes:
            return grant_id
        return None

    def _caller_channel(self, installation_id: str, development: bool) -> str:
        if not development:
            return self.config.deployment_channel
        if not self._development_open and (
            self._development_owner is None or installation_id != self._development_owner[0]
        ):
            raise StravaIntegrationError("strava_route_unavailable", status_code=404)
        return "development"

    def _connection_access(
        self, installation_id: str, development: bool,
    ) -> tuple[str | None, bool]:
        access = self._installation_access(installation_id, development)
        return access.connection_id, access.allows_private

    def _installation_access(
        self, installation_id: str, development: bool,
    ) -> StravaConnectionAccess:
        _validate_installation_id(installation_id)
        channel = self._caller_channel(installation_id, development)
        link = self.store.use_connection_link_access(channel, installation_id)
        if link is not None:
            grant_id, allows_private, allows_upload, confirmed = link
            return StravaConnectionAccess(
                grant_id, allows_private, allows_upload, sign_in_confirmed=confirmed,
            )
        if development:
            return StravaConnectionAccess(None, True, False)
        # A connection owned by this installation alone. Its upload consent
        # is read with its tokens, in ``_may_upload``.
        return StravaConnectionAccess(installation_id, True, False, owned=True)

    @staticmethod
    def _may_upload(access: StravaConnectionAccess, record: StravaConnectionRecord) -> bool:
        """Whether this installation may be handed the access token in ``record``."""
        scopes = record.bundle.granted_scopes
        # A connection owned by one installation is rewritten in place by its
        # next sign-in, which may be another athlete's. Taking the consent from
        # the row that holds the tokens means an earlier consent can never be
        # paired with a later sign-in's tokens.
        consented = record.allows_activity_upload if access.owned else access.allows_activity_upload
        return (
            consented
            and STRAVA_ACTIVITY_UPLOAD_SCOPE in scopes
            # The token carries every scope of the grant. An installation that
            # was not given private routes must not gain them through it.
            and ("read_all" not in scopes or access.allows_private)
        )

    def _current_activity_upload(
        self, installation_id: str, development: bool,
    ) -> tuple[bool, bool]:
        """Whether the grant can upload, and whether this installation may."""
        try:
            access = self._installation_access(installation_id, development)
            connection_id = access.connection_id
            if connection_id is None and development and not self._development_open:
                # Not linked yet, but it will join the shared development grant.
                connection_id = _SHARED_OWNER_GRANT
                access = StravaConnectionAccess(connection_id, False, False)
            record = self.store.connection(connection_id) if connection_id is not None else None
        except StravaIntegrationError:
            return False, False
        if record is None or STRAVA_ACTIVITY_UPLOAD_SCOPE not in record.bundle.granted_scopes:
            return False, False
        if access.owned:
            return True, record.allows_activity_upload
        return True, access.allows_activity_upload

    def connection_status(
        self,
        installation_id: str,
        *,
        development: bool = False,
        authorization_id: str | None = None,
    ) -> dict[str, object]:
        """The phone's Strava connection.

        ``authorization_id`` is the authorization the phone last knew. When it
        is not the one the phone stands under now, the answer says what became
        of it, as far as the server still knows: why it ended, and whether the
        server has deleted what it held for it.
        """
        access = self._installation_access(installation_id, development)
        connection_id, allows_private = access.connection_id, access.allows_private
        if not self.config.enabled or self.config.key_ring is None:
            return {
                "enabled": self.config.enabled,
                "connected": False,
                "grantedScopes": [],
                "canReadPrivateRoutes": False,
                "activityUploadAvailable": False,
                "canUploadActivities": False,
            }
        upload_available = self._activity_upload_permitted(development)
        record = self.store.connection(connection_id) if connection_id is not None else None
        if record is None:
            status: dict[str, object] = {
                "enabled": True,
                "connected": False,
                "grantedScopes": [],
                "canReadPrivateRoutes": False,
                "activityUploadAvailable": upload_available,
                "canUploadActivities": False,
            }
            ended = self._ending_for(
                authorization_id, current=None,
                caller=(self._caller_channel(installation_id, development), installation_id),
            )
            if ended is not None:
                status["ended"] = ended
            return status
        self.store.touch_connection(record.installation_id, now=self._clock())
        scopes = [
            scope for scope in record.bundle.granted_scopes
            if scope in _STATUS_SCOPES and (scope != "read_all" or allows_private)
        ]
        status = {
            "enabled": True,
            "connected": True,
            "grantedScopes": scopes,
            "canReadPrivateRoutes": "read_all" in scopes,
            "activityUploadAvailable": upload_available,
            "canUploadActivities": (
                upload_available and self._may_upload(access, record)
            ),
            "connectedAt": _iso_timestamp(record.connected_at),
        }
        if record.authorization_id is not None:
            # Reported in a field of its own: released apps reject a
            # ``grantedScopes`` list that names any other permission.
            status["authorization"] = {
                "id": record.authorization_id,
                "grantedScopes": [
                    scope for scope in record.bundle.granted_scopes
                    if scope != "read_all" or allows_private
                ],
                "signInConfirmed": access.sign_in_confirmed and not access.owned,
                "otherPhones": (
                    0 if access.owned else self.store.other_link_count(
                        record.installation_id,
                        self._caller_channel(installation_id, development),
                        installation_id,
                    )
                ),
            }
        ended = self._ending_for(
            authorization_id, current=record.authorization_id,
            caller=(self._caller_channel(installation_id, development), installation_id),
        )
        if ended is not None:
            status["ended"] = ended
        return status

    def _ending_for(
        self, authorization_id: str | None, *, current: str | None,
        caller: tuple[str, str],
    ) -> dict[str, object] | None:
        """What the server knows of an authorization the phone no longer has."""
        if authorization_id is None or authorization_id == current:
            return None
        ending = self.store.ending(authorization_id)
        if ending is not None:
            return {
                "authorizationId": authorization_id,
                "reason": ending.reason,
                "endedAt": _iso_timestamp(ending.ended_at),
                "deletedAt": (
                    None if ending.deleted_at is None else _iso_timestamp(ending.deleted_at)
                ),
            }
        if current is None and self.store.active_grant_for_authorization(authorization_id) is not None:
            # The authorization lives on for the rider's other phones, and this
            # phone, connected to nothing, is no longer among them: it
            # disconnected, or was away too long. (A phone that signed in as
            # someone else knows why.)
            departure = self.store.departure(caller[0], caller[1], authorization_id)
            if departure is None:
                return None
            reason, departed_at = departure
            return {
                "authorizationId": authorization_id,
                "reason": reason,
                "endedAt": _iso_timestamp(departed_at),
                "deletedAt": None,
            }
        return None

    def confirm_sign_in(
        self,
        installation_id: str,
        *,
        session_id: str,
        confirmation: str,
        development: bool = False,
    ) -> dict[str, object]:
        """Finish a held sign-in for the installation that started it.

        The confirmation proves that the browser which approved the sign-in on
        Strava's page returned to this installation's app. Only now is the
        code exchanged and the sign-in applied, with the upload consent it
        asked for, if Strava granted it and uploads are offered to this caller.
        """
        self._require_enabled()
        _validate_installation_id(installation_id)
        channel = self._caller_channel(installation_id, development)
        with self.store.serialize_provider_mutations():
            held = self.store.redeem_held_sign_in(
                session_id=session_id,
                installation_id=installation_id,
                deployment_channel=channel,
                confirmation=confirmation,
            )
            if held is None:
                raise StravaIntegrationError("strava_oauth_session_invalid", status_code=409)
            try:
                upload_grant = self._exchange_oauth(
                    held.session, held.code, _normalize_scopes(held.scopes), development,
                )
                if upload_grant is not None:
                    self.store.allow_activity_upload(channel, installation_id, upload_grant)
            except StravaClientError as exc:
                self.store.mark_oauth_result(session_id, "failed")
                if exc.code in {"strava_rate_limited", "strava_temporarily_unavailable"}:
                    raise StravaIntegrationError(
                        exc.code, status_code=exc.status_code,
                        retry_after_seconds=exc.retry_after_seconds,
                    ) from exc
                raise StravaIntegrationError(
                    "strava_oauth_session_invalid", status_code=409,
                ) from exc
            except Exception:
                self.store.mark_oauth_result(session_id, "failed")
                raise
            self.store.mark_oauth_result(session_id, "connected")
        return self.connection_status(installation_id, development=development)

    def activity_upload_token(
        self, installation_id: str, *, development: bool = False,
    ) -> StravaActivityUploadToken:
        """A short-lived Strava token so the app can upload a ride itself.

        The ride never reaches this service. The refresh token and the client
        secret stay here; only an installation that consented to uploads gets
        the access token, which Strava expires within six hours.
        """
        self._require_enabled()
        if not self._activity_upload_permitted(development):
            raise StravaIntegrationError("strava_activity_upload_unavailable", status_code=404)
        access = self._installation_access(installation_id, development)
        if access.connection_id is None:
            raise StravaIntegrationError("strava_not_connected", status_code=401)
        stored = self.store.connection(access.connection_id)
        if stored is None:
            raise StravaIntegrationError("strava_not_connected", status_code=401)
        if not self._may_upload(access, stored):
            raise StravaIntegrationError("strava_activity_scope_required", status_code=403)
        record = self._usable_connection(
            access.connection_id, refresh_margin_seconds=STRAVA_UPLOAD_TOKEN_MINIMUM_SECONDS,
        )
        # Checked again on the tokens about to be returned: a sign-in may have
        # replaced them while this call waited for a refresh.
        if not self._may_upload(access, record):
            raise StravaIntegrationError("strava_activity_scope_required", status_code=403)
        self.store.touch_connection(record.installation_id, now=self._clock())
        return StravaActivityUploadToken(
            access_token=record.bundle.access_token,
            expires_at=_iso_timestamp(record.bundle.expires_at),
        )

    def disconnect(
        self, installation_id: str, *, development: bool = False,
    ) -> dict[str, object]:
        with self.store.serialize_provider_mutations():
            return self._disconnect(installation_id, development)

    def disconnect_bound(
        self, installation_id: str, authorization_id: str, *, development: bool = False,
    ) -> dict[str, object]:
        # Serialize comparison with unlink, including when the first reply was lost.
        with self.store.serialize_provider_mutations():
            grant, _ = self._connection_access(installation_id, development)
            current_authorization_id = (
                self.store.connection_authorization_id(grant, include_pending=True)
                if grant
                else None
            )
            if current_authorization_id is not None and current_authorization_id == authorization_id:
                return self._disconnect(installation_id, development)

            channel = self._caller_channel(installation_id, development)
            ending = self.store.ending(authorization_id)
            prior = self.store.active_grant_for_authorization(authorization_id)
            has_current = grant is not None and self.store.connection_exists(grant)
            outcome: dict[str, object] = {
                "authorizationId": authorization_id,
                "disconnected": True,  # Only the requested authorization.
                "connectionChanged": has_current,
                "revocationPending": ending is not None and ending.deleted_at is None,
                "serverDeleted": ending is not None and ending.deleted_at is not None,
            }
            if prior and self.store.departure(channel, installation_id, authorization_id):
                outcome["otherPhones"] = self.store.other_link_count(
                    prior, channel, installation_id,
                )
            return outcome

    def _disconnect(self, installation_id: str, development: bool) -> dict[str, object]:
        """Disconnect this phone.

        While other phones of the rider use the authorization, the server keeps
        it for them and says how many there are. The last phone's disconnect
        asks Strava to withdraw Bicino's access and deletes what the server
        holds; ``serverDeleted`` is true only once that deletion is done.
        """
        connection_id, _ = self._connection_access(installation_id, development)
        if connection_id is not None and connection_id != installation_id:
            channel = self._caller_channel(installation_id, development)
            authorization_id = self.store.connection_authorization_id(
                connection_id, include_pending=True,
            )
            last = self.store.unlink_connection(channel, installation_id)
            if not last:
                return {
                    "disconnected": True,
                    "revocationPending": False,
                    "authorizationId": authorization_id,
                    "otherPhones": self.store.other_link_count(
                        connection_id, channel, installation_id,
                    ),
                    "serverDeleted": False,
                }
            deleted = self._revoke_and_delete(connection_id)
            return {
                "disconnected": True,
                "revocationPending": not deleted,
                "authorizationId": authorization_id,
                "otherPhones": 0,
                "serverDeleted": deleted,
            }
        if connection_id is None or not self.store.connection_exists(installation_id):
            # Nothing is held for this phone. What became of an authorization
            # it knew is answered by the connection status.
            return {"disconnected": True, "revocationPending": False}
        authorization_id = self.store.connection_authorization_id(
            installation_id, include_pending=True,
        )
        self.store.mark_pending_revocation(installation_id)
        deleted = self._revoke_and_delete(installation_id)
        return {
            "disconnected": True,
            "revocationPending": not deleted,
            "authorizationId": authorization_id,
            "otherPhones": 0,
            "serverDeleted": deleted,
        }

    def disconnect_everywhere(
        self, installation_id: str, *, development: bool = False,
    ) -> dict[str, object]:
        """End the rider's authorization for every phone and delete it.

        Only a phone whose own sign-in was confirmed may do this: a phone linked
        by a sign-in link that someone else approved must not be able to end
        that rider's connection on their phones.
        """
        self._require_enabled()
        with self.store.serialize_provider_mutations():
            access = self._installation_access(installation_id, development)
            if access.connection_id is None or access.owned:
                if access.owned and self.store.connection_exists(installation_id):
                    raise StravaIntegrationError("strava_sign_in_unconfirmed", status_code=403)
                raise StravaIntegrationError("strava_not_connected", status_code=401)
            if not access.sign_in_confirmed:
                raise StravaIntegrationError("strava_sign_in_unconfirmed", status_code=403)
            authorization_id = self.store.remove_all_links(
                access.connection_id, reason="disconnectedEverywhere",
            )
            if authorization_id is None:
                raise StravaIntegrationError("strava_not_connected", status_code=401)
            deleted = self._revoke_and_delete(access.connection_id)
        return {
            "disconnected": True,
            "revocationPending": not deleted,
            "authorizationId": authorization_id,
            "otherPhones": 0,
            "serverDeleted": deleted,
        }

    def _readable_connection(self, grant_id: str) -> StravaConnectionRecord | None:
        try:
            return self.store.connection(grant_id, include_pending=True)
        except StravaIntegrationError:
            return None

    def _revoke_and_delete(self, grant_id: str) -> bool:
        """Ask Strava to withdraw Bicino's access, then delete the authorization.

        Returns whether it is deleted now. While Strava cannot be reached, the
        authorization stays queued for revocation and maintenance finishes it.
        """
        if self.client is None or self.config.key_ring is None:
            self.store.delete_connection(grant_id)
            return True
        record = self._readable_connection(grant_id)
        if record is None:
            # A missing/retired key or corrupted ciphertext must not keep the
            # data: revocation is impossible without a readable token.
            self.store.delete_connection(grant_id)
            return True
        try:
            self.client.revoke(record.bundle.refresh_token)
        except StravaClientError as exc:
            if exc.code in {"strava_temporarily_unavailable", "strava_rate_limited"}:
                return False
        self.store.delete_connection(grant_id)
        return True

    def athlete_profile(
        self, installation_id: str, authorization_id: str, *, development: bool = False,
    ) -> dict[str, object]:
        """Resolve the current rider on demand without storing profile data."""
        client = self._require_enabled()
        access = self._installation_access(installation_id, development)
        if access.connection_id is None or access.owned or not access.sign_in_confirmed:
            raise StravaIntegrationError("strava_sign_in_unconfirmed", status_code=403)
        record = self._usable_connection(access.connection_id)
        if record.authorization_id != authorization_id:
            raise StravaIntegrationError("strava_not_connected", status_code=409)
        try:
            name = client.athlete_display_name(record.bundle.athlete_id, record.bundle.access_token)
        except StravaClientError as exc:
            # A failed label lookup must never tear down a shared grant.
            raise StravaIntegrationError(
                "strava_temporarily_unavailable", status_code=503,
                retry_after_seconds=exc.retry_after_seconds,
            ) from exc
        current = self._installation_access(installation_id, development)
        latest = self.store.connection(access.connection_id)
        if current != access or latest is None or latest.authorization_id != authorization_id:
            raise StravaIntegrationError("strava_not_connected", status_code=409)
        return {"authorizationId": authorization_id, "displayName": name}

    def athlete_routes(
        self,
        installation_id: str,
        *,
        page: int,
        development: bool = False,
    ) -> StravaAthleteRoutePage:
        client = self._require_enabled()
        connection_id, allows_private = self._connection_access(installation_id, development)
        record = self._usable_connection(connection_id)
        if not allows_private or "read_all" not in record.bundle.granted_scopes:
            raise StravaIntegrationError(
                "strava_scope_required",
                status_code=403,
            )
        try:
            result = client.athlete_routes(
                record.bundle.athlete_id,
                record.bundle.access_token,
                page=page,
            )
        except StravaClientError as exc:
            raise self._map_client_error(exc, record) from exc
        self.store.touch_connection(record.installation_id, now=self._clock())
        return result

    def fetch_route(
        self, installation_id: str, route_id: str, *, development: bool = False,
    ) -> StravaRouteDownload:
        client = self._require_enabled()
        route_id = validate_strava_route_id(route_id)
        connection_id, allows_private = self._connection_access(installation_id, development)
        record = self._usable_connection(connection_id)
        metadata = self._route_metadata(client, record, route_id, allows_private=allows_private)
        self._validate_cycling_route(metadata)
        try:
            gpx = client.export_gpx(route_id, record.bundle.access_token)
        except StravaClientError as exc:
            raise self._map_client_error(exc, record) from exc
        fetched_at = self._clock()
        self.store.touch_connection(record.installation_id, now=fetched_at)
        return StravaRouteDownload(
            route_id=route_id,
            gpx=gpx,
            fetched_at=_iso_timestamp(fetched_at),
            delete_after=_iso_timestamp(fetched_at + STRAVA_ROUTE_CACHE_SECONDS),
        )

    def validate_route(
        self,
        installation_id: str,
        route_id: str,
        *,
        development: bool = False,
    ) -> StravaRouteValidation:
        client = self._require_enabled()
        route_id = validate_strava_route_id(route_id)
        connection_id, allows_private = self._connection_access(installation_id, development)
        record = self._usable_connection(connection_id)
        metadata = self._route_metadata(client, record, route_id, allows_private=allows_private)
        self._validate_cycling_route(metadata)
        checked_at = self._clock()
        self.store.touch_connection(record.installation_id, now=checked_at)
        return StravaRouteValidation(
            route_id=route_id,
            checked_at=_iso_timestamp(checked_at),
        )

    def maintenance(self, *, maximum_revocations: int = 100) -> dict[str, int]:
        if not 1 <= maximum_revocations <= 1_000:
            raise ValueError("Strava maintenance batch is invalid")
        removed_sessions = self.store.prune_oauth_sessions()
        now = self._clock()
        self.store.prune_endings(cutoff=now - STRAVA_ENDED_AUTHORIZATION_RETENTION_SECONDS)
        revocation_cutoff = now - STRAVA_PENDING_REVOCATION_SECONDS
        expired_ids = self.store.expired_pending_revocation_ids(
            cutoff=revocation_cutoff
        )
        if self.client is None or self.config.key_ring is None:
            expired = self.store.delete_pending_connections(expired_ids)
            return {
                "removedOAuthSessions": removed_sessions,
                "markedIdleConnections": 0,
                "completedRevocations": 0,
                "expiredPendingRevocations": expired,
                "pendingRevocations": len(self.store.pending_revocation_ids()),
            }
        cutoff = now - self.config.connection_idle_days * 24 * 60 * 60
        with self.store.serialize_provider_mutations(maintenance=True):
            self.store.expire_connection_links(cutoff=cutoff)
            idle_ids = self.store.idle_connection_ids(cutoff=cutoff)
            for installation_id in idle_ids[:maximum_revocations]:
                # No phone has used the connection within the idle limit. Give
                # Strava one revocation attempt in this pass, but make the
                # encrypted credential eligible for deletion even if that
                # attempt cannot reach Strava.
                self.store.mark_pending_revocation(
                    installation_id,
                    started_at=cutoff,
                    reason="idle",
                )
        completed = 0
        expired = 0
        pending = self.store.pending_revocation_ids()
        for installation_id in pending[:maximum_revocations]:
            with self.store.serialize_provider_mutations(maintenance=True):
                try:
                    record = self.store.connection(installation_id, include_pending=True)
                except StravaIntegrationError:
                    self.store.delete_connection(installation_id)
                    completed += 1
                    continue
                if record is None or record.state != "pending_revocation":
                    continue
                try:
                    self.client.revoke(record.bundle.refresh_token)
                except StravaClientError as exc:
                    if exc.code in {"strava_temporarily_unavailable", "strava_rate_limited"}:
                        if installation_id in expired_ids:
                            expired += int(self.store.delete_connection(installation_id))
                        continue
                self.store.delete_connection(installation_id)
                completed += 1
        remaining_expired_ids = self.store.expired_pending_revocation_ids(
            cutoff=revocation_cutoff
        )
        expired += self.store.delete_pending_connections(remaining_expired_ids)
        return {
            "removedOAuthSessions": removed_sessions,
            "markedIdleConnections": min(len(idle_ids), maximum_revocations),
            "completedRevocations": completed,
            "expiredPendingRevocations": expired,
            "pendingRevocations": len(self.store.pending_revocation_ids()),
        }

    def _require_enabled(self) -> StravaClient:
        if not self.config.enabled or self.client is None or self.config.key_ring is None:
            raise StravaIntegrationError(
                "strava_temporarily_unavailable",
                status_code=503,
            )
        return self.client

    def _usable_connection(
        self,
        installation_id: str | None,
        *,
        refresh_margin_seconds: int = STRAVA_TOKEN_REFRESH_MARGIN_SECONDS,
    ) -> StravaConnectionRecord:
        if installation_id is None:
            raise StravaIntegrationError("strava_not_connected", status_code=401)
        record = self.store.connection(installation_id)
        if record is None:
            raise StravaIntegrationError("strava_not_connected", status_code=401)
        if record.bundle.expires_at > int(self._clock()) + refresh_margin_seconds:
            return record
        with self.store.serialize_provider_mutations():
            return self._read_or_refresh_connection(installation_id, refresh_margin_seconds)

    def _read_or_refresh_connection(
        self,
        installation_id: str,
        refresh_margin_seconds: int = STRAVA_TOKEN_REFRESH_MARGIN_SECONDS,
    ) -> StravaConnectionRecord:
        record = self.store.connection(installation_id)
        if record is None:
            raise StravaIntegrationError("strava_not_connected", status_code=401)
        if record.bundle.expires_at > int(self._clock()) + refresh_margin_seconds:
            return record
        lock = self._refresh_lock(installation_id)
        with lock:
            record = self.store.connection(installation_id)
            if record is None:
                raise StravaIntegrationError("strava_not_connected", status_code=401)
            if record.bundle.expires_at > int(self._clock()) + refresh_margin_seconds:
                return record
            lease_id = secrets.token_urlsafe(24)
            now = self._clock()
            if not self.store.claim_refresh(
                installation_id,
                expected_revision=record.token_revision,
                lease_id=lease_id,
                now=now,
            ):
                deadline = time.monotonic() + 2.0
                while time.monotonic() < deadline:
                    time.sleep(0.05)
                    refreshed = self.store.connection(installation_id)
                    if refreshed is None:
                        raise StravaIntegrationError("strava_not_connected", status_code=401)
                    if refreshed.token_revision != record.token_revision:
                        return refreshed
                raise StravaIntegrationError(
                    "strava_temporarily_unavailable",
                    status_code=503,
                )
            try:
                client = self._require_enabled()
                token = client.refresh_token(record.bundle.refresh_token)
                if token.athlete_id is not None and token.athlete_id != record.bundle.athlete_id:
                    raise StravaIntegrationError(
                        "strava_invalid_response",
                        status_code=502,
                    )
                bundle = StravaTokenBundle(
                    athlete_id=record.bundle.athlete_id,
                    granted_scopes=record.bundle.granted_scopes,
                    access_token=token.access_token,
                    refresh_token=token.refresh_token,
                    expires_at=token.expires_at,
                )
                if not self.store.complete_refresh(
                    installation_id,
                    expected_revision=record.token_revision,
                    lease_id=lease_id,
                    bundle=bundle,
                    now=self._clock(),
                ):
                    raise StravaIntegrationError(
                        "strava_temporarily_unavailable",
                        status_code=503,
                    )
            except StravaClientError as exc:
                self.store.release_refresh(installation_id, lease_id)
                raise self._map_client_error(exc, record) from exc
            except Exception:
                self.store.release_refresh(installation_id, lease_id)
                raise
            refreshed = self.store.connection(installation_id)
            if refreshed is None:
                raise StravaIntegrationError("strava_not_connected", status_code=401)
            return refreshed

    def _route_metadata(
        self,
        client: StravaClient,
        record: StravaConnectionRecord,
        route_id: str,
        *,
        allows_private: bool,
    ) -> StravaRouteMetadata:
        try:
            metadata = client.route_metadata(route_id, record.bundle.access_token)
        except StravaClientError as exc:
            raise self._map_client_error(exc, record) from exc
        if not allows_private and "read_all" in record.bundle.granted_scopes:
            # An installation cannot inherit the private-route consent of
            # another installation sharing the same provider grant.
            if metadata.is_private is not False:
                raise StravaIntegrationError("strava_route_unavailable", status_code=404)
        return metadata

    @staticmethod
    def _validate_cycling_route(metadata: StravaRouteMetadata) -> None:
        if metadata.route_type != 1:
            raise StravaIntegrationError(
                "strava_route_not_importable",
                status_code=403,
            )

    def _map_client_error(
        self,
        error: StravaClientError,
        record: StravaConnectionRecord,
    ) -> StravaIntegrationError:
        if error.code == "strava_token_rejected":
            self.store.delete_rejected_connection(record)
            return StravaIntegrationError("strava_not_connected", status_code=401)
        return StravaIntegrationError(
            error.code,
            status_code=error.status_code,
            retry_after_seconds=error.retry_after_seconds,
        )

    def _refresh_lock(self, installation_id: str) -> threading.Lock:
        with self._refresh_locks_guard:
            return self._refresh_locks.setdefault(installation_id, threading.Lock())


def _validate_installation_id(value: str) -> None:
    if STRAVA_INSTALLATION_ID_PATTERN.fullmatch(value) is None:
        raise StravaIntegrationError(
            "installation_credential_required",
            status_code=401,
        )


def _validate_session_values(
    session_id: str,
    state: str,
    installation_id: str,
) -> None:
    if (
        STRAVA_SESSION_ID_PATTERN.fullmatch(session_id) is None
        or STRAVA_STATE_PATTERN.fullmatch(state) is None
        or STRAVA_INSTALLATION_ID_PATTERN.fullmatch(installation_id) is None
    ):
        raise ValueError("Strava OAuth session values are invalid")


def _normalize_scopes(value: str) -> tuple[str, ...]:
    if not isinstance(value, str) or not 1 <= len(value) <= 256:
        raise StravaIntegrationError("strava_scope_required", status_code=403)
    scopes = frozenset(item.strip() for item in value.split(",") if item.strip())
    retained = scopes.intersection(_KNOWN_CALLBACK_SCOPES)
    if "read" not in retained:
        raise StravaIntegrationError("strava_scope_required", status_code=403)
    return tuple(sorted(retained))


def _encode_bundle(bundle: StravaTokenBundle) -> bytes:
    document = {
        "schemaVersion": 1,
        "athleteId": bundle.athlete_id,
        "grantedScopes": list(bundle.granted_scopes),
        "accessToken": bundle.access_token,
        "refreshToken": bundle.refresh_token,
        "expiresAt": bundle.expires_at,
    }
    return json.dumps(
        document,
        sort_keys=True,
        separators=(",", ":"),
    ).encode("utf-8")


def _decode_bundle(data: bytes) -> StravaTokenBundle:
    document = loads_strict_json(data, description="Strava token bundle")
    if not isinstance(document, dict) or set(document) != {
        "schemaVersion",
        "athleteId",
        "grantedScopes",
        "accessToken",
        "refreshToken",
        "expiresAt",
    }:
        raise ValueError("Strava token bundle is invalid")
    scopes = document["grantedScopes"]
    if (
        document["schemaVersion"] != 1
        or not isinstance(document["athleteId"], str)
        or not isinstance(scopes, list)
        or any(not isinstance(scope, str) for scope in scopes)
        or len(scopes) != len(set(scopes))
        or not isinstance(document["accessToken"], str)
        or not isinstance(document["refreshToken"], str)
        or isinstance(document["expiresAt"], bool)
        or not isinstance(document["expiresAt"], int)
    ):
        raise ValueError("Strava token bundle is invalid")
    normalized_scopes = tuple(sorted(set(scopes).intersection(_KNOWN_CALLBACK_SCOPES)))
    if "read" not in normalized_scopes:
        raise ValueError("Strava token bundle is invalid")
    return StravaTokenBundle(
        athlete_id=validate_strava_route_id(document["athleteId"]),
        granted_scopes=normalized_scopes,
        access_token=document["accessToken"],
        refresh_token=document["refreshToken"],
        expires_at=document["expiresAt"],
    )


def _token_aad(installation_id: str, key_id: str) -> bytes:
    return f"bicino-strava-token-v1\0{installation_id}\0{key_id}".encode("utf-8")


def _held_sign_in_aad(session_id: str, key_id: str) -> bytes:
    return f"bicino-strava-held-sign-in-v1\0{session_id}\0{key_id}".encode("utf-8")


def _create_settle_tables(connection: sqlite3.Connection) -> None:
    """What the settle job knows of Strava's limits.

    ``strava_usage`` keeps the last limit and usage numbers Strava sent with an
    answer to one of the server's own calls; ``strava_read_counts`` counts the
    server's own reads per window, so the settle job keeps to its share.
    """
    connection.execute(
        """
        CREATE TABLE IF NOT EXISTS strava_usage (
            kind TEXT PRIMARY KEY CHECK (kind IN ('overall', 'read')),
            quarter_hour_limit INTEGER NOT NULL,
            day_limit INTEGER NOT NULL,
            quarter_hour_usage INTEGER NOT NULL,
            day_usage INTEGER NOT NULL,
            observed_at REAL NOT NULL
        )
        """
    )
    connection.execute(
        """
        CREATE TABLE IF NOT EXISTS strava_read_counts (
            window TEXT PRIMARY KEY,
            reads INTEGER NOT NULL,
            window_end REAL NOT NULL
        )
        """
    )
    connection.execute(
        """
        CREATE TABLE IF NOT EXISTS strava_usage_checks (
            authorization_id TEXT PRIMARY KEY,
            requested_at REAL NOT NULL
        )
        """
    )


def _create_ride_tables(connection: sqlite3.Connection) -> None:
    """The rides each authorization sent, shared by the rider's phones.

    One row per ride and at most one open send per ride, both enforced by the
    database. Nothing of the ride itself is kept: its workout IDs, its start
    and end, its state as one of Bicino's own codes, and for a while the IDs
    Strava gave it.
    """
    connection.execute(
        """
        CREATE TABLE IF NOT EXISTS strava_rides(
            ride_id TEXT PRIMARY KEY,
            authorization_id TEXT NOT NULL,
            external_id TEXT NOT NULL,
            started_at REAL NOT NULL,
            ended_at REAL NOT NULL,
            state TEXT NOT NULL CHECK(state IN (
                'pending', 'sending', 'confirming', 'onStrava', 'otherActivity',
                'deletedOnStrava', 'couldNotConfirm', 'notSent', 'waitingForPermission'
            )),
            reason TEXT,
            activity_id TEXT,
            activity_confirmed_at REAL,
            duplicate_of TEXT,
            strava_ids_given_at REAL,
            not_before REAL,
            limit_waits INTEGER NOT NULL DEFAULT 0,
            first_limited_at REAL,
            token_refusals INTEGER NOT NULL DEFAULT 0,
            permission_wait_since REAL,
            -- While a ride waits for a sign-in: the state it had before the
            -- send whose token Strava refused, so the next send keeps it.
            waiting_prior_state TEXT,
            waiting_prior_reason TEXT,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            last_send_at REAL,
            settled_at REAL,
            UNIQUE(authorization_id, external_id)
        )
        """
    )
    connection.execute(
        "CREATE INDEX IF NOT EXISTS strava_rides_times ON strava_rides(authorization_id, started_at)"
    )
    connection.execute(
        """
        CREATE TABLE IF NOT EXISTS strava_ride_workouts(
            authorization_id TEXT NOT NULL,
            workout_id TEXT NOT NULL,
            ride_id TEXT NOT NULL REFERENCES strava_rides(ride_id) ON DELETE CASCADE,
            PRIMARY KEY(authorization_id, workout_id)
        )
        """
    )
    connection.execute(
        "CREATE INDEX IF NOT EXISTS strava_ride_workouts_ride ON strava_ride_workouts(ride_id)"
    )
    connection.execute(
        """
        CREATE TABLE IF NOT EXISTS strava_ride_sends(
            send_id TEXT PRIMARY KEY,
            ride_id TEXT NOT NULL REFERENCES strava_rides(ride_id) ON DELETE CASCADE,
            attempt INTEGER NOT NULL,
            deployment_channel TEXT NOT NULL,
            installation_id TEXT NOT NULL,
            record_id TEXT NOT NULL,
            rider_asked INTEGER NOT NULL CHECK(rider_asked IN (0, 1)),
            token_revision INTEGER NOT NULL,
            prior_state TEXT NOT NULL,
            prior_reason TEXT,
            granted_at REAL NOT NULL,
            closes_at REAL NOT NULL,
            open INTEGER NOT NULL CHECK(open IN (0, 1)),
            outcome TEXT,
            reported_at REAL,
            upload_id TEXT,
            UNIQUE(ride_id, attempt)
        )
        """
    )
    # The database, not the order code runs in, refuses a second open send.
    connection.execute(
        """
        CREATE UNIQUE INDEX IF NOT EXISTS strava_ride_one_open_send
        ON strava_ride_sends(ride_id) WHERE open = 1
        """
    )
    connection.execute(
        "CREATE INDEX IF NOT EXISTS strava_ride_sends_granted ON strava_ride_sends(granted_at)"
    )
    # Sends held back because of Strava's limits: ``app`` for every rider, or
    # ``auth:<authorization ID>`` for one rider after a phone reported a 429.
    connection.execute(
        """
        CREATE TABLE IF NOT EXISTS strava_limit_holds(
            scope TEXT PRIMARY KEY,
            until REAL NOT NULL
        )
        """
    )


def _new_authorization_id() -> str:
    return "auth_" + secrets.token_urlsafe(24)


def _state_hash(state: str) -> str:
    return hashlib.sha256(state.encode("ascii")).hexdigest()


def _iso_timestamp(value: float) -> str:
    return datetime.fromtimestamp(value, tz=timezone.utc).isoformat(
        timespec="milliseconds"
    ).replace("+00:00", "Z")


def _decode_key(value: str) -> bytes:
    try:
        decoded = base64.b64decode(value, validate=True)
    except (ValueError, TypeError) as exc:
        raise ValueError("Strava token key is invalid") from exc
    if len(decoded) != 32:
        raise ValueError("Strava token key must decode to exactly 32 bytes")
    return decoded


def _previous_key_values(value: str) -> dict[str, str]:
    if not value:
        return {}
    if value.startswith("{"):
        document = loads_strict_json(
            value,
            description="Strava previous token keys",
        )
        if not isinstance(document, dict) or any(
            not isinstance(key, str) or not isinstance(item, str)
            for key, item in document.items()
        ):
            raise ValueError("Strava previous token keys are invalid")
        return dict(document)
    result: dict[str, str] = {}
    for entry in value.split(","):
        key_id, separator, encoded = entry.partition("=")
        if not separator or not key_id or not encoded or key_id in result:
            raise ValueError("Strava previous token keys are invalid")
        result[key_id] = encoded
    return result


def strava_activity_upload_mode_from_environment() -> str:
    """off, development (Bicino Dev installations only, the default) or on."""
    value = os.environ.get("MAP_PLATFORM_STRAVA_ACTIVITY_UPLOAD", "").strip().lower()
    if not value:
        return "development"
    if value not in STRAVA_ACTIVITY_UPLOAD_MODES:
        raise ValueError("MAP_PLATFORM_STRAVA_ACTIVITY_UPLOAD must be off, development or on")
    return value


def strava_sign_in_confirmation_mode_from_environment() -> str:
    """Whose sign-ins wait for their app: development (Bicino Dev, the default) or on."""
    value = os.environ.get("MAP_PLATFORM_STRAVA_SIGN_IN_CONFIRMATION", "").strip().lower()
    if not value:
        return "development"
    if value not in STRAVA_SIGN_IN_CONFIRMATION_MODES:
        raise ValueError("MAP_PLATFORM_STRAVA_SIGN_IN_CONFIRMATION must be development or on")
    return value


def _environment_flag(name: str, *, default: bool) -> bool:
    value = os.environ.get(name)
    if value is None:
        return default
    normalized = value.strip().lower()
    if normalized in {"1", "true", "yes"}:
        return True
    if normalized in {"0", "false", "no"}:
        return False
    raise ValueError(f"{name} must be a boolean")


def _bounded_integer_environment(
    name: str,
    *,
    default: int,
    minimum: int,
    maximum: int,
) -> int:
    try:
        value = int(os.environ.get(name, str(default)))
    except ValueError as exc:
        raise ValueError(f"{name} must be an integer") from exc
    if not minimum <= value <= maximum:
        raise ValueError(f"{name} is outside its allowed range")
    return value
