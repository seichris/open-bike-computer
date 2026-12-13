"""Strava's webhook events, and looking again at what Bicino says about Strava.

Strava does not sign its events, so they are prompts, not proof. An event
counts only if it arrives at the callback address, which holds a long random
secret and is never logged, carries Bicino's subscription ID and names a
connected athlete. An event that concerns no ride being confirmed and no claim
of Bicino's is answered and dropped, unread and unkept.

Strava's events carry no upload ID. A create event for a rider with a ride
being confirmed therefore makes the server read that activity once and compare
its ``external_id`` and ``upload_id`` with the ride's. A delete event hides the
link of the claim it names at once, and the ride's upload status then decides.
A revoked-access event counts once Strava refuses the rider's refresh token.

Strava retries an event only three times, and events are missed, so no ride
depends on one: whatever an event settles, the settle job's reads settle too.

Looks: when a rider's rides section comes on screen, the server looks again at
that rider's claims older than an hour while it still holds Strava's IDs: one
upload status read each, the newest ten, each at most once an hour, after the
settle job's own reads and only within its read budget.
"""

from __future__ import annotations

import hmac
import json
import os
import re
import sqlite3
from collections.abc import Iterator
from contextlib import contextmanager
from dataclasses import dataclass

from .strava_client import StravaActivityIdentity, StravaClient, StravaClientError
from .strava_integrations import StravaIntegrationError
from .strava_outcomes import classify
from .strava_rides import _window_end
from .strava_settling import _ACTIVITY_READ_SCOPES, StravaRideSettler, _Stop, _Work

STRAVA_EVENT_SECRET_PATTERN = re.compile(r"[A-Za-z0-9_-]{32,128}")
STRAVA_EVENT_MAXIMUM_BYTES = 4 * 1024
STRAVA_EVENT_ATTEMPTS = 3
STRAVA_EVENT_RETRY_SECONDS = 5 * 60
STRAVA_EVENT_RETENTION_SECONDS = 24 * 60 * 60
# Bounds on what anyone who learns the address can make the server do.
STRAVA_EVENTS_PER_AUTHORIZATION = 20
STRAVA_EVENTS_QUEUED = 5000
STRAVA_EVENTS_PER_PASS = 50
STRAVA_EVENT_READS_PER_DAY = 10
STRAVA_DEAUTHORIZATION_CHECK_SECONDS = 15 * 60
STRAVA_LOOK_RIDES = 10
STRAVA_LOOK_INTERVAL_SECONDS = 60 * 60
STRAVA_LOOK_WINDOW_SECONDS = 7 * 24 * 60 * 60
_NUMBER = re.compile(r"[1-9][0-9]{0,19}")


@dataclass(frozen=True)
class StravaWebhookConfig:
    # The last segment of the callback address. Never logged.
    path_secret: str | None = None
    # Sent back by Strava when the subscription is created.
    verify_token: str | None = None
    # Bicino's subscription; events without it are dropped.
    subscription_id: str | None = None

    @property
    def enabled(self) -> bool:
        return self.path_secret is not None

    @classmethod
    def from_environment(cls) -> StravaWebhookConfig:
        secret = os.environ.get("MAP_PLATFORM_STRAVA_WEBHOOK_PATH_SECRET", "").strip() or None
        token = os.environ.get("MAP_PLATFORM_STRAVA_WEBHOOK_VERIFY_TOKEN", "").strip() or None
        subscription = os.environ.get("MAP_PLATFORM_STRAVA_WEBHOOK_SUBSCRIPTION_ID", "").strip() or None
        if secret is not None and STRAVA_EVENT_SECRET_PATTERN.fullmatch(secret) is None:
            raise ValueError("MAP_PLATFORM_STRAVA_WEBHOOK_PATH_SECRET must be 32 to 128 URL-safe characters")
        if token is not None and STRAVA_EVENT_SECRET_PATTERN.fullmatch(token) is None:
            raise ValueError("MAP_PLATFORM_STRAVA_WEBHOOK_VERIFY_TOKEN must be 32 to 128 URL-safe characters")
        if subscription is not None and _NUMBER.fullmatch(subscription) is None:
            raise ValueError("MAP_PLATFORM_STRAVA_WEBHOOK_SUBSCRIPTION_ID must be a number")
        if (token is not None or subscription is not None) and secret is None:
            raise ValueError("Strava webhook settings need MAP_PLATFORM_STRAVA_WEBHOOK_PATH_SECRET")
        return cls(path_secret=secret, verify_token=token, subscription_id=subscription)

    def matches_path(self, value: str) -> bool:
        return self.path_secret is not None and hmac.compare_digest(
            value.encode("utf-8", "surrogatepass"), self.path_secret.encode(),
        )


