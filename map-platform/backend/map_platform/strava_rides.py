"""Send requests, reports and ride states for Strava ride upload.

The app sends a ride's file to Strava itself; this server decides whether it
may, keeps one row per ride shared by the rider's phones, and gives at most one
open grant per ride. Both rules are enforced by the database: every decision
runs in one SQLite write transaction (``BEGIN IMMEDIATE``), which lets one
writer in at a time across the API and maintenance processes, and a unique
index refuses a second open send.

Nothing of the ride itself reaches the server: a request names the ride by its
Health workout UUID and its start and end. Rows hold Bicino's own codes, and
for a while the IDs Strava gave the ride.
"""

from __future__ import annotations

import json
import math
import os
import re
import secrets
import sqlite3
import time
import uuid
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import datetime
from typing import Callable, Iterator

from .strava_integrations import (
    STRAVA_ACTIVITY_UPLOAD_SCOPE,
    STRAVA_AUTHORIZATION_ID_PATTERN,
    STRAVA_UPLOAD_TOKEN_MINIMUM_SECONDS,
    StravaIntegrationError,
    StravaIntegrationService,
    _iso_timestamp,
)

# A grant is open until its phone reports, or for six hours without a report.
STRAVA_GRANT_OPEN_SECONDS = 6 * 60 * 60
# Nothing that ended longer ago goes out without the rider asking.
STRAVA_UNASKED_RIDE_SECONDS = 90 * 24 * 60 * 60
# A ride that waited this long for Strava's limits is not sent by itself.
STRAVA_LIMIT_GIVE_UP_SECONDS = 7 * 24 * 60 * 60
# A claim that an activity is on Strava holds this long after Strava last
# confirmed it.
STRAVA_CLAIM_SECONDS = 24 * 60 * 60
# Two requests name the same ride when both its start and end lie this close.
STRAVA_SAME_RIDE_SECONDS = 1.0
STRAVA_QUARTER_HOUR_SECONDS = 15 * 60
STRAVA_DAY_SECONDS = 24 * 60 * 60
STRAVA_LONGEST_RIDE_SECONDS = 7 * 24 * 60 * 60
STRAVA_RIDE_STATE_BATCH = 200
STRAVA_RIDE_REQUEST_MAXIMUM_BYTES = 64 * 1024
STRAVA_RECORD_ID_PATTERN = re.compile(r"[A-Za-z0-9_-]{16,64}")
STRAVA_SEND_ID_PATTERN = re.compile(r"send_[A-Za-z0-9_-]{32}")
_STRAVA_ID_PATTERN = re.compile(r"[1-9][0-9]{0,19}")

# What a phone may report about one send. The first five took nothing at
# Strava, so the ride is free again.
REPORT_OUTCOMES = (
    "neverStarted",
    "tokenRefused",
    "rateLimited",
    "fileNotAccepted",
    "fileUnreadable",
    "unclear",
    "beingConfirmed",
    "onStrava",
    "duplicate",
    "deletedOnStrava",
)
_TOOK_NOTHING = frozenset(REPORT_OUTCOMES[:5])
LIMIT_WINDOWS = ("quarterHour", "day")
# States only the rider's own request leads out of.
_RIDER_ONLY_STATES = frozenset({"couldNotConfirm", "deletedOnStrava", "otherActivity", "notSent"})
_STATE_ANSWERS = {
    "pending": "pending",
    "sending": "beingSent",
    "confirming": "beingConfirmed",
    "onStrava": "alreadyOnStrava",
    "otherActivity": "otherActivityOnStrava",
    "deletedOnStrava": "deletedOnStrava",
    "couldNotConfirm": "couldNotConfirm",
    "notSent": "notSent",
    "waitingForPermission": "needsPermission",
}


# One rider's grants may take at most this fraction of each window's budget.
STRAVA_SEND_SHARES = 5


@dataclass(frozen=True)
class StravaSendBudget:
    """How many grants the server gives in each of Strava's two windows."""

    quarter_hour: int = 100
    day: int = 1_000

    @classmethod
    def from_environment(cls) -> StravaSendBudget:
        return cls(
            quarter_hour=_bounded(
                "MAP_PLATFORM_STRAVA_SEND_LIMIT_PER_QUARTER_HOUR", cls.quarter_hour, 1, 10_000,
            ),
            day=_bounded("MAP_PLATFORM_STRAVA_SEND_LIMIT_PER_DAY", cls.day, 1, 1_000_000),
        )


@dataclass(frozen=True)
class StravaSendRequest:
    workout_id: str
    started_at: float
    ended_at: float
    # The authorization the phone's record binds the ride to.
    authorization_id: str
    # The phone's own record file. A grant belongs to it.
    record_id: str
    # The record shows an earlier send of this ride as started.
    earlier_send_started: bool = False
    # The rider asked for this send: Upload, Send again, Send without map.
    rider_asked: bool = False
    # The rider chose the account connected now for this ride.
    rider_chose_account: bool = False
    # Persisted before requesting a grant. Older phones omit this.
    request_id: str | None = None


@dataclass(frozen=True)
class StravaRideReport:
    send_id: str
    record_id: str
    outcome: str
    upload_id: str | None = None
    activity_id: str | None = None
    # The window a 429 named, if its headers said which.
    limit_window: str | None = None


