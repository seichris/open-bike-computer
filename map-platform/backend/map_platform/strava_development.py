"""Authenticated forwarding to the production Strava integration."""

from __future__ import annotations

import hmac
import os
import re
from dataclasses import dataclass, field
from urllib.parse import urlencode

from .strava_client import (
    MAXIMUM_STRAVA_GPX_BYTES,
    StravaClientError,
    StravaHTTPResponse,
    UrllibStravaTransport,
)
from .strava_integrations import (
    STRAVA_AUTHORIZATION_ID_PATTERN,
    STRAVA_INSTALLATION_ID_PATTERN,
    STRAVA_SESSION_ID_PATTERN,
    STRAVA_SIGN_IN_CONFIRMATION_HEADER,
    STRAVA_SIGN_IN_CONFIRMATION_PATTERN,
    StravaIntegrationError,
)

DEVELOPMENT_HEADER = "X-Bicino-Strava-Development"
PRODUCTION_ORIGIN = "https://maps.8o.vc"
ROUTE_PREFIX = "/v1/integrations/strava"
_FORWARDED_PATH = re.compile(
    ROUTE_PREFIX
    + r"/(?:oauth/start|oauth/confirm|profile|connection(?:/bound)?|authorization|activity-upload-token"
    + r"|rides/(?:send-requests|reports|states)"
    + r"|routes(?:/[1-9][0-9]{0,18}/(?:gpx|validate))?)"
)


@dataclass(frozen=True)
class StravaDevelopmentBridge:
    channel: str
    installation_id: str | None
    secret: str = field(repr=False)
    athlete_id: str | None = None
    allow_all: bool = False

    @classmethod
    def from_environment(cls, channel: str) -> StravaDevelopmentBridge | None:
        secret = os.environ.get("MAP_PLATFORM_STRAVA_DEVELOPMENT_BRIDGE_SECRET", "")
        installation = os.environ.get("MAP_PLATFORM_STRAVA_DEVELOPMENT_INSTALLATION", "")
        athlete = os.environ.get("MAP_PLATFORM_STRAVA_DEVELOPMENT_ATHLETE", "")
        access = os.environ.get("MAP_PLATFORM_STRAVA_DEVELOPMENT_ACCESS", "")
        if not (secret or installation or athlete or access):
            return None
        allow_all = access == "all"
        if (
            access not in {"", "all"}
            or re.fullmatch(r"[A-Za-z0-9_-]{43,128}", secret) is None
            or (not allow_all and STRAVA_INSTALLATION_ID_PATTERN.fullmatch(installation) is None)
            or (channel == "development" and athlete)
            or (
                not allow_all and channel == "production"
                and re.fullmatch(r"[1-9][0-9]{0,18}", athlete) is None
            )
        ):
            raise ValueError("Strava development bridge configuration is invalid")
        return cls(
            channel, None if allow_all else installation, secret,
            None if allow_all else athlete or None, allow_all,
        )

    def permits_installation(self, installation_id: str) -> bool:
        if self.allow_all:
            return STRAVA_INSTALLATION_ID_PATTERN.fullmatch(installation_id) is not None
        return installation_id == self.installation_id

    def authorizes_forward(self, installation_id: str, presented: list[str]) -> bool:
        return (
            self.channel == "production"
            and self.permits_installation(installation_id)
            and len(presented) == 1
            and presented[0].isascii()
            and hmac.compare_digest(presented[0], self.secret)
        )

    def forward(
        self,
        method: str,
        path: str,
        *,
        installation_id: str,
        page: int | None = None,
        purpose: str | None = None,
        session_id: str | None = None,
        confirmation: str | None = None,
        authorization_id: str | None = None,
        body: bytes | None = None,
    ) -> StravaHTTPResponse:
        if (
            self.channel != "development"
            or not self.permits_installation(installation_id)
            or _FORWARDED_PATH.fullmatch(path) is None
        ):
            raise StravaIntegrationError("strava_route_unavailable", status_code=404)
        if (
            (session_id is not None and STRAVA_SESSION_ID_PATTERN.fullmatch(session_id) is None)
            or (
                confirmation is not None
                and STRAVA_SIGN_IN_CONFIRMATION_PATTERN.fullmatch(confirmation) is None
            )
        ):
            raise StravaIntegrationError("strava_oauth_session_invalid", status_code=409)
        if (
            authorization_id is not None
            and STRAVA_AUTHORIZATION_ID_PATTERN.fullmatch(authorization_id) is None
        ):
            raise StravaIntegrationError("strava_route_unavailable", status_code=404)
        query: dict[str, str | int] = {"clientInstallationId": installation_id}
        if page is not None:
            query["page"] = page
        if purpose is not None:
            query["purpose"] = purpose
        if session_id is not None:
            query["sessionId"] = session_id
        if authorization_id is not None:
            query["authorizationId"] = authorization_id
        headers = {DEVELOPMENT_HEADER: self.secret}
        if confirmation is not None:
            headers[STRAVA_SIGN_IN_CONFIRMATION_HEADER] = confirmation
        if body is not None:
            # Already read and checked by the caller; forwarded as it came.
            if method != "POST" or len(body) > 64 * 1024:
                raise StravaIntegrationError("strava_route_unavailable", status_code=404)
            headers["Content-Type"] = "application/json"
        url = f"{PRODUCTION_ORIGIN}{path}?{urlencode(query)}"
        try:
            response = UrllibStravaTransport().request(
                method=method,
                url=url,
                headers=headers,
                body=body,
                timeout_seconds=30,
                maximum_body_bytes=MAXIMUM_STRAVA_GPX_BYTES,
            )
        except StravaClientError as exc:
            raise StravaIntegrationError(
                "strava_temporarily_unavailable", status_code=503
            ) from exc
        if (
            response.final_url != url
            or response.status_code not in {200, 400, 401, 403, 404, 409, 422, 429, 502, 503}
            or len(response.body) > MAXIMUM_STRAVA_GPX_BYTES
        ):
            raise StravaIntegrationError("strava_temporarily_unavailable", status_code=503)
        return response