class StravaEventService:
    def __init__(self, settler: StravaRideSettler, config: StravaWebhookConfig):
        self.settler = settler
        self.rides = settler.rides
        self.store = settler.rides.store
        self.config = config
        self._clock = settler._clock

    # The callback

    def verify_subscription(self, mode: str | None, token: str | None, challenge: str | None) -> dict:
        """Strava's check when the subscription is created."""
        if (
            mode != "subscribe" or challenge is None or len(challenge) > 256
            or self.config.verify_token is None or token is None
            or not hmac.compare_digest(token.encode("utf-8", "surrogatepass"),
                                       self.config.verify_token.encode())
        ):
            raise StravaIntegrationError("strava_route_unavailable", status_code=403)
        return {"hub.challenge": challenge}

    def receive(self, body: bytes) -> None:
        """Take one event. Always answered quickly; at most a row is queued."""
        event = _event(body)
        if (
            event is None or self.config.subscription_id is None
            or event["subscription_id"] != self.config.subscription_id
        ):
            return
        grant_id = self.store.athlete_grant_id(event["owner_id"])
        record = None if grant_id is None else self.store.connection(grant_id)
        if record is None or record.authorization_id is None:
            return
        authorization_id = record.authorization_id
        now = self._clock()
        with self.rides._immediate() as connection:
            if event["object_type"] == "athlete":
                if event["deauthorized"]:
                    budget = connection.execute(
                        "SELECT deauthorization_checked_at FROM strava_event_budget WHERE authorization_id = ?",
                        (authorization_id,),
                    ).fetchone()
                    checked = None if budget is None else budget["deauthorization_checked_at"]
                    due = now if checked is None else max(
                        now, float(checked) + STRAVA_DEAUTHORIZATION_CHECK_SECONDS,
                    )
                    _queue(connection, authorization_id, "deauthorized", None, now, due=due)
                return
            activity_id = event["object_id"]
            if event["aspect_type"] == "create":
                # Only a rider who allows activity reading can have one read.
                if (
                    set(record.bundle.granted_scopes) & _ACTIVITY_READ_SCOPES
                    and _rides_to_settle(connection, authorization_id, now)
                ):
                    _queue(connection, authorization_id, "create", activity_id, now)
                return
            if event["aspect_type"] != "delete":
                return
            # Hiding a link early does no harm: the claim it names goes now.
            claimed = connection.execute(
                """
                SELECT ride_id, state FROM strava_rides
                WHERE authorization_id = ? AND activity_id = ?
                  AND state IN ('onStrava', 'otherActivity')
                """,
                (authorization_id, activity_id),
            ).fetchall()
            for ride in claimed:
                if ride["state"] == "otherActivity":
                    # Nothing to check and nothing to renew: the claim ends.
                    connection.execute(
                        """
                        UPDATE strava_rides
                        SET activity_id = NULL, activity_confirmed_at = NULL,
                            strava_ids_given_at = NULL, updated_at = ?
                        WHERE ride_id = ?
                        """,
                        (now, ride["ride_id"]),
                    )
                else:
                    connection.execute(
                        "UPDATE strava_rides SET activity_confirmed_at = NULL, updated_at = ? WHERE ride_id = ?",
                        (now, ride["ride_id"]),
                    )
            if any(ride["state"] == "onStrava" for ride in claimed):
                _queue(connection, authorization_id, "delete", activity_id, now)

    # The rider's rides section

    def request_looks(self, authorization_id: str) -> int:
        """Mark the newest rides whose claim is older than an hour for a look."""
        now = self._clock()
        with self.rides._immediate() as connection:
            rides = connection.execute(
                """
                SELECT ride_id FROM strava_rides
                WHERE authorization_id = ?
                  AND (
                      (state = 'onStrava' AND activity_id IS NOT NULL
                       AND COALESCE(activity_confirmed_at, 0) <= ?)
                      OR (state = 'couldNotConfirm' AND last_send_at > ?)
                  )
                  AND COALESCE(looked_at, 0) <= ?
                ORDER BY ended_at DESC, ride_id
                LIMIT ?
                """,
                (
                    authorization_id, now - STRAVA_LOOK_INTERVAL_SECONDS,
                    now - STRAVA_LOOK_WINDOW_SECONDS, now - STRAVA_LOOK_INTERVAL_SECONDS,
                    STRAVA_LOOK_RIDES,
                ),
            ).fetchall()
            for ride in rides:
                connection.execute(
                    "UPDATE strava_rides SET look_requested_at = ? WHERE ride_id = ?",
                    (now, ride["ride_id"]),
                )
        return len(rides)

    # In the settle pass

    def handle_events(self, client: StravaClient, counts: dict[str, int]) -> None:
        now = self._clock()
        with self.rides._immediate() as connection:
            connection.execute(
                "DELETE FROM strava_events WHERE received_at <= ? OR attempts >= ?",
                (now - STRAVA_EVENT_RETENTION_SECONDS, STRAVA_EVENT_ATTEMPTS),
            )
            events = connection.execute(
                "SELECT * FROM strava_events WHERE next_attempt_at <= ? ORDER BY event_id LIMIT ?",
                (now, STRAVA_EVENTS_PER_PASS),
            ).fetchall()
        for event in events:
            done = self._handle(client, event, counts)
            with self.rides._immediate() as connection:
                if done:
                    connection.execute("DELETE FROM strava_events WHERE event_id = ?", (event["event_id"],))
                else:
                    connection.execute(
                        """
                        UPDATE strava_events SET attempts = attempts + 1, next_attempt_at = ?
                        WHERE event_id = ?
                        """,
                        (self._clock() + STRAVA_EVENT_RETRY_SECONDS, event["event_id"]),
                    )

    def _handle(self, client: StravaClient, event: sqlite3.Row, counts: dict[str, int]) -> bool:
        """Whether the event is dealt with; False tries it again later."""
        settler = self.settler
        record = settler._connection(event["authorization_id"])
        if record is None:
            return True
        if event["kind"] == "deauthorized":
            # Counts once Strava refuses the refresh token, which deletes
            # everything held for the rider. A passing error asks again.
            # Strava is asked at most once a quarter hour for one rider.
            with self.rides._immediate() as connection:
                _budget(connection, event["authorization_id"], self._clock())
                connection.execute(
                    """
                    UPDATE strava_event_budget SET deauthorization_checked_at = ?
                    WHERE authorization_id = ?
                    """,
                    (self._clock(), event["authorization_id"]),
                )
            integration = settler.integration
            try:
                with self.store.serialize_provider_mutations():
                    integration._read_or_refresh_connection(
                        record.installation_id, refresh_margin_seconds=10 * 365 * 24 * 60 * 60,
                    )
            except StravaIntegrationError as error:
                return error.code == "strava_not_connected"
            return True
        activity_id = str(event["activity_id"])
        if event["kind"] == "create":
            now = self._clock()
            with self.rides._immediate() as connection:
                candidates = _rides_to_settle(connection, event["authorization_id"], now)
            if not candidates or not set(record.bundle.granted_scopes) & _ACTIVITY_READ_SCOPES:
                return True
            if not self._take_event_read(event["authorization_id"]):
                return True
            with self._refund_unless_read(event["authorization_id"]):
                settler._take_read(counts)
            try:
                answer = client.activity_identity(activity_id, record.bundle.access_token)
            except StravaClientError:
                return False
            settler._observe(answer.limits, answer.status_code)
            if answer.status_code == 429:
                raise _Stop
            if answer.status_code == 401:
                settler._check_token(record)
                return False
            if answer.activity is None:
                # Not there, or not ours to read: the scheduled reads go on.
                return answer.status_code in (403, 404)
            for item in candidates:
                if item.matches(answer.activity):
                    settler._settle_from_elsewhere(item, activity_id)
                    break
            return True
        # An event is a reason to check the current claim, never proof.
        with self.rides._immediate() as connection:
            ride = connection.execute(
                """
                SELECT ride_id FROM strava_rides
                WHERE authorization_id = ? AND activity_id = ? AND state = 'onStrava'
                """,
                (event["authorization_id"], activity_id),
            ).fetchone()
        if ride is None:
            return True
        return self._look_at(client, record, ride["ride_id"], counts, deleted_activity=activity_id)

    def _take_event_read(self, authorization_id: str) -> bool:
        """Whether events may still cost this rider a read today."""
        with self.rides._immediate() as connection:
            budget = _budget(connection, authorization_id, self._clock())
            if int(budget["reads"]) >= STRAVA_EVENT_READS_PER_DAY:
                return False
            connection.execute(
                "UPDATE strava_event_budget SET reads = reads + 1 WHERE authorization_id = ?",
                (authorization_id,),
            )
        return True

    @contextmanager
    def _refund_unless_read(self, authorization_id: str) -> Iterator[None]:
        """Give the rider's event read back when the pass stops before Strava
        answers: a held window must not use up a day's events unread."""
        try:
            yield
        except _Stop:
            with self.rides._immediate() as connection:
                connection.execute(
                    """
                    UPDATE strava_event_budget SET reads = MAX(reads - 1, 0)
                    WHERE authorization_id = ?
                    """,
                    (authorization_id,),
                )
            raise

    def do_looks(self, client: StravaClient, counts: dict[str, int]) -> None:
        with self.rides._immediate() as connection:
            rides = connection.execute(
                """
                SELECT ride_id, authorization_id FROM strava_rides
                WHERE look_requested_at IS NOT NULL
                ORDER BY look_requested_at, ended_at DESC
                """,
            ).fetchall()
        for ride in rides:
            if counts["reads"] >= self.settler.maximum_reads_per_pass:
                return
            record = self.settler._connection(ride["authorization_id"])
            done = record is None or self._look_at(client, record, ride["ride_id"], counts)
            with self.rides._immediate() as connection:
                connection.execute(
                    """
                    UPDATE strava_rides SET look_requested_at = NULL,
                        looked_at = CASE WHEN ? THEN ? ELSE looked_at END
                    WHERE ride_id = ?
                    """,
                    (done, self._clock(), ride["ride_id"]),
                )

    def _look_at(
        self, client: StravaClient, record, ride_id: str, counts: dict[str, int],
        *, deleted_activity: str | None = None,
    ) -> bool:
        """Only the upload known to have created a claim can prove its deletion."""
        settler = self.settler
        with self.rides._immediate() as connection:
            row = connection.execute(
                """
                SELECT strava_rides.*,
                       (SELECT upload_id FROM strava_ride_sends
                        WHERE ride_id = strava_rides.ride_id AND status_gone = 0
                          AND (strava_rides.state != 'onStrava' OR send_id = strava_rides.confirmed_send_id)
                        ORDER BY attempt DESC LIMIT 1) AS upload_id,
                       (SELECT send_id FROM strava_ride_sends
                        WHERE ride_id = strava_rides.ride_id
                        ORDER BY attempt DESC LIMIT 1) AS send_id
                FROM strava_rides WHERE ride_id = ?
                """,
                (ride_id,),
            ).fetchone()
            if row is None or row["state"] not in ("onStrava", "couldNotConfirm"):
                return True
            upload_ids = frozenset(
                str(value[0]) for value in connection.execute(
                    "SELECT upload_id FROM strava_ride_sends WHERE ride_id = ? AND upload_id IS NOT NULL",
                    (ride_id,),
                )
            )
        state = row["state"]
        if deleted_activity is not None and (state != "onStrava" or row["activity_id"] != deleted_activity):
            return True

        def take_read() -> bool:
            if deleted_activity is None:
                settler._take_read(counts)
            else:
                if not self._take_event_read(row["authorization_id"]):
                    return False
                with self._refund_unless_read(row["authorization_id"]):
                    settler._take_read(counts)
            return True

        if row["upload_id"] is not None:
            if not take_read():
                return True
            try:
                answer = client.upload_status(row["upload_id"], record.bundle.access_token)
            except StravaClientError:
                return False
            settler._observe(answer.limits, answer.status_code)
            outcome = classify("status", answer.status_code, answer.body)
            if outcome.outcome == "rateLimited":
                raise _Stop
            if outcome.outcome == "tokenRefused":
                settler._check_token(record)
                return False
            if outcome.outcome == "onStrava" and outcome.activity_id is not None:
                if row["activity_id"] is None or row["activity_id"] == outcome.activity_id:
                    return self._confirm(row, outcome.activity_id)
            if outcome.outcome == "deletedOnStrava":
                return self._deleted(row)
            if outcome.outcome in ("readAgain", "unclear"):
                return False
            if state != "onStrava":
                return True
        if state == "onStrava" and row["activity_id"] is not None:
            # Duplicate and list confirmations, pre-migration rows and unavailable
            # statuses require the actual activity, with full visibility.
            if "activity:read_all" not in record.bundle.granted_scopes or not take_read():
                return True
            try:
                answer = client.activity_identity(row["activity_id"], record.bundle.access_token)
            except StravaClientError:
                return False
            settler._observe(answer.limits, answer.status_code)
            if answer.status_code == 429:
                raise _Stop
            if answer.status_code == 401:
                settler._check_token(record)
                return False
            if answer.status_code == 404:
                return self._deleted(row)
            if answer.status_code == 200 and answer.activity and answer.activity.activity_id == row["activity_id"]:
                return self._confirm(row, row["activity_id"])
            return answer.status_code == 403
        if state == "couldNotConfirm":
            item = _Work(
                ride_id=ride_id, send_id=row["send_id"], authorization_id=row["authorization_id"],
                external_id=row["external_id"], started_at=float(row["started_at"]),
                ended_at=float(row["ended_at"]), granted_at=0.0, upload_id=None, status_reads=0,
                list_reads=0, status_gone=True, retries=0, duplicate_of=None, activity_id=None,
                prior_state=state, prior_reason=None, upload_ids=upload_ids,
            )
            if not set(record.bundle.granted_scopes) & {"activity:read", "activity:read_all"}:
                return True
            found = settler._search(client, record, item, counts)
            if isinstance(found, StravaActivityIdentity) and found.activity_id is not None:
                return self._confirm(row, found.activity_id)
            return found is None
        return True

    @staticmethod
    def _same_claim(connection: sqlite3.Connection, observed: sqlite3.Row) -> bool:
        current = connection.execute(
            """
            SELECT state, activity_id, activity_confirmed_at, confirmed_send_id,
                   (SELECT send_id FROM strava_ride_sends WHERE ride_id = strava_rides.ride_id
                    ORDER BY attempt DESC LIMIT 1) AS send_id
            FROM strava_rides WHERE ride_id = ?
            """,
            (observed["ride_id"],),
        ).fetchone()
        return current is not None and all(current[key] == observed[key] for key in current.keys())

    def _confirm(self, observed: sqlite3.Row, activity_id: str) -> bool:
        """Strava confirmed the ride's activity: the claim holds 24 hours again."""
        now = self._clock()
        with self.rides._immediate() as connection:
            if not self._same_claim(connection, observed):
                return True
            # Strava's number keeps the seven days from when it was first
            # given; a number new to the ride starts them now.
            same = observed["activity_id"] == activity_id and observed["strava_ids_given_at"] is not None
            self.rides._set(
                connection, observed["ride_id"], now, state="onStrava", reason=None, activity_id=activity_id,
                activity_confirmed_at=now, settled_at=now,
                strava_ids_given_at=observed["strava_ids_given_at"] if same else now,
                confirmed_send_id=observed["confirmed_send_id"] if same else None,
            )
        return True

    def _deleted(self, observed: sqlite3.Row) -> bool:
        now = self._clock()
        ride_id = observed["ride_id"]
        with self.rides._immediate() as connection:
            if not self._same_claim(connection, observed):
                return True
            self.rides._forget_strava_ids(connection, ride_id)
            self.rides._set(connection, ride_id, now, state="deletedOnStrava", reason=None,
                            settled_at=now)
        return True