@dataclass(frozen=True)
class StravaRideQuery:
    workout_id: str
    started_at: float
    ended_at: float


def parse_send_request(body: bytes, *, now: float) -> StravaSendRequest:
    document = _json_object(body)
    _only_keys(document, {
        "workoutId", "startedAt", "endedAt", "authorizationId", "recordId",
        "earlierSendStarted", "riderAsked", "riderChoseAccount", "requestId",
    })
    started_at, ended_at = _ride_times(document, now=now)
    authorization_id = document.get("authorizationId")
    record_id = document.get("recordId")
    if (
        not isinstance(authorization_id, str)
        or STRAVA_AUTHORIZATION_ID_PATTERN.fullmatch(authorization_id) is None
        or not isinstance(record_id, str)
        or STRAVA_RECORD_ID_PATTERN.fullmatch(record_id) is None
    ):
        raise _invalid()
    return StravaSendRequest(
        workout_id=_workout_id(document.get("workoutId")),
        started_at=started_at,
        ended_at=ended_at,
        authorization_id=authorization_id,
        record_id=record_id,
        request_id=_workout_id(document["requestId"]) if "requestId" in document else None,
        earlier_send_started=_flag(document, "earlierSendStarted"),
        rider_asked=_flag(document, "riderAsked"),
        rider_chose_account=_flag(document, "riderChoseAccount"),
    )


def parse_report(body: bytes) -> StravaRideReport:
    document = _json_object(body)
    _only_keys(document, {
        "sendId", "recordId", "outcome", "uploadId", "activityId", "limitWindow",
    })
    send_id = document.get("sendId")
    record_id = document.get("recordId")
    outcome = document.get("outcome")
    if (
        not isinstance(send_id, str) or STRAVA_SEND_ID_PATTERN.fullmatch(send_id) is None
        or not isinstance(record_id, str) or STRAVA_RECORD_ID_PATTERN.fullmatch(record_id) is None
        or outcome not in REPORT_OUTCOMES
    ):
        raise _invalid()
    upload_id = _optional_strava_id(document.get("uploadId"))
    activity_id = _optional_strava_id(document.get("activityId"))
    limit_window = document.get("limitWindow")
    if limit_window is not None and limit_window not in LIMIT_WINDOWS:
        raise _invalid()
    if outcome == "beingConfirmed" and upload_id is None:
        raise _invalid()
    if outcome == "onStrava" and activity_id is None:
        raise _invalid()
    if activity_id is not None and outcome not in ("onStrava", "duplicate"):
        raise _invalid()
    if limit_window is not None and outcome != "rateLimited":
        raise _invalid()
    return StravaRideReport(
        send_id=send_id, record_id=record_id, outcome=str(outcome),
        upload_id=upload_id, activity_id=activity_id, limit_window=limit_window,
    )


def parse_ride_states(
    body: bytes, *, now: float,
) -> tuple[str, tuple[StravaRideQuery, ...], bool]:
    """The authorization, the rides asked about, and whether the rider's rides
    section is on screen, which asks the server to look again at old claims."""
    document = _json_object(body)
    _only_keys(document, {"authorizationId", "rides", "look"})
    authorization_id = document.get("authorizationId")
    rides = document.get("rides")
    if (
        not isinstance(authorization_id, str)
        or STRAVA_AUTHORIZATION_ID_PATTERN.fullmatch(authorization_id) is None
        or not isinstance(rides, list)
        or not 1 <= len(rides) <= STRAVA_RIDE_STATE_BATCH
    ):
        raise _invalid()
    queries = []
    for ride in rides:
        if not isinstance(ride, dict):
            raise _invalid()
        _only_keys(ride, {"workoutId", "startedAt", "endedAt"})
        started_at, ended_at = _ride_times(ride, now=now)
        queries.append(StravaRideQuery(_workout_id(ride.get("workoutId")), started_at, ended_at))
    return authorization_id, tuple(queries), _flag(document, "look")


