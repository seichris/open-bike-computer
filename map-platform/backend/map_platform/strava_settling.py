"""The server settles every ride a phone sent to Strava.

Only positive evidence settles a ride: Strava naming the ride's own upload or
activity. A search that finds nothing proves nothing, and nothing is ever sent
again because one came back empty. The job reads, in order of need:

- the upload status of the ride's last send, 1, 5, 15 and 30 minutes after it
  and then hourly for three days;
- the athlete's activities around the ride, at 3 minutes, 30 minutes, 2 hours
  and 6 hours, when the send has no upload ID or its status answers 404, and
  once after three days of status reads without a final answer;
- the activity a duplicate answer names, once.

When the reads are used up the ride is "Couldn't confirm". The job keeps to a
fifth of Strava's read limit in each window, stops on a 429 until its window
ends, and pauses every rider's sends while Strava's own numbers show a full
window. Strava's answers are compared and thrown away; only Bicino's codes and,
for seven days, Strava's IDs are kept.

Every Strava call runs outside the database's write lock. Its result is applied
only if the ride and its send are still where the job found them.
"""

from __future__ import annotations

import sqlite3
from dataclasses import dataclass
from typing import Callable

from .strava_client import (
    StravaActivityIdentity,
    StravaClient,
    StravaClientError,
    StravaLimitHeaders,
    StravaUsage,
)
from .strava_integrations import StravaConnectionRecord, StravaIntegrationError
from .strava_outcomes import classify
from .strava_rides import StravaRideService, _window_end

STATUS_READ_AFTER = (60, 300, 900, 1800) + tuple(hour * 3600 for hour in range(1, 73))
LIST_READ_AFTER = (180, 1800, 7200, 21600)
# How far around the ride the list read looks. A hidden start time comes back
# as midnight, so the window is wide.
LIST_BEFORE_START_SECONDS = 48 * 60 * 60
LIST_AFTER_END_SECONDS = 24 * 60 * 60
RETRY_SECONDS = 5 * 60
# A read that keeps failing is tried this often, doubling from five minutes
# (about five hours in all), then the ride is "Couldn't confirm".
MAXIMUM_RETRIES = 6
# Strava's default read limits, until an answer names the app's own.
DEFAULT_READ_LIMITS = (100, 1_000)
SETTLE_SHARE = 5
MAXIMUM_READS_PER_PASS = 20
STRAVA_ID_RETENTION_SECONDS = 7 * 24 * 60 * 60
STRAVA_CLAIM_SECONDS = 24 * 60 * 60
STRAVA_RIDE_RETENTION_SECONDS = 180 * 24 * 60 * 60
_ACTIVITY_READ_SCOPES = frozenset({"activity:read", "activity:read_all"})


class _Stop(Exception):
    """Strava's limits or the read budget end this pass."""


class _PromptShareUsed(_Stop):
    """Webhook events and looks used their part of the reads: the scheduled
    reads go on without them."""


@dataclass(frozen=True)
class _Work:
    ride_id: str
    send_id: str
    authorization_id: str
    external_id: str
    started_at: float
    ended_at: float
    granted_at: float
    upload_id: str | None
    status_reads: int
    list_reads: int
    status_gone: bool
    retries: int
    duplicate_of: str | None
    activity_id: str | None
    prior_state: str
    prior_reason: str | None
    upload_ids: frozenset[str]

    @property
    def uuid(self) -> str:
        return self.external_id.removeprefix("bicino-").lower()

    def matches(self, activity: StravaActivityIdentity) -> bool:
        if activity.upload_id is not None and activity.upload_id in self.upload_ids:
            return True
        return activity.external_id is not None and self.uuid in activity.external_id.lower()