def _rides_to_settle(connection: sqlite3.Connection, authorization_id: str, now: float) -> list[_Work]:
    """The rider's rides a create event could settle: being confirmed, or
    "Couldn't confirm" from a send within the last seven days."""
    rows = connection.execute(
        """
        SELECT strava_rides.*, (
            SELECT send_id FROM strava_ride_sends WHERE ride_id = strava_rides.ride_id
            ORDER BY attempt DESC LIMIT 1
        ) AS send_id
        FROM strava_rides
        WHERE authorization_id = ?
          AND (state = 'confirming' OR (state = 'couldNotConfirm' AND last_send_at > ?))
        """,
        (authorization_id, now - STRAVA_LOOK_WINDOW_SECONDS),
    ).fetchall()
    items = []
    for row in rows:
        upload_ids = frozenset(
            str(value[0]) for value in connection.execute(
                "SELECT upload_id FROM strava_ride_sends WHERE ride_id = ? AND upload_id IS NOT NULL",
                (row["ride_id"],),
            )
        )
        items.append(_Work(
            ride_id=row["ride_id"], send_id=row["send_id"], authorization_id=authorization_id,
            external_id=row["external_id"], started_at=float(row["started_at"]),
            ended_at=float(row["ended_at"]), granted_at=0.0, upload_id=None, status_reads=0,
            list_reads=0, status_gone=False, retries=0, duplicate_of=row["duplicate_of"],
            activity_id=row["activity_id"], prior_state=row["state"], prior_reason=None,
            upload_ids=upload_ids,
        ))
    return items