class StravaRideService:
    def __init__(
        self,
        *,
        integration: StravaIntegrationService,
        budget: StravaSendBudget | None = None,
        clock: Callable[[], float] | None = None,
    ):
        self.integration = integration
        self.store = integration.store
        self.budget = budget or StravaSendBudget()
        self._clock = clock or integration._clock

    # Requests

    def send_request(
        self, installation_id: str, request: StravaSendRequest, *, development: bool = False,
    ) -> dict[str, object]:
        """Decide whether this phone may send this ride now.

        A grant carries the rider's access token, the attempt number and the
        ``external_id`` the ride is sent under. Every other answer says why not.
        """
        integration = self.integration
        integration._require_enabled()
        if not integration._activity_upload_permitted(development):
            raise StravaIntegrationError("strava_activity_upload_unavailable", status_code=404)
        access = integration._installation_access(installation_id, development)
        channel = integration._caller_channel(installation_id, development)
        if access.connection_id is None:
            raise StravaIntegrationError("strava_not_connected", status_code=401)
        record = self.store.connection(access.connection_id)
        if record is None or record.authorization_id is None:
            raise StravaIntegrationError("strava_not_connected", status_code=401)
        current = record.authorization_id
        if request.authorization_id != current:
            # The ride was queued under an authorization this phone no longer
            # stands under. Nothing goes out without the rider's answer.
            return {"answer": "needsRiderOK", "authorizationId": current}
        # Only a phone whose own sign-in was confirmed gets grants and tokens,
        # and only while the authorization may upload.
        permitted = (
            access.sign_in_confirmed and not access.owned
            and _token_may_go_to(access, record)
        )
        token_record = None
        if permitted:
            # Read, or refresh, before the write transaction: a refresh asks
            # Strava, and the transaction must not wait for the network.
            token_record = integration._usable_connection(
                access.connection_id, refresh_margin_seconds=STRAVA_UPLOAD_TOKEN_MINIMUM_SECONDS,
            )
            if token_record.authorization_id != current:
                raise StravaIntegrationError(
                    "strava_temporarily_unavailable", status_code=503, retry_after_seconds=1,
                )
            permitted = _token_may_go_to(access, token_record)
        now = self._clock()
        with self._immediate() as connection:
            # The authorization may have ended, or its token been replaced,
            # while this call read or refreshed it. Its rows are gone then, and
            # nothing may be created under it again.
            link = self.store.linked_authorization(
                connection, channel, installation_id, current,
                allow_owned=access.owned and not development,
            )
            if link is None or link["grant_id"] != access.connection_id:
                raise StravaIntegrationError("strava_not_connected", status_code=401)
            if token_record is not None:
                if int(link["token_revision"]) != token_record.token_revision:
                    raise StravaIntegrationError(
                        "strava_temporarily_unavailable", status_code=503, retry_after_seconds=1,
                    )
                permitted = permitted and bool(link["sign_in_confirmed"]) and (
                    "read_all" not in token_record.bundle.granted_scopes or bool(link["allows_private_routes"])
                )
            answer = self._decide(
                connection,
                authorization_id=current,
                channel=channel,
                installation_id=installation_id,
                request=request,
                permitted=permitted,
                token_revision=0 if token_record is None else token_record.token_revision,
                signed_in_at=record.connected_at,
                now=now,
            )
        if answer["answer"] == "grant":
            assert token_record is not None
            answer["accessToken"] = token_record.bundle.access_token
            answer["tokenExpiresAt"] = _iso_timestamp(token_record.bundle.expires_at)
        self.store.touch_connection(record.installation_id, now=now)
        answer["authorizationId"] = current
        return answer

    def _decide(
        self,
        connection: sqlite3.Connection,
        *,
        authorization_id: str,
        channel: str,
        installation_id: str,
        request: StravaSendRequest,
        permitted: bool,
        token_revision: int,
        signed_in_at: float,
        now: float,
    ) -> dict[str, object]:
        self._close_expired_sends(connection, now=now)
        ride = self._find_ride(
            connection, authorization_id, request.workout_id,
            request.started_at, request.ended_at,
        )
        if request.request_id is not None:
            prior = connection.execute(
                """
                SELECT * FROM strava_ride_sends
                WHERE deployment_channel = ? AND installation_id = ? AND record_id = ? AND request_id = ?
                """,
                (channel, installation_id, request.record_id, request.request_id),
            ).fetchone()
            if prior is not None:
                if (ride is None or prior["ride_id"] != ride["ride_id"]
                        or prior["origin_workout_id"] != request.workout_id):
                    raise _invalid()
                # The same request says the same of earlier sends: the phone
                # marks this one started, and drops its key, before the file
                # leaves. A send from before the flag was kept has none, and
                # is replayed only to a phone that started nothing.
                if (prior["open"] and permitted and prior["token_revision"] == token_revision
                        and request.earlier_send_started == bool(prior["earlier_send_started"])
                        and ride["state"] == "sending"):
                    return {
                        "answer": "grant", "sendId": prior["send_id"],
                        "attempt": prior["attempt"], "externalId": ride["external_id"],
                        "requestId": request.request_id,
                    }
                # Closed requests never allocate another send, even on a late replay.
                return self._answer(ride, now=now)
        if ride is None:
            if request.earlier_send_started and not request.rider_asked:
                # The phone sent this ride before and the server knows nothing
                # of it: whether it arrived cannot be told. Only the rider may
                # send it again.
                ride = self._create_ride(
                    connection, authorization_id, request, state="couldNotConfirm", now=now,
                )
                return self._answer(ride, now=now)
            refusal = self._grant_refusal(
                connection, None, authorization_id, request, permitted=permitted, now=now,
            )
            if refusal is not None:
                return refusal
            ride = self._create_ride(connection, authorization_id, request, state="pending", now=now)
            return self._grant(
                connection, ride, channel, installation_id, request, token_revision, now=now,
            )

        connection.execute(
            """
            INSERT OR IGNORE INTO strava_ride_workouts(authorization_id, workout_id, ride_id)
            VALUES (?, ?, ?)
            """,
            (authorization_id, request.workout_id, ride["ride_id"]),
        )
        open_send = connection.execute(
            "SELECT * FROM strava_ride_sends WHERE ride_id = ? AND open = 1", (ride["ride_id"],),
        ).fetchone()
        if open_send is not None:
            # A second UUID, or a delayed request from the same file, says
            # nothing about bytes sent under the open grant. Require a report.
            return self._answer(ride, now=now)

        state = ride["state"]
        if state in ("onStrava", "confirming", "sending"):
            return self._answer(ride, now=now)
        if state in _RIDER_ONLY_STATES and not request.rider_asked:
            return self._answer(ride, now=now)
        if state == "waitingForPermission":
            since = ride["permission_wait_since"] or 0.0
            if signed_in_at <= since and not request.rider_asked:
                # Strava refused the token twice. Only a newer sign-in, which
                # may have given the permission back, sends it again by itself.
                return self._answer(ride, now=now)
        refusal = self._grant_refusal(
            connection, ride, authorization_id, request, permitted=permitted, now=now,
        )
        if refusal is not None:
            return refusal
        return self._grant(
            connection, ride, channel, installation_id, request, token_revision, now=now,
        )

    def _grant_refusal(
        self,
        connection: sqlite3.Connection,
        ride: sqlite3.Row | None,
        authorization_id: str,
        request: StravaSendRequest,
        *,
        permitted: bool,
        now: float,
    ) -> dict[str, object] | None:
        """Why no grant can be given now, or None."""
        base: dict[str, object] = {} if ride is None else self._answer(ride, now=now)
        if not permitted:
            return base | {"answer": "needsPermission"}
        ended_at = request.ended_at if ride is None else float(ride["ended_at"])
        if (
            now - ended_at > STRAVA_UNASKED_RIDE_SECONDS
            and not request.rider_asked and not request.rider_chose_account
        ):
            return base | {"answer": "tooOldToSendUnasked"}
        waits = [self._hold(connection, "app", now), self._hold(connection, "auth:" + authorization_id, now)]
        if ride is not None and ride["not_before"] is not None and ride["not_before"] > now:
            waits.append(float(ride["not_before"]))
        waits.append(self._budget_wait(connection, now, authorization_id=authorization_id))
        until = max((wait for wait in waits if wait is not None), default=None)
        if until is not None:
            return base | {"answer": "waitUntil", "until": _iso_timestamp(math.ceil(until))}
        return None

    def _grant(
        self,
        connection: sqlite3.Connection,
        ride: sqlite3.Row,
        channel: str,
        installation_id: str,
        request: StravaSendRequest,
        token_revision: int,
        *,
        now: float,
    ) -> dict[str, object]:
        attempt = int(connection.execute(
            "SELECT COUNT(*) FROM strava_ride_sends WHERE ride_id = ?", (ride["ride_id"],),
        ).fetchone()[0]) + 1
        send_id = "send_" + secrets.token_urlsafe(24)
        prior_state, prior_reason = ride["state"], ride["reason"]
        if prior_state == "waitingForPermission":
            # The state before Strava refused the token decides what a send
            # that takes nothing returns the ride to.
            prior_state = ride["waiting_prior_state"] or "pending"
            prior_reason = ride["waiting_prior_reason"]
        connection.execute(
            """
            INSERT INTO strava_ride_sends(
                send_id, ride_id, attempt, deployment_channel, installation_id, record_id,
                rider_asked, token_revision, prior_state, prior_reason,
                granted_at, closes_at, request_id, origin_workout_id, earlier_send_started, open
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1)
            """,
            (
                send_id, ride["ride_id"], attempt, channel, installation_id, request.record_id,
                request.rider_asked, token_revision, prior_state, prior_reason,
                now, now + STRAVA_GRANT_OPEN_SECONDS, request.request_id, request.workout_id,
                request.earlier_send_started,
            ),
        )
        connection.execute(
            """
            UPDATE strava_rides
            SET state = 'sending', reason = NULL, not_before = NULL, last_send_at = ?,
                permission_wait_since = NULL, waiting_prior_state = NULL,
                waiting_prior_reason = NULL, updated_at = ?,
                token_refusals = CASE WHEN state = 'waitingForPermission' THEN 0
                                      ELSE token_refusals END,
                activity_id = CASE WHEN state = 'otherActivity' THEN NULL ELSE activity_id END,
                activity_confirmed_at = CASE WHEN state = 'otherActivity' THEN NULL
                                             ELSE activity_confirmed_at END,
                strava_ids_given_at = CASE WHEN state = 'otherActivity' THEN NULL
                                           ELSE strava_ids_given_at END
            WHERE ride_id = ?
            """,
            (now, now, ride["ride_id"]),
        )
        return {
            "answer": "grant",
            "sendId": send_id,
            **({"requestId": request.request_id} if request.request_id else {}),
            "attempt": attempt,
            "externalId": ride["external_id"],
        }

    # Reports

    def report(
        self, installation_id: str, report: StravaRideReport, *, development: bool = False,
    ) -> dict[str, object]:
        """What one send did. Repeating a report changes nothing."""
        integration = self.integration
        integration._require_enabled()
        channel = integration._caller_channel(installation_id, development)
        access = integration._installation_access(installation_id, development)
        if access.connection_id is None:
            raise StravaIntegrationError("strava_not_connected", status_code=401)
        now = self._clock()
        check_token_revision = None
        with self._immediate() as connection:
            send = connection.execute(
                """
                SELECT strava_ride_sends.*, strava_rides.authorization_id
                FROM strava_ride_sends JOIN strava_rides USING (ride_id)
                WHERE send_id = ?
                """,
                (report.send_id,),
            ).fetchone()
            if (
                send is None
                or send["deployment_channel"] != channel
                or send["installation_id"] != installation_id
                or send["record_id"] != report.record_id
            ):
                # Only the record file the grant was given to can report on it.
                raise StravaIntegrationError("strava_send_unknown", status_code=404)
            ride = self._ride(connection, send["ride_id"])
            link = self.store.linked_authorization(
                connection, channel, installation_id, send["authorization_id"],
                allow_owned=access.owned and not development,
            )
            same_account = link is not None and link["grant_id"] == access.connection_id
            latest = connection.execute(
                "SELECT MAX(attempt) FROM strava_ride_sends WHERE ride_id = ?", (send["ride_id"],),
            ).fetchone()[0]
            late = (
                not send["open"] and send["outcome"] == "noReport"
                and send["attempt"] == latest and ride["state"] in ("confirming", "couldNotConfirm")
            )
            # Old servers could infer neverStarted from another UUID in
            # the same file. Preserve a late success across that replacement.
            if (send["outcome"] in ("neverStarted", "noReport") and send["attempt"] < latest
                    and report.outcome == "onStrava" and ride["state"] not in ("onStrava", "deletedOnStrava")):
                connection.execute(
                    """UPDATE strava_ride_sends SET open = 0, outcome = 'superseded'
                       WHERE ride_id = ? AND open = 1""",
                    (send["ride_id"],),
                )
            elif not send["open"] and not late:
                return self._answer(ride, now=now) if same_account else {"answer": "needsRiderOK"}
            self._close_send(connection, send, report.outcome, now=now, upload_id=report.upload_id)
            ride = self._apply(connection, ride, send, report, now=now)
            if not same_account:
                # The original athlete keeps the evidence. A different
                # athlete gets neither the claim nor a token check.
                return {"answer": "needsRiderOK"}
            if report.outcome == "tokenRefused":
                check_token_revision = int(send["token_revision"])
            answer = self._answer(ride, now=now)
        if check_token_revision is not None:
            # Strava refused the token: ask it whether the connection stands.
            # A refused refresh deletes everything held for the rider.
            self._check_connection(access.connection_id, send["authorization_id"], check_token_revision)
        return answer

    def _apply(
        self,
        connection: sqlite3.Connection,
        ride: sqlite3.Row,
        send: sqlite3.Row,
        report: StravaRideReport,
        *,
        now: float,
    ) -> sqlite3.Row:
        outcome = report.outcome
        ride_id = ride["ride_id"]
        if outcome == "neverStarted":
            return self._restore_after_nothing_taken(connection, ride, send, now=now)
        if outcome == "tokenRefused":
            if int(ride["token_refusals"]) >= 1:
                # A second refusal in a row: the ride waits for a sign-in.
                self._set(connection, ride_id, now, state="waitingForPermission", reason=None,
                          token_refusals=2, permission_wait_since=now,
                          waiting_prior_state=send["prior_state"],
                          waiting_prior_reason=send["prior_reason"])
                return self._ride(connection, ride_id)
            ride = self._restore_after_nothing_taken(connection, ride, send, now=now)
            self._set(connection, ride_id, now, token_refusals=1)
            return self._ride(connection, ride_id)
        if outcome == "rateLimited":
            return self._apply_limit(connection, ride, send, report.limit_window, now=now)
        if outcome in ("fileNotAccepted", "fileUnreadable"):
            if send["prior_state"] == "couldNotConfirm":
                # An earlier send is still unclear. "Not sent" for this one
                # does not say that the earlier one failed.
                return self._restore_after_nothing_taken(connection, ride, send, now=now)
            self._set(connection, ride_id, now, state="notSent", reason=outcome,
                      token_refusals=0, limit_waits=0, first_limited_at=None)
            return self._ride(connection, ride_id)
        reset = {"token_refusals": 0, "limit_waits": 0, "first_limited_at": None}
        if outcome == "unclear":
            self._set(connection, ride_id, now, state="confirming", reason=None, **reset)
        elif outcome == "beingConfirmed":
            self._set(connection, ride_id, now, state="confirming", reason=None, **reset)
        elif outcome == "onStrava":
            self._set(connection, ride_id, now, state="onStrava", reason=None,
                      activity_id=report.activity_id, activity_confirmed_at=now,
                      confirmed_send_id=send["send_id"] if report.upload_id else None,
                      duplicate_of=None, settled_at=now, strava_ids_given_at=now, **reset)
        elif outcome == "duplicate":
            if report.activity_id is not None and report.activity_id == ride["activity_id"]:
                # The activity the server already holds for this ride.
                self._set(connection, ride_id, now, state="onStrava", reason=None,
                          activity_confirmed_at=now, duplicate_of=None, settled_at=now, **reset)
            else:
                # Settled by the duplicate rule: the server reads that activity.
                self._set(connection, ride_id, now, state="confirming", reason=None,
                          duplicate_of=report.activity_id or "unknown",
                          strava_ids_given_at=(
                              now if report.activity_id else ride["strava_ids_given_at"]
                          ),
                          **reset)
        elif outcome == "deletedOnStrava":
            self._forget_strava_ids(connection, ride_id)
            self._set(connection, ride_id, now, state="deletedOnStrava", reason=None,
                      settled_at=now, **reset)
        return self._ride(connection, ride_id)

    def _apply_limit(
        self,
        connection: sqlite3.Connection,
        ride: sqlite3.Row,
        send: sqlite3.Row,
        window: str | None,
        *,
        now: float,
    ) -> sqlite3.Row:
        """Strava's limits refused the post; Strava took nothing."""
        ride_id = ride["ride_id"]
        first = ride["first_limited_at"] if ride["first_limited_at"] is not None else now
        waits = int(ride["limit_waits"]) + 1
        if window is not None:
            until = _window_end(window, now)
            # A phone's report holds only that rider's sends.
            connection.execute(
                """
                INSERT INTO strava_limit_holds(scope, until) VALUES (?, ?)
                ON CONFLICT(scope) DO UPDATE SET until = MAX(until, excluded.until)
                """,
                ("auth:" + str(send["authorization_id"]), until),
            )
        else:
            # No usable headers: a quarter hour, doubling, up to midnight UTC.
            until = min(
                now + STRAVA_QUARTER_HOUR_SECONDS * 2 ** min(waits - 1, 10),
                _window_end("day", now),
            )
        # The server looks at Strava's numbers on its own next call; only
        # those can pause every rider.
        connection.execute(
            """
            INSERT INTO strava_usage_checks(authorization_id, requested_at) VALUES (?, ?)
            ON CONFLICT(authorization_id) DO UPDATE SET requested_at = excluded.requested_at
            """,
            (str(send["authorization_id"]), now),
        )
        ride = self._restore_after_nothing_taken(connection, ride, send, now=now)
        if now - first >= STRAVA_LIMIT_GIVE_UP_SECONDS and ride["state"] == "pending":
            self._set(connection, ride_id, now, state="notSent", reason="limitWaitedTooLong",
                      not_before=None, limit_waits=waits, first_limited_at=first)
        else:
            self._set(connection, ride_id, now, not_before=until, limit_waits=waits,
                      first_limited_at=first)
        return self._ride(connection, ride_id)

    def _restore_after_nothing_taken(
        self, connection: sqlite3.Connection, ride: sqlite3.Row, send: sqlite3.Row, *, now: float,
    ) -> sqlite3.Row:
        """Strava took nothing from this send: the ride is as it was before it."""
        prior = send["prior_state"]
        if prior in _RIDER_ONLY_STATES:
            self._set(connection, ride["ride_id"], now, state=prior, reason=send["prior_reason"])
        else:
            self._set(connection, ride["ride_id"], now, state="pending", reason=None)
        return self._ride(connection, ride["ride_id"])

    def _check_connection(self, grant_id: str, authorization_id: str, token_revision: int) -> None:
        integration = self.integration
        try:
            with self.store.serialize_provider_mutations():
                record = self.store.connection(grant_id)
                if (record is None or record.authorization_id != authorization_id
                        or record.token_revision != token_revision):
                    return
                integration._read_or_refresh_connection(
                    grant_id, refresh_margin_seconds=10 * 365 * 24 * 60 * 60,
                )
        except StravaIntegrationError as error:
            if error.code == "strava_not_connected":
                raise
            # A passing error leaves the check for the next refusal; the report
            # itself is stored.

    # States

    def ride_states(
        self,
        installation_id: str,
        authorization_id: str,
        queries: tuple[StravaRideQuery, ...],
        *,
        development: bool = False,
    ) -> dict[str, object]:
        """What the server knows of each ride, under the phone's authorization."""
        integration = self.integration
        integration._require_enabled()
        access = integration._installation_access(installation_id, development)
        if access.connection_id is None:
            raise StravaIntegrationError("strava_not_connected", status_code=401)
        record = self.store.connection(access.connection_id)
        if record is None or record.authorization_id is None:
            raise StravaIntegrationError("strava_not_connected", status_code=401)
        current = record.authorization_id
        if authorization_id != current:
            # A phone asks about a ride only under the authorization it is bound to.
            return {
                "authorizationId": current,
                "rides": [
                    {"workoutId": query.workout_id, "answer": "needsRiderOK"} for query in queries
                ],
            }
        now = self._clock()
        rides = []
        with self._immediate() as connection:
            self._close_expired_sends(connection, now=now)
            channel = integration._caller_channel(installation_id, development)
            link = self.store.linked_authorization(
                connection, channel, installation_id, current,
                allow_owned=access.owned and not development,
            )
            if link is None or link["grant_id"] != access.connection_id:
                raise StravaIntegrationError("strava_not_connected", status_code=401)
            for query in queries:
                ride = self._find_ride(
                    connection, current, query.workout_id, query.started_at, query.ended_at,
                )
                answer = {"answer": "unknown"} if ride is None else self._answer(ride, now=now)
                rides.append({"workoutId": query.workout_id, **answer})
        return {"authorizationId": current, "rides": rides}

    # Rows

    def _find_ride(
        self,
        connection: sqlite3.Connection,
        authorization_id: str,
        workout_id: str,
        started_at: float,
        ended_at: float,
    ) -> sqlite3.Row | None:
        row = connection.execute(
            """
            SELECT strava_rides.* FROM strava_ride_workouts JOIN strava_rides USING (ride_id)
            WHERE strava_ride_workouts.authorization_id = ? AND workout_id = ?
            """,
            (authorization_id, workout_id),
        ).fetchone()
        if row is not None:
            return row
        return connection.execute(
            """
            SELECT * FROM strava_rides
            WHERE authorization_id = ?
              AND started_at BETWEEN ? AND ?
              AND ABS(ended_at - ?) <= ?
            ORDER BY created_at, ride_id
            LIMIT 1
            """,
            (
                authorization_id,
                started_at - STRAVA_SAME_RIDE_SECONDS, started_at + STRAVA_SAME_RIDE_SECONDS,
                ended_at, STRAVA_SAME_RIDE_SECONDS,
            ),
        ).fetchone()

    def _create_ride(
        self,
        connection: sqlite3.Connection,
        authorization_id: str,
        request: StravaSendRequest,
        *,
        state: str,
        now: float,
    ) -> sqlite3.Row:
        ride_id = "ride_" + secrets.token_urlsafe(24)
        # The first request's UUID names the ride at Strava for good.
        connection.execute(
            """
            INSERT INTO strava_rides(
                ride_id, authorization_id, external_id, started_at, ended_at, state,
                created_at, updated_at, last_send_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                ride_id, authorization_id, "bicino-" + request.workout_id,
                request.started_at, request.ended_at, state, now, now,
                now if state == "couldNotConfirm" else None,
            ),
        )
        connection.execute(
            """
            INSERT INTO strava_ride_workouts(authorization_id, workout_id, ride_id)
            VALUES (?, ?, ?)
            """,
            (authorization_id, request.workout_id, ride_id),
        )
        return self._ride(connection, ride_id)

    @staticmethod
    def _ride(connection: sqlite3.Connection, ride_id: str) -> sqlite3.Row:
        return connection.execute(
            "SELECT * FROM strava_rides WHERE ride_id = ?", (ride_id,),
        ).fetchone()

    @staticmethod
    def _set(connection: sqlite3.Connection, ride_id: str, now: float, **values: object) -> None:
        columns = ", ".join(f"{name} = ?" for name in values)
        connection.execute(
            f"UPDATE strava_rides SET {columns}, updated_at = ? WHERE ride_id = ?",
            (*values.values(), now, ride_id),
        )

    @staticmethod
    def _close_send(
        connection: sqlite3.Connection,
        send: sqlite3.Row,
        outcome: str,
        *,
        now: float,
        upload_id: str | None = None,
    ) -> None:
        connection.execute(
            """
            UPDATE strava_ride_sends
            SET open = 0, outcome = ?, reported_at = ?,
                upload_id_given_at = CASE
                    WHEN ? IS NOT NULL AND upload_id IS NULL THEN ? ELSE upload_id_given_at END,
                upload_id = COALESCE(?, upload_id)
            WHERE send_id = ?
            """,
            (outcome, now, upload_id, now, upload_id, send["send_id"]),
        )

    def _close_expired_sends(self, connection: sqlite3.Connection, *, now: float) -> None:
        """A grant without a report for six hours counts as unclear."""
        expired = connection.execute(
            "SELECT * FROM strava_ride_sends WHERE open = 1 AND closes_at <= ?", (now,),
        ).fetchall()
        for send in expired:
            self._close_send(connection, send, "noReport", now=now)
            self._set(connection, send["ride_id"], now, state="confirming", reason=None)

    @staticmethod
    def _forget_strava_ids(connection: sqlite3.Connection, ride_id: str) -> None:
        connection.execute(
            """
            UPDATE strava_rides
            SET activity_id = NULL, activity_confirmed_at = NULL, duplicate_of = NULL,
                strava_ids_given_at = NULL, confirmed_send_id = NULL
            WHERE ride_id = ?
            """,
            (ride_id,),
        )
        connection.execute(
            "UPDATE strava_ride_sends SET upload_id = NULL, upload_id_given_at = NULL WHERE ride_id = ?",
            (ride_id,),
        )

    @staticmethod
    def _hold(connection: sqlite3.Connection, scope: str, now: float) -> float | None:
        row = connection.execute(
            "SELECT until FROM strava_limit_holds WHERE scope = ?", (scope,),
        ).fetchone()
        if row is None:
            return None
        if row[0] <= now:
            connection.execute("DELETE FROM strava_limit_holds WHERE scope = ?", (scope,))
            return None
        return float(row[0])

    def _budget_wait(
        self, connection: sqlite3.Connection, now: float, *, authorization_id: str,
    ) -> float | None:
        """The end of a window whose grants already reach the send budget, or
        this rider's share of it: one rider (or a phone's retry loop) can
        never take every other rider's sends."""
        for window, budget in (("day", self.budget.day), ("quarterHour", self.budget.quarter_hour)):
            end = _window_end(window, now)
            length = STRAVA_DAY_SECONDS if window == "day" else STRAVA_QUARTER_HOUR_SECONDS
            given = connection.execute(
                "SELECT COUNT(*) FROM strava_ride_sends WHERE granted_at >= ?", (end - length,),
            ).fetchone()[0]
            if given >= budget:
                return end
            rider = connection.execute(
                """
                SELECT COUNT(*) FROM strava_ride_sends
                JOIN strava_rides ON strava_rides.ride_id = strava_ride_sends.ride_id
                WHERE strava_rides.authorization_id = ? AND strava_ride_sends.granted_at >= ?
                """,
                (authorization_id, end - length),
            ).fetchone()[0]
            if rider >= max(1, budget // STRAVA_SEND_SHARES):
                return end
        return None

    @staticmethod
    def _answer(ride: sqlite3.Row, *, now: float) -> dict[str, object]:
        state = ride["state"]
        answer: dict[str, object] = {
            "answer": _STATE_ANSWERS[state],
            "externalId": ride["external_id"],
        }
        if state == "notSent" and ride["reason"]:
            answer["reason"] = ride["reason"]
        if state == "pending" and ride["not_before"] is not None and ride["not_before"] > now:
            answer["until"] = _iso_timestamp(math.ceil(ride["not_before"]))
        confirmed_at = ride["activity_confirmed_at"]
        if (
            state in ("onStrava", "otherActivity")
            and ride["activity_id"] is not None and confirmed_at is not None
            and 0 <= now - confirmed_at < STRAVA_CLAIM_SECONDS
        ):
            answer["claim"] = {
                "activityId": ride["activity_id"],
                "confirmedSecondsAgo": int(now - confirmed_at),
            }
        return answer

    @contextmanager
    def _immediate(self) -> Iterator[sqlite3.Connection]:
        """One write transaction, taken before anything is read."""
        connection = sqlite3.connect(self.store.path, timeout=5, isolation_level=None)
        connection.row_factory = sqlite3.Row
        try:
            connection.execute("PRAGMA busy_timeout=5000")
            connection.execute("PRAGMA foreign_keys=ON")
            connection.execute("BEGIN IMMEDIATE")
            try:
                yield connection
            except BaseException:
                connection.execute("ROLLBACK")
                raise
            connection.execute("COMMIT")
        finally:
            connection.close()


def _token_may_go_to(access, record) -> bool:
    """Whether this phone may be handed the token in ``record``: it carries
    every scope of the grant, so a phone that was not given private routes must
    not gain them through it."""
    scopes = record.bundle.granted_scopes
    return (
        STRAVA_ACTIVITY_UPLOAD_SCOPE in scopes
        and ("read_all" not in scopes or access.allows_private)
    )


def _window_end(window: str, now: float) -> float:
    length = STRAVA_DAY_SECONDS if window == "day" else STRAVA_QUARTER_HOUR_SECONDS
    return (math.floor(now / length) + 1) * length


def _json_object(body: bytes) -> dict[str, object]:
    if len(body) > STRAVA_RIDE_REQUEST_MAXIMUM_BYTES:
        raise _invalid()
    try:
        document = json.loads(body.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        raise _invalid() from None
    if not isinstance(document, dict):
        raise _invalid()
    return document


def _only_keys(document: dict[str, object], allowed: set[str]) -> None:
    if not set(document).issubset(allowed):
        raise _invalid()


def _flag(document: dict[str, object], name: str) -> bool:
    value = document.get(name, False)
    if not isinstance(value, bool):
        raise _invalid()
    return value


def _workout_id(value: object) -> str:
    if not isinstance(value, str) or len(value) != 36:
        raise _invalid()
    try:
        parsed = uuid.UUID(value)
    except ValueError:
        raise _invalid() from None
    if str(parsed) != value.lower():
        raise _invalid()
    return str(parsed)


def _ride_times(document: dict[str, object], *, now: float) -> tuple[float, float]:
    started_at = _timestamp(document.get("startedAt"))
    ended_at = _timestamp(document.get("endedAt"))
    if not (
        started_at < ended_at
        and ended_at - started_at <= STRAVA_LONGEST_RIDE_SECONDS
        and ended_at <= now + 5 * 60
        and started_at > 946_684_800  # 2000-01-01
    ):
        raise _invalid()
    return started_at, ended_at


def _timestamp(value: object) -> float:
    if not isinstance(value, str) or len(value) > 40:
        raise _invalid()
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        raise _invalid() from None
    if parsed.tzinfo is None:
        raise _invalid()
    return parsed.timestamp()


def _optional_strava_id(value: object) -> str | None:
    if value is None:
        return None
    if isinstance(value, str) and _STRAVA_ID_PATTERN.fullmatch(value):
        return value
    raise _invalid()


def _invalid() -> StravaIntegrationError:
    return StravaIntegrationError("strava_ride_request_invalid", status_code=422)


def _bounded(name: str, default: int, minimum: int, maximum: int) -> int:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    if not raw.isdigit() or not minimum <= int(raw) <= maximum:
        raise ValueError(f"{name} must be an integer from {minimum} to {maximum}")
    return int(raw)