class StravaRideSettler:
    def __init__(
        self,
        rides: StravaRideService,
        *,
        clock: Callable[[], float] | None = None,
        maximum_reads_per_pass: int = MAXIMUM_READS_PER_PASS,
    ):
        self.rides = rides
        self.integration = rides.integration
        self._clock = clock or rides._clock
        self.maximum_reads_per_pass = maximum_reads_per_pass
        # Reads prompted by events and looks take at most half of the share,
        # so a flood of them can never stop the scheduled reads.
        self._prompted = False

    # The pass

    def settle(
        self,
        *,
        before: tuple[Callable[[StravaClient, dict[str, int]], None], ...] = (),
        after: tuple[Callable[[StravaClient, dict[str, int]], None], ...] = (),
    ) -> dict[str, int]:
        """One pass over the rides being confirmed. Safe to run often.

        ``before`` runs ahead of the scheduled reads (webhook events, which
        settle rides with one read); ``after`` runs behind them (the looks a
        rider's open rides section asked for). All share the read budget."""
        client = self.integration.client
        counts = {"reads": 0, "settled": 0}
        if client is None or not self.integration.config.enabled:
            return counts
        counts["prompted"] = 0
        # Grants run out whatever Strava's limits say: close them first.
        with self.rides._immediate() as connection:
            self.rides._close_expired_sends(connection, now=self._clock())
        try:
            for step in before:
                self._prompted_step(step, client, counts)
            now = self._clock()
            with self.rides._immediate() as connection:
                self.rides._close_expired_sends(connection, now=now)
                work = self._due_work(connection, now)
            for item in work:
                if counts["reads"] >= self.maximum_reads_per_pass:
                    break
                settled = self._settle_one(client, item, counts)
                counts["settled"] += int(settled)
            for step in after:
                self._prompted_step(step, client, counts)
            self._usage_check(client, counts)
        except _Stop:
            pass
        counts.pop("prompted", None)
        return counts

    def _due_work(self, connection: sqlite3.Connection, now: float) -> list[_Work]:
        rows = connection.execute(
            """
            SELECT strava_rides.*, sends.send_id, sends.granted_at, sends.upload_id,
                   sends.status_reads, sends.list_reads, sends.status_gone, sends.next_read_at,
                   sends.retries,
                   sends.prior_state, sends.prior_reason
            FROM strava_rides
            JOIN strava_ride_sends AS sends ON sends.ride_id = strava_rides.ride_id
            WHERE strava_rides.state = 'confirming'
              AND sends.open = 0
              AND sends.attempt = (
                  SELECT MAX(attempt) FROM strava_ride_sends WHERE ride_id = strava_rides.ride_id
              )
            """
        ).fetchall()
        due = []
        for row in rows:
            upload_ids = frozenset(
                str(value[0]) for value in connection.execute(
                    "SELECT upload_id FROM strava_ride_sends WHERE ride_id = ? AND upload_id IS NOT NULL",
                    (row["ride_id"],),
                )
            )
            item = _Work(
                ride_id=row["ride_id"], send_id=row["send_id"],
                authorization_id=row["authorization_id"], external_id=row["external_id"],
                started_at=float(row["started_at"]), ended_at=float(row["ended_at"]),
                granted_at=float(row["granted_at"]), upload_id=row["upload_id"],
                status_reads=int(row["status_reads"]), list_reads=int(row["list_reads"]),
                status_gone=bool(row["status_gone"]), retries=int(row["retries"]),
                duplicate_of=row["duplicate_of"],
                activity_id=row["activity_id"], prior_state=row["prior_state"],
                prior_reason=row["prior_reason"], upload_ids=upload_ids,
            )
            due_at = self._due_at(item, row["next_read_at"])
            if due_at > now and self._lists_only(item) and not self._may_list(item):
                # No upload ID and no permission to look: nothing to wait for.
                due_at = 0.0
            if due_at <= now:
                due.append((due_at, item))
        due.sort(key=lambda pair: (pair[0], pair[1].ride_id))
        return [item for _, item in due]

    @staticmethod
    def _due_at(item: _Work, next_read_at: float | None) -> float:
        if next_read_at is not None:
            return float(next_read_at)
        if item.duplicate_of is not None:
            return 0.0
        if item.upload_id is not None and not item.status_gone:
            if item.status_reads < len(STATUS_READ_AFTER):
                return item.granted_at + STATUS_READ_AFTER[item.status_reads]
            return 0.0  # the one list read after the status reads, then the end
        if item.list_reads < len(LIST_READ_AFTER):
            return item.granted_at + LIST_READ_AFTER[item.list_reads]
        return 0.0

    @staticmethod
    def _lists_only(item: _Work) -> bool:
        return item.duplicate_of is None and (item.upload_id is None or item.status_gone)

    def _may_list(self, item: _Work) -> bool:
        grant_id = self.rides.store.active_grant_for_authorization(item.authorization_id)
        record = None if grant_id is None else self.rides.store.connection(grant_id)
        return record is not None and bool(set(record.bundle.granted_scopes) & _ACTIVITY_READ_SCOPES)

    def _settle_one(self, client: StravaClient, item: _Work, counts: dict[str, int]) -> bool:
        record = self._connection(item.authorization_id)
        if record is None:
            return False
        scopes = set(record.bundle.granted_scopes)
        may_list = bool(scopes & _ACTIVITY_READ_SCOPES)
        if item.duplicate_of is not None:
            return self._settle_duplicate(client, record, item, may_list, scopes, counts)
        if item.upload_id is not None and not item.status_gone:
            if item.status_reads < len(STATUS_READ_AFTER):
                return self._read_status(client, record, item, counts)
            if item.list_reads == 0 and may_list:
                return self._read_list(client, record, item, counts, final=True)
            return self._apply(item, lambda c, now: self._could_not_confirm(c, item, now))
        if not may_list or item.list_reads >= len(LIST_READ_AFTER):
            # No upload ID and no way to look: nothing can settle it.
            return self._apply(item, lambda c, now: self._could_not_confirm(c, item, now))
        return self._read_list(client, record, item, counts, final=False)

    # Reads

    def _read_status(
        self, client: StravaClient, record: StravaConnectionRecord, item: _Work,
        counts: dict[str, int],
    ) -> bool:
        assert item.upload_id is not None
        self._take_read(counts)
        try:
            answer = client.upload_status(item.upload_id, record.bundle.access_token)
        except StravaClientError:
            return self._count_slot(item, "status")
        self._observe(answer.limits, answer.status_code)
        outcome = classify("status", answer.status_code, answer.body)
        name = outcome.outcome
        if name == "rateLimited":
            raise _Stop
        if name == "onStrava":
            return self._apply(
                item, lambda c, now: self._on_strava(c, item, outcome.activity_id, now, by_status=True),
            )
        if name == "deletedOnStrava":
            return self._apply(item, lambda c, now: self._deleted(c, item, now))
        if name == "duplicate":
            return self._apply(
                item, lambda c, now: self._mark_duplicate(c, item, outcome.activity_id, now),
            )
        if name == "fileUnreadable":
            return self._apply(item, lambda c, now: self._not_sent(c, item, "fileUnreadable", now))
        if name == "noAnswerForUpload":
            return self._apply(item, lambda c, now: self._set_send(c, item, now, status_gone=1))
        if name == "tokenRefused":
            self._check_token(record)
        # Still being confirmed, an answer the table does not know, a passing
        # error: the next read in the schedule asks again.
        return self._count_slot(item, "status")

    def _read_list(
        self, client: StravaClient, record: StravaConnectionRecord, item: _Work,
        counts: dict[str, int], *, final: bool,
    ) -> bool:
        found = self._search(client, record, item, counts)
        if found is _PASSING:
            return self._retry(item) if final else self._count_slot(item, "list")
        if isinstance(found, StravaActivityIdentity) and found.activity_id is not None:
            return self._apply(
                item, lambda c, now: self._on_strava(c, item, found.activity_id, now),
            )
        if final or item.list_reads + 1 >= len(LIST_READ_AFTER):
            return self._apply(item, lambda c, now: self._could_not_confirm(c, item, now))
        return self._count_slot(item, "list")

    def _search(
        self, client: StravaClient, record: StravaConnectionRecord, item: _Work,
        counts: dict[str, int],
    ) -> StravaActivityIdentity | None | object:
        """The rider's activity that is this ride, None, or _PASSING."""
        after = max(0, int(item.started_at - LIST_BEFORE_START_SECONDS))
        before = int(item.ended_at + LIST_AFTER_END_SECONDS)
        page = 1
        while True:
            self._take_read(counts)
            try:
                answer = client.athlete_activities(
                    record.bundle.access_token, after=after, before=before, page=page,
                )
            except StravaClientError:
                return _PASSING
            self._observe(answer.limits, answer.status_code)
            if answer.status_code == 429:
                raise _Stop
            if answer.status_code in (401, 403):
                self._check_token(record)
                return _PASSING
            if not 200 <= answer.status_code < 300:
                return _PASSING
            for activity in answer.activities:
                if item.matches(activity):
                    return activity
            if not answer.has_more:
                return None
            page += 1
            if page > 10:
                return None

    def _settle_duplicate(
        self, client: StravaClient, record: StravaConnectionRecord, item: _Work,
        may_list: bool, scopes: set[str], counts: dict[str, int],
    ) -> bool:
        number = item.duplicate_of
        if number == "unknown":
            if item.activity_id is not None:
                return self._apply(
                    item, lambda c, now: self._on_strava(c, item, item.activity_id, now),
                )
            if not may_list:
                return self._apply(item, lambda c, now: self._other_activity(c, item, None, now))
            found = self._search(client, record, item, counts)
            if found is _PASSING:
                return self._retry(item)
            if isinstance(found, StravaActivityIdentity) and found.activity_id is not None:
                return self._apply(
                    item, lambda c, now: self._on_strava(c, item, found.activity_id, now),
                )
            return self._apply(item, lambda c, now: self._other_activity(c, item, None, now))
        assert number is not None
        if number == item.activity_id:
            return self._apply(item, lambda c, now: self._on_strava(c, item, number, now))
        if not scopes & _ACTIVITY_READ_SCOPES:
            # The rider allows no activity reading: N may not be read.
            return self._apply(item, lambda c, now: self._other_activity(c, item, number, now))
        self._take_read(counts)
        try:
            answer = client.activity_identity(number, record.bundle.access_token)
        except StravaClientError:
            return self._retry(item)
        self._observe(answer.limits, answer.status_code)
        if answer.status_code == 429:
            raise _Stop
        if answer.status_code == 401:
            self._check_token(record)
            return self._retry(item)
        if answer.activity is not None:
            if item.matches(answer.activity):
                return self._apply(item, lambda c, now: self._on_strava(c, item, number, now))
            return self._apply(item, lambda c, now: self._other_activity(c, item, number, now))
        if answer.status_code == 404 and "activity:read_all" in scopes:
            # The rider may read every activity, so "not there" means N is
            # deleted and Strava's check has not let go of it yet.
            return self._apply(
                item, lambda c, now: self._not_sent(c, item, "earlierActivityStillDeleting", now),
            )
        if answer.status_code in (403, 404):
            return self._apply(item, lambda c, now: self._other_activity(c, item, number, now))
        return self._retry(item)

    # Applying results

    def _apply(self, item: _Work, change: Callable[[sqlite3.Connection, float], None]) -> bool:
        """Apply one result if the ride and its send are where they were."""
        now = self._clock()
        with self.rides._immediate() as connection:
            row = connection.execute(
                """
                SELECT strava_rides.state, strava_rides.duplicate_of, sends.status_reads,
                       sends.list_reads, sends.status_gone, sends.open, sends.upload_id,
                       (SELECT MAX(attempt) FROM strava_ride_sends
                        WHERE ride_id = strava_rides.ride_id) = sends.attempt AS latest
                FROM strava_rides JOIN strava_ride_sends AS sends USING (ride_id)
                WHERE strava_rides.ride_id = ? AND sends.send_id = ?
                """,
                (item.ride_id, item.send_id),
            ).fetchone()
            if (
                row is None or row["state"] != "confirming" or row["open"] or not row["latest"]
                or row["duplicate_of"] != item.duplicate_of
                or row["status_reads"] != item.status_reads
                or row["list_reads"] != item.list_reads
                or bool(row["status_gone"]) != item.status_gone
                or row["upload_id"] != item.upload_id
            ):
                return False
            change(connection, now)
            state = connection.execute(
                "SELECT state FROM strava_rides WHERE ride_id = ?", (item.ride_id,),
            ).fetchone()
        return state is not None and state[0] != "confirming"

    def _settle_from_elsewhere(self, item: _Work, activity_id: str) -> bool:
        """Strava named this ride's activity outside the schedule (a create
        event): settle it unless a send is in flight or it moved on."""
        now = self._clock()
        with self.rides._immediate() as connection:
            row = connection.execute(
                """
                SELECT state, EXISTS (
                    SELECT 1 FROM strava_ride_sends WHERE ride_id = strava_rides.ride_id AND open = 1
                ) AS sending
                FROM strava_rides WHERE ride_id = ?
                """,
                (item.ride_id,),
            ).fetchone()
            if row is None or row["sending"] or row["state"] not in ("confirming", "couldNotConfirm"):
                return False
            self._on_strava(connection, item, activity_id, now)
        return True

    def _count_slot(self, item: _Work, kind: str) -> bool:
        now = self._clock()

        def change(connection: sqlite3.Connection, _: float) -> None:
            if kind == "status":
                done = sum(1 for after in STATUS_READ_AFTER if item.granted_at + after <= now)
                self._set_send(connection, item, now,
                               status_reads=max(item.status_reads + 1, done), next_read_at=None)
            else:
                done = sum(1 for after in LIST_READ_AFTER if item.granted_at + after <= now)
                self._set_send(connection, item, now,
                               list_reads=max(item.list_reads + 1, done), next_read_at=None)

        return self._apply(item, change)

    def _retry(self, item: _Work) -> bool:
        """A read that did not answer: try again later, a bounded number of
        times, then the ride is "Couldn't confirm"."""
        if item.retries + 1 >= MAXIMUM_RETRIES:
            return self._apply(item, lambda c, now: self._could_not_confirm(c, item, now))
        return self._apply(
            item,
            lambda c, now: self._set_send(
                c, item, now, retries=item.retries + 1,
                next_read_at=now + RETRY_SECONDS * 2 ** item.retries,
            ),
        )

    def _set_send(self, connection: sqlite3.Connection, item: _Work, now: float, **values) -> None:
        columns = ", ".join(f"{name} = ?" for name in values)
        connection.execute(
            f"UPDATE strava_ride_sends SET {columns} WHERE send_id = ?",
            (*values.values(), item.send_id),
        )

    def _on_strava(
        self, connection: sqlite3.Connection, item: _Work, activity_id: str | None, now: float,
        *, by_status: bool = False,
    ) -> None:
        StravaRideService._set(
            connection, item.ride_id, now, confirmed_send_id=item.send_id if by_status else None,
            state="onStrava", reason=None,
            activity_id=activity_id, activity_confirmed_at=now, duplicate_of=None,
            settled_at=now,
            strava_ids_given_at=self._ids_given_at(connection, item, now, activity_id),
        )

    def _deleted(self, connection: sqlite3.Connection, item: _Work, now: float) -> None:
        StravaRideService._forget_strava_ids(connection, item.ride_id)
        StravaRideService._set(
            connection, item.ride_id, now, state="deletedOnStrava", reason=None, settled_at=now,
        )

    def _mark_duplicate(
        self, connection: sqlite3.Connection, item: _Work, number: str | None, now: float,
    ) -> None:
        if number is not None and number == item.activity_id:
            self._on_strava(connection, item, number, now)
            return
        StravaRideService._set(
            connection, item.ride_id, now, duplicate_of=number or "unknown",
            strava_ids_given_at=self._ids_given_at(connection, item, now, number),
        )
        self._set_send(connection, item, now, next_read_at=None)

    def _other_activity(
        self, connection: sqlite3.Connection, item: _Work, number: str | None, now: float,
    ) -> None:
        """"Strava already has an activity at this time", with a link to it if
        its number is known. Never sent again by itself."""
        StravaRideService._set(
            connection, item.ride_id, now, state="otherActivity", reason=None,
            activity_id=number, activity_confirmed_at=now if number else None,
            duplicate_of=None, settled_at=now,
            strava_ids_given_at=self._ids_given_at(connection, item, now, number) if number else None,
        )

    def _not_sent(
        self, connection: sqlite3.Connection, item: _Work, reason: str, now: float,
    ) -> None:
        if item.prior_state == "couldNotConfirm":
            # An earlier send is still unclear: this send's answer does not
            # say that one failed.
            StravaRideService._set(
                connection, item.ride_id, now, state="couldNotConfirm",
                reason=item.prior_reason, duplicate_of=None,
            )
            return
        StravaRideService._forget_strava_ids(connection, item.ride_id)
        StravaRideService._set(
            connection, item.ride_id, now, state="notSent", reason=reason, settled_at=now,
        )

    def _could_not_confirm(self, connection: sqlite3.Connection, item: _Work, now: float) -> None:
        StravaRideService._set(
            connection, item.ride_id, now, state="couldNotConfirm", reason=None,
            duplicate_of=None,
        )

    @staticmethod
    def _ids_given_at(
        connection: sqlite3.Connection, item: _Work, now: float, number: str | None,
    ) -> float | None:
        """When Strava gave the number the ride holds: now for a new number,
        unchanged for the one it holds already."""
        row = connection.execute(
            "SELECT activity_id, duplicate_of, strava_ids_given_at FROM strava_rides WHERE ride_id = ?",
            (item.ride_id,),
        ).fetchone()
        if number is None:
            return None if row is None else row["strava_ids_given_at"]
        if row is not None and row["strava_ids_given_at"] is not None and number in (
            row["activity_id"], row["duplicate_of"],
        ):
            return float(row["strava_ids_given_at"])
        return now

    # Tokens

    def _connection(self, authorization_id: str) -> StravaConnectionRecord | None:
        grant_id = self.rides.store.active_grant_for_authorization(authorization_id)
        if grant_id is None:
            return None
        try:
            return self.integration._usable_connection(grant_id)
        except StravaIntegrationError:
            # Not connected any more, or Strava cannot refresh now: the ride
            # waits, and goes with its authorization if that ended.
            return None

    def _check_token(self, record: StravaConnectionRecord) -> None:
        """Strava refused the token on one of the server's reads: ask whether
        the connection stands. The ride's state stays unless it was revoked."""
        try:
            if record.authorization_id is not None:
                self.rides._check_connection(record.installation_id, record.authorization_id, record.token_revision)
        except StravaIntegrationError:
            pass

    # Strava's limits

    def _prompted_step(
        self,
        step: Callable[[StravaClient, dict[str, int]], None],
        client: StravaClient,
        counts: dict[str, int],
    ) -> None:
        self._prompted = True
        try:
            step(client, counts)
        except _PromptShareUsed:
            pass
        finally:
            self._prompted = False

    def _take_read(self, counts: dict[str, int]) -> None:
        """Count one read against the settle job's share, or stop the pass."""
        if counts["reads"] >= self.maximum_reads_per_pass:
            raise _Stop
        prompted = self._prompted
        if prompted and counts.get("prompted", 0) >= max(1, self.maximum_reads_per_pass // 2):
            raise _PromptShareUsed
        now = self._clock()
        with self.rides._immediate() as connection:
            if (
                self.rides._hold(connection, "app", now) is not None
                or self.rides._hold(connection, "read", now) is not None
            ):
                raise _Stop
            quarter_limit, day_limit = DEFAULT_READ_LIMITS
            row = connection.execute(
                "SELECT quarter_hour_limit, day_limit FROM strava_usage WHERE kind = 'read'",
            ).fetchone()
            if row is not None:
                quarter_limit, day_limit = int(row[0]), int(row[1])
            windows = (
                ("quarterHour", max(1, quarter_limit // SETTLE_SHARE)),
                ("day", max(1, day_limit // SETTLE_SHARE)),
            )
            keys = []
            for window, share in windows:
                end = _window_end(window, now)
                key = f"{window}:{int(end)}"
                used = connection.execute(
                    "SELECT reads FROM strava_read_counts WHERE window = ?", (key,),
                ).fetchone()
                if used is not None and int(used[0]) >= share:
                    raise _Stop
                keys.append((key, end))
                if prompted:
                    prompted_key = f"prompted:{key}"
                    used = connection.execute(
                        "SELECT reads FROM strava_read_counts WHERE window = ?", (prompted_key,),
                    ).fetchone()
                    if used is not None and int(used[0]) >= max(1, share // 2):
                        raise _PromptShareUsed
                    keys.append((prompted_key, end))
            for key, end in keys:
                connection.execute(
                    """
                    INSERT INTO strava_read_counts(window, reads, window_end) VALUES (?, 1, ?)
                    ON CONFLICT(window) DO UPDATE SET reads = reads + 1
                    """,
                    (key, end),
                )
        counts["reads"] += 1
        if prompted:
            counts["prompted"] = counts.get("prompted", 0) + 1

    def _observe(self, limits: StravaLimitHeaders, status_code: int) -> None:
        """Keep Strava's numbers and hold whatever window they show full."""
        now = self._clock()
        with self.rides._immediate() as connection:
            for kind, usage in (("overall", limits.overall), ("read", limits.read)):
                if usage is None:
                    continue
                connection.execute(
                    """
                    INSERT INTO strava_usage(kind, quarter_hour_limit, day_limit,
                        quarter_hour_usage, day_usage, observed_at)
                    VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(kind) DO UPDATE SET
                        quarter_hour_limit = excluded.quarter_hour_limit,
                        day_limit = excluded.day_limit,
                        quarter_hour_usage = excluded.quarter_hour_usage,
                        day_usage = excluded.day_usage,
                        observed_at = excluded.observed_at
                    """,
                    (kind, usage.quarter_hour_limit, usage.day_limit,
                     usage.quarter_hour_usage, usage.day_usage, now),
                )
                until = _full_window_end(usage, now)
                if until is not None:
                    # A full overall window pauses every rider's sends; a full
                    # read window only the server's reads.
                    _hold(connection, "app" if kind == "overall" else "read", until)
            if status_code == 429 and _full_window_end(limits.overall, now) is None \
                    and _full_window_end(limits.read, now) is None:
                # A 429 without numbers that say which window: wait a quarter hour.
                _hold(connection, "read", _window_end("quarterHour", now))

    def _usage_check(self, client: StravaClient, counts: dict[str, int]) -> None:
        """A phone reported a 429: look at Strava's numbers on the server's own
        next call, with one extra read at most when the pass made none."""
        with self.rides._immediate() as connection:
            rows = connection.execute(
                "SELECT authorization_id, requested_at FROM strava_usage_checks ORDER BY requested_at",
            ).fetchall()
        if not rows:
            return
        if counts["reads"] == 0:
            for row in rows:
                record = self._connection(str(row[0]))
                if record is None:
                    continue
                self._take_read(counts)
                try:
                    limits, status_code = client.athlete_limits(record.bundle.access_token)
                except StravaClientError:
                    return
                self._observe(limits, status_code)
                break
        # The numbers were looked at: the checks asked before are done.
        with self.rides._immediate() as connection:
            connection.execute(
                "DELETE FROM strava_usage_checks WHERE requested_at <= ?",
                (max(float(row[1]) for row in rows),),
            )

    # Retention

    def prune(self) -> dict[str, int]:
        """Strava's IDs go seven days after Strava gave them; a claim about
        another activity drops its number when it runs out; a ride's row goes
        180 days after it was settled or last sent."""
        now = self._clock()
        with self.rides._immediate() as connection:
            self.rides._close_expired_sends(connection, now=now)
            cutoff = now - STRAVA_ID_RETENTION_SECONDS
            forgotten_uploads = connection.execute(
                """
                UPDATE strava_ride_sends SET upload_id = NULL, upload_id_given_at = NULL
                WHERE upload_id IS NOT NULL
                  AND COALESCE(upload_id_given_at, reported_at, granted_at) <= ?
                """,
                (cutoff,),
            ).rowcount
            expired = connection.execute(
                "SELECT ride_id FROM strava_rides WHERE strava_ids_given_at <= ?", (cutoff,),
            ).fetchall()
            connection.execute(
                """
                UPDATE strava_rides
                SET activity_id = NULL, activity_confirmed_at = NULL, duplicate_of = NULL,
                    strava_ids_given_at = NULL, updated_at = ?
                WHERE strava_ids_given_at <= ?
                """,
                (now, cutoff),
            )
            # Settling is long over a week after the last send.
            connection.execute(
                """
                UPDATE strava_rides SET state = 'couldNotConfirm', reason = NULL,
                    duplicate_of = NULL, updated_at = ?
                WHERE state = 'confirming' AND COALESCE(last_send_at, created_at) <= ?
                  AND NOT EXISTS (
                      SELECT 1 FROM strava_ride_sends
                      WHERE ride_id = strava_rides.ride_id AND open = 1
                  )
                """,
                (now, cutoff),
            )
            dropped_claims = connection.execute(
                """
                UPDATE strava_rides
                SET activity_id = NULL, activity_confirmed_at = NULL, strava_ids_given_at = NULL,
                    updated_at = ?
                WHERE state = 'otherActivity' AND activity_confirmed_at <= ?
                """,
                (now, now - STRAVA_CLAIM_SECONDS),
            ).rowcount
            removed = connection.execute(
                """
                DELETE FROM strava_rides
                WHERE MAX(created_at, COALESCE(settled_at, 0), COALESCE(last_send_at, 0)) <= ?
                  AND NOT EXISTS (
                      SELECT 1 FROM strava_ride_sends
                      WHERE ride_id = strava_rides.ride_id AND open = 1
                  )
                """,
                (now - STRAVA_RIDE_RETENTION_SECONDS,),
            ).rowcount
            connection.execute("DELETE FROM strava_read_counts WHERE window_end <= ?", (now,))
            connection.execute("DELETE FROM strava_limit_holds WHERE until <= ?", (now,))
        return {
            "forgottenStravaIds": len(expired) + forgotten_uploads,
            "droppedOtherActivityClaims": dropped_claims,
            "removedRides": removed,
        }


_PASSING = object()


def _full_window_end(usage: StravaUsage | None, now: float) -> float | None:
    if usage is None:
        return None
    if usage.day_usage >= usage.day_limit:
        return _window_end("day", now)
    if usage.quarter_hour_usage >= usage.quarter_hour_limit:
        return _window_end("quarterHour", now)
    return None


def _hold(connection: sqlite3.Connection, scope: str, until: float) -> None:
    connection.execute(
        """
        INSERT INTO strava_limit_holds(scope, until) VALUES (?, ?)
        ON CONFLICT(scope) DO UPDATE SET until = MAX(until, excluded.until)
        """,
        (scope, until),
    )