def _queue(
    connection: sqlite3.Connection, authorization_id: str, kind: str,
    activity_id: str | None, now: float, *, due: float | None = None,
) -> None:
    """Queue one event: the same event again, or one past a rider's or the
    server's bound, is dropped (the scheduled reads still settle the rides)."""
    connection.execute(
        """
        INSERT OR IGNORE INTO strava_events(
            authorization_id, kind, activity_id, received_at, next_attempt_at
        )
        SELECT ?, ?, ?, ?, ?
        WHERE (SELECT COUNT(*) FROM strava_events WHERE authorization_id = ?) < ?
          AND (SELECT COUNT(*) FROM strava_events) < ?
        """,
        (
            authorization_id, kind, activity_id, now, now if due is None else due,
            authorization_id, STRAVA_EVENTS_PER_AUTHORIZATION, STRAVA_EVENTS_QUEUED,
        ),
    )


def _budget(connection: sqlite3.Connection, authorization_id: str, now: float) -> sqlite3.Row:
    """The rider's event budget row, its day counter started afresh at UTC midnight."""
    day_end = _window_end("day", now)
    connection.execute(
        """
        INSERT INTO strava_event_budget(authorization_id, day_end, reads) VALUES (?, ?, 0)
        ON CONFLICT(authorization_id) DO UPDATE SET
            reads = CASE WHEN day_end = excluded.day_end THEN reads ELSE 0 END,
            day_end = excluded.day_end
        """,
        (authorization_id, day_end),
    )
    return connection.execute(
        "SELECT * FROM strava_event_budget WHERE authorization_id = ?", (authorization_id,),
    ).fetchone()


def _event(body: bytes) -> dict | None:
    """The fields of an event this server acts on, or None."""
    if len(body) > STRAVA_EVENT_MAXIMUM_BYTES:
        return None
    try:
        document = json.loads(body.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        return None
    if not isinstance(document, dict):
        return None
    object_type = document.get("object_type")
    aspect_type = document.get("aspect_type")
    numbers = {}
    for name in ("object_id", "owner_id", "subscription_id"):
        value = document.get(name)
        if isinstance(value, bool) or not isinstance(value, int) or not 0 < value < 10**20:
            return None
        numbers[name] = str(value)
    if object_type not in ("activity", "athlete") or aspect_type not in ("create", "update", "delete"):
        return None
    updates = document.get("updates")
    deauthorized = (
        object_type == "athlete" and aspect_type == "update" and isinstance(updates, dict)
        and str(updates.get("authorized", "")).lower() == "false"
    )
    return {
        "object_type": object_type,
        "aspect_type": aspect_type,
        "deauthorized": deauthorized,
        **numbers,
    }
