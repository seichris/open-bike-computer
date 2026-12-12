import json
import sqlite3
import unittest

from map_platform.strava_client import (
    StravaActivityAnswer,
    StravaActivityIdentity,
    StravaActivityPage,
    StravaClientError,
    StravaLimitHeaders,
    StravaUploadAnswer,
    StravaUsage,
)
from map_platform.strava_integrations import StravaIntegrationStore
from map_platform.strava_rides import StravaRideReport, StravaSendBudget
from map_platform.strava_settling import (
    LIST_READ_AFTER,
    STATUS_READ_AFTER,
    StravaRideSettler,
)
from test_strava_rides import DAY, OTHER_WORKOUT, PHONE, RECORD, WORKOUT, StravaRideTests

NO_LIMITS = StravaLimitHeaders()
READY = b'{"id": 9007199254740995, "id_str": "9007199254740995", "activity_id": 31, "status": "Your activity is ready.", "error": null}'
WAITING = b'{"id": 9007199254740995, "id_str": "9007199254740995", "activity_id": null, "status": "Your activity is still being processed.", "error": null}'
DELETED = b'{"id": 9007199254740995, "activity_id": null, "status": "The created activity has been deleted.", "error": null}'


def duplicate(number):
    return json.dumps({
        "id": 9007199254740995, "activity_id": None, "status": "There was an error processing your activity.",
        "error": f"activity.tcx duplicate of <a href='/activities/{number}' target='_blank'>Evening Ride</a>",
    }).encode()


class SettlingClient:
    """Answers for the settle job's reads, queued per kind."""

    def __init__(self, base):
        self.base = base
        self.statuses = []
        self.activities = {}
        self.pages = []
        self.calls = []

    def __getattr__(self, name):
        return getattr(self.base, name)

    def upload_status(self, upload_id, access_token):
        self.calls.append(("status", upload_id))
        answer = self.statuses.pop(0) if self.statuses else (200, WAITING, NO_LIMITS)
        if isinstance(answer, Exception):
            raise answer
        status, body, limits = answer
        return StravaUploadAnswer(status, body, limits)

    def activity_identity(self, activity_id, access_token):
        self.calls.append(("activity", activity_id))
        status, activity = self.activities.get(activity_id, (404, None))
        return StravaActivityAnswer(status, activity, NO_LIMITS)

    def athlete_activities(self, access_token, *, after, before, page):
        self.calls.append(("list", after, before, page))
        if self.pages:
            answer = self.pages.pop(0)
            if isinstance(answer, Exception):
                raise answer
            return answer
        return StravaActivityPage(200, (), False, NO_LIMITS)

    def athlete_limits(self, access_token):
        self.calls.append(("limits",))
        return StravaLimitHeaders(overall=StravaUsage(200, 2000, 200, 900)), 200


class StravaSettlingTests(StravaRideTests):
    def setUp(self):
        super().setUp()
        self.reads = SettlingClient(self.client)
        self.integration.client = self.reads
        self.settler = StravaRideSettler(self.rides)

    # Helpers

    def sent(self, outcome="beingConfirmed", **values):
        authorization = self.connect(PHONE)
        grant = self.ask(PHONE, authorization)
        if outcome == "beingConfirmed":
            values.setdefault("upload_id", "9007199254740995")
        self.report(PHONE, grant, outcome, **values)
        self.granted_at = self.clock()
        return authorization, grant

    def at(self, seconds):
        self.clock.value = self.granted_at + seconds
        return self.settler.settle()

    def state(self):
        with sqlite3.connect(self.store.path) as connection:
            connection.row_factory = sqlite3.Row
            return dict(connection.execute("SELECT * FROM strava_rides").fetchone())

    def kinds(self):
        return [call[0] for call in self.reads.calls]

    # Upload status

    def test_status_reads_follow_the_schedule_and_settle_on_the_activity(self):
        self.sent()
        self.at(59)
        self.assertEqual(self.reads.calls, [])
        self.at(60)
        self.assertEqual(self.kinds(), ["status"])
        self.at(299)
        self.assertEqual(self.kinds(), ["status"])
        self.reads.statuses.append((200, READY, NO_LIMITS))
        self.assertEqual(self.at(300), {"reads": 1, "settled": 1})
        ride = self.state()
        self.assertEqual((ride["state"], ride["activity_id"]), ("onStrava", "31"))
        self.at(900)
        self.assertEqual(len(self.reads.calls), 2)

    def test_missed_slots_cost_one_read(self):
        self.sent()
        self.at(5 * 3600 + 10)
        self.assertEqual(self.kinds(), ["status"])
        self.at(5 * 3600 + 20)
        self.assertEqual(self.kinds(), ["status"])
        self.at(6 * 3600)
        self.assertEqual(self.kinds(), ["status", "status"])

    def test_a_deleted_answer_drops_stravas_ids(self):
        self.sent()
        self.reads.statuses.append((200, DELETED, NO_LIMITS))
        self.at(60)
        ride = self.state()
        self.assertEqual(ride["state"], "deletedOnStrava")
        self.assertIsNone(ride["strava_ids_given_at"])
        with sqlite3.connect(self.store.path) as connection:
            self.assertEqual(
                connection.execute("SELECT upload_id FROM strava_ride_sends").fetchone(), (None,),
            )

    def test_three_days_without_an_answer_then_one_list_read_then_could_not_confirm(self):
        self.sent()
        for after in STATUS_READ_AFTER:
            self.at(after)
        self.assertEqual(self.kinds().count("status"), len(STATUS_READ_AFTER))
        self.assertEqual(self.state()["state"], "confirming")
        self.at(STATUS_READ_AFTER[-1] + 30)
        self.assertEqual(self.kinds()[-1], "list")
        self.assertEqual(self.state()["state"], "couldNotConfirm")
        # It is never sent again by itself.
        authorization = self.integration.connection_status(PHONE)["authorization"]["id"]
        self.assertEqual(self.ask(PHONE, authorization)["answer"], "couldNotConfirm")

    def test_a_404_hands_over_to_the_list_read(self):
        self.sent()
        self.reads.statuses.append((404, b'{"message": "Record Not Found"}', NO_LIMITS))
        self.at(60)
        self.assertEqual(self.state()["state"], "confirming")
        self.reads.pages.append(StravaActivityPage(200, (
            StravaActivityIdentity("77", "garmin_push_1", "1"),
            StravaActivityIdentity("78", "bicino-" + WORKOUT.upper() + ".tcx", None),
        ), False, NO_LIMITS))
        self.at(180)
        ride = self.state()
        self.assertEqual((ride["state"], ride["activity_id"]), ("onStrava", "78"))

    def test_a_server_error_or_lost_connection_waits_for_the_next_read(self):
        self.sent()
        self.reads.statuses.append((503, b"", NO_LIMITS))
        self.reads.statuses.append(StravaClientError("strava_temporarily_unavailable", status_code=503))
        self.at(60)
        self.at(300)
        self.assertEqual(self.state()["state"], "confirming")
        self.reads.statuses.append((200, READY, NO_LIMITS))
        self.at(900)
        self.assertEqual(self.state()["state"], "onStrava")

    def test_a_refused_token_on_a_read_checks_the_connection_and_keeps_the_state(self):
        self.sent()
        self.reads.statuses.append((401, b'{"message": "Authorization Error"}', NO_LIMITS))
        refreshes = self.client.refresh_count
        self.at(60)
        self.assertEqual(self.client.refresh_count, refreshes + 1)
        self.assertEqual(self.state()["state"], "confirming")

        self.reads.statuses.append((401, b"{}", NO_LIMITS))
        self.client.refresh_error = StravaClientError("strava_token_rejected", status_code=400)
        self.at(300)
        self.assertEqual(self.ride_rows(), 0)

    # No upload ID

    def test_an_unclear_send_is_settled_only_by_a_match(self):
        self.sent("unclear")
        self.at(179)
        self.assertEqual(self.reads.calls, [])
        self.at(180)
        call = self.reads.calls[0]
        self.assertEqual(call[0], "list")
        ride = self.state()
        self.assertEqual(call[1], int(ride["started_at"] - 48 * 3600))
        self.assertEqual(call[2], int(ride["ended_at"] + 24 * 3600))
        for after in LIST_READ_AFTER[1:]:
            self.at(after)
        self.assertEqual(self.kinds(), ["list"] * len(LIST_READ_AFTER))
        self.assertEqual(self.state()["state"], "couldNotConfirm")

    def test_a_list_read_follows_every_page(self):
        self.sent("unclear")
        other = StravaActivityIdentity("1", "other", "2")
        self.reads.pages.append(StravaActivityPage(200, (other,) * 200, True, NO_LIMITS))
        self.reads.pages.append(StravaActivityPage(200, (
            StravaActivityIdentity("90", None, None),
            StravaActivityIdentity("91", "BICINO-" + WORKOUT.upper(), None),
        ), False, NO_LIMITS))
        self.at(180)
        self.assertEqual([call[3] for call in self.reads.calls], [1, 2])
        self.assertEqual(self.state()["activity_id"], "91")

    def test_a_rider_without_activity_reading_cannot_be_confirmed(self):
        authorization = self.connect(PHONE, scope="read,activity:write")
        grant = self.ask(PHONE, authorization)
        self.report(PHONE, grant, "unclear")
        self.clock.value += 1
        self.settler.settle()
        self.assertEqual(self.reads.calls, [])
        self.assertEqual(self.state()["state"], "couldNotConfirm")

    def test_a_grant_without_a_report_is_settled_like_an_unclear_send(self):
        authorization = self.connect(PHONE)
        self.ask(PHONE, authorization)
        self.granted_at = self.clock()
        self.reads.pages.append(StravaActivityPage(200, (
            StravaActivityIdentity("5", "bicino-" + WORKOUT, None),
        ), False, NO_LIMITS))
        self.at(6 * 3600)
        self.assertEqual(self.state()["state"], "onStrava")

    # The duplicate rule

    def test_a_duplicate_of_the_rides_own_activity_is_on_strava(self):
        self.sent()
        self.reads.activities["4242"] = (200, StravaActivityIdentity(
            "4242", "bicino-" + WORKOUT + ".tcx", "1",
        ))
        self.reads.statuses.append((200, duplicate(4242), NO_LIMITS))
        self.at(60)
        self.assertEqual(self.state()["duplicate_of"], "4242")
        self.at(61)
        ride = self.state()
        self.assertEqual((ride["state"], ride["activity_id"]), ("onStrava", "4242"))
        self.assertEqual(self.kinds(), ["status", "activity"])

    def test_a_duplicate_of_another_activity_is_a_claim_never_sent_again(self):
        self.sent("duplicate", activity_id="4242")
        self.reads.activities["4242"] = (200, StravaActivityIdentity("4242", "garmin_1", "8"))
        self.at(1)
        ride = self.state()
        self.assertEqual((ride["state"], ride["activity_id"]), ("otherActivity", "4242"))
        authorization = self.integration.connection_status(PHONE)["authorization"]["id"]
        answer = self.ask(PHONE, authorization)
        self.assertEqual(answer["answer"], "otherActivityOnStrava")
        self.assertEqual(answer["claim"]["activityId"], "4242")
        # The claim runs out after a day and its number is dropped.
        self.clock.value += DAY
        self.settler.prune()
        answer = self.ask(PHONE, authorization)
        self.assertNotIn("claim", answer)
        self.assertIsNone(self.state()["activity_id"])
        self.assertEqual(self.ask(PHONE, authorization, rider_asked=True)["answer"], "grant")

    def test_a_duplicate_strava_says_is_not_there(self):
        for scope, expected in (
            ("read,read_all,activity:read,activity:read_all,activity:write", "notSent"),
            ("read,activity:read,activity:write", "otherActivity"),
        ):
            with self.subTest(scope=scope):
                with sqlite3.connect(self.store.path) as connection:
                    connection.execute("PRAGMA foreign_keys=ON")
                    connection.execute("DELETE FROM strava_rides")
                authorization = self.connect(PHONE, scope=scope)
                grant = self.ask(PHONE, authorization, rider_asked=True)
                self.report(PHONE, grant, "duplicate", activity_id="4242")
                self.clock.value += 1
                self.settler.settle()
                ride = self.state()
                self.assertEqual(ride["state"], expected)
                if expected == "notSent":
                    self.assertEqual(ride["reason"], "earlierActivityStillDeleting")
                    self.assertIsNone(ride["activity_id"])
                else:
                    self.assertEqual(ride["activity_id"], "4242")

    def test_a_duplicate_without_a_number_looks_once(self):
        self.sent("duplicate")
        self.at(1)
        ride = self.state()
        self.assertEqual((ride["state"], ride["activity_id"]), ("otherActivity", None))
        self.assertEqual(self.kinds(), ["list"])

    def test_a_passing_error_on_the_duplicate_read_tries_again(self):
        self.sent("duplicate", activity_id="4242")
        self.reads.activities["4242"] = (503, None)
        self.at(1)
        self.assertEqual(self.state()["state"], "confirming")
        self.at(2)
        self.assertEqual(self.kinds(), ["activity"])
        self.reads.activities["4242"] = (200, StravaActivityIdentity("4242", None, "9007199254740995"))
        with sqlite3.connect(self.store.path) as connection:
            connection.execute("UPDATE strava_ride_sends SET upload_id = '9007199254740995'")
        self.at(301)
        self.assertEqual(self.state()["state"], "onStrava")

    def test_a_resent_ride_is_never_settled_by_the_other_activity(self):
        # S1: the other activity's number is dropped when the rider sends again.
        for answer in (duplicate(4242), b'{"id": 777, "activity_id": null, "error": "activity.tcx duplicate of an existing activity"}'):
            with self.subTest(answer=answer[:40]):
                with sqlite3.connect(self.store.path) as connection:
                    connection.execute("PRAGMA foreign_keys=ON")
                    connection.execute("DELETE FROM strava_rides")
                self.reads.calls.clear()
                authorization, _ = self.sent("duplicate", activity_id="4242")
                self.reads.activities["4242"] = (200, StravaActivityIdentity("4242", "garmin_1", "8"))
                self.at(1)
                self.assertEqual(self.state()["state"], "otherActivity")
                self.clock.value += DAY + 60
                grant = self.ask(PHONE, authorization, rider_asked=True)
                self.assertIsNone(self.state()["activity_id"])
                self.report(PHONE, grant, "beingConfirmed", upload_id="777")
                self.granted_at = self.clock()
                self.reads.statuses.append((200, answer, NO_LIMITS))
                self.at(60)
                self.at(61)
                ride = self.state()
                self.assertEqual(ride["state"], "otherActivity")
                self.assertNotEqual(ride["state"], "onStrava")

    def test_a_duplicate_read_that_keeps_failing_is_bounded(self):
        # S2: a rider who allows no activity reading gets the claim at once;
        # a read that keeps failing backs off and ends in "Couldn't confirm".
        authorization = self.connect(PHONE, scope="read,activity:write")
        grant = self.ask(PHONE, authorization)
        self.report(PHONE, grant, "duplicate", activity_id="4242")
        self.clock.value += 1
        self.settler.settle()
        ride = self.state()
        self.assertEqual((ride["state"], ride["activity_id"]), ("otherActivity", "4242"))
        self.assertEqual(self.reads.calls, [])

        authorization = self.connect(PHONE)
        grant = self.ask(PHONE, authorization, workout=OTHER_WORKOUT, ended_ago=2 * DAY)
        self.report(PHONE, grant, "duplicate", activity_id="4343")
        self.reads.activities["4343"] = (401, None)
        start = self.clock()
        for step in range(1, 2 * 24 * 120):  # two days, every 30 s
            self.clock.value = start + 30 * step
            self.settler.settle()
        reads = sum(1 for call in self.reads.calls if call[0] == "activity")
        self.assertLessEqual(reads, 6)
        with sqlite3.connect(self.store.path) as connection:
            self.assertEqual(
                connection.execute(
                    "SELECT state FROM strava_rides WHERE external_id = ?", ("bicino-" + OTHER_WORKOUT,),
                ).fetchone(),
                ("couldNotConfirm",),
            )

    def test_a_resend_keeps_its_upload_id_for_its_own_seven_days(self):
        # S3: each upload ID goes by its own clock.
        authorization, _ = self.sent()
        start = self.granted_at
        for after in STATUS_READ_AFTER:
            self.at(after)
        self.at(STATUS_READ_AFTER[-1] + 30)
        self.assertEqual(self.state()["state"], "couldNotConfirm")
        self.clock.value = start + 6.5 * DAY
        grant = self.ask(PHONE, authorization, rider_asked=True)
        self.report(PHONE, grant, "beingConfirmed", upload_id="555")
        self.clock.value = start + 7 * DAY
        self.settler.prune()
        self.assertEqual(self.state()["state"], "confirming")
        with sqlite3.connect(self.store.path) as connection:
            self.assertEqual(
                connection.execute("SELECT attempt, upload_id FROM strava_ride_sends ORDER BY attempt").fetchall(),
                [(1, None), (2, "555")],
            )
        self.clock.value = start + 13.5 * DAY
        self.settler.prune()
        self.assertEqual(self.state()["state"], "couldNotConfirm")

    def test_upload_ids_from_before_their_clock_keep_their_seven_days(self):
        # A send stored before sends had their own ID clock.
        self.sent()
        with sqlite3.connect(self.store.path) as connection:
            connection.execute("UPDATE strava_ride_sends SET upload_id_given_at = NULL")
        StravaIntegrationStore(self.store.path, key_ring=self.ring, clock=self.clock)
        self.clock.value = self.granted_at + 3600
        self.settler.prune()
        with sqlite3.connect(self.store.path) as connection:
            self.assertEqual(
                connection.execute(
                    "SELECT upload_id, upload_id_given_at FROM strava_ride_sends"
                ).fetchone(),
                ("9007199254740995", self.granted_at),
            )
            # Without the backfill, the prune still counts from the report.
            connection.execute("UPDATE strava_ride_sends SET upload_id_given_at = NULL")
        self.settler.prune()
        with sqlite3.connect(self.store.path) as connection:
            self.assertEqual(
                connection.execute("SELECT upload_id FROM strava_ride_sends").fetchone()[0],
                "9007199254740995",
            )
        self.clock.value = self.granted_at + 7 * DAY + 1
        self.settler.prune()
        with sqlite3.connect(self.store.path) as connection:
            self.assertIsNone(
                connection.execute("SELECT upload_id FROM strava_ride_sends").fetchone()[0],
            )

    def test_a_usage_check_waits_through_a_hold(self):
        authorization = self.connect(PHONE)
        grant = self.ask(PHONE, authorization)
        self.report(PHONE, grant, "rateLimited")
        with sqlite3.connect(self.store.path) as connection:
            connection.execute(
                "INSERT INTO strava_limit_holds(scope, until) VALUES ('read', ?)", (self.clock() + 600,),
            )
        self.settler.settle()
        self.assertEqual(self.reads.calls, [])
        self.clock.value += 600
        self.settler.settle()
        self.assertEqual(self.kinds(), ["limits"])

    # Results that come too late

    def test_a_report_during_a_read_wins(self):
        authorization, grant = self.sent()
        original = self.reads.upload_status

        def report_meanwhile(upload_id, access_token):
            with sqlite3.connect(self.store.path) as connection:
                connection.execute("UPDATE strava_rides SET state = 'deletedOnStrava'")
            return original(upload_id, access_token)

        self.reads.upload_status = report_meanwhile
        self.reads.statuses.append((200, READY, NO_LIMITS))
        self.at(60)
        self.assertEqual(self.state()["state"], "deletedOnStrava")

    # Strava's limits

    def test_the_settle_job_keeps_to_a_fifth_of_the_read_window(self):
        authorization = self.connect(PHONE)
        quarter_start = (int(self.clock()) // 900 + 1) * 900
        # Room for 25 sends from one rider in one quarter hour.
        self.rides.budget = StravaSendBudget(quarter_hour=500, day=5_000)
        self.clock.value = quarter_start - 3 * 3600
        for index in range(25):
            workout = WORKOUT[:-2] + f"{index:02d}"
            grant = self.ask(PHONE, authorization, workout=workout, ended_ago=DAY + index * 7200)
            self.report(PHONE, grant, "beingConfirmed", upload_id=str(100 + index))
        self.clock.value = quarter_start + 1
        self.settler.settle()
        self.settler.settle()
        self.assertEqual(len(self.reads.calls), 20)  # 100 / 5
        self.clock.value = quarter_start + 900
        self.settler.settle()
        self.assertEqual(len(self.reads.calls), 25)

    def test_the_apps_own_read_limits_replace_the_default(self):
        self.sent()
        limits = StravaLimitHeaders(read=StravaUsage(50, 500, 3, 10))
        self.reads.statuses.append((200, WAITING, limits))
        self.at(60)
        with sqlite3.connect(self.store.path) as connection:
            self.assertEqual(
                connection.execute(
                    "SELECT quarter_hour_limit, day_limit FROM strava_usage WHERE kind = 'read'"
                ).fetchone(),
                (50, 500),
            )

    def test_a_full_overall_window_pauses_every_riders_sends(self):
        authorization, _ = self.sent()
        full = StravaLimitHeaders(overall=StravaUsage(200, 2000, 200, 700))
        self.reads.statuses.append((200, WAITING, full))
        self.at(60)
        quarter_end = (int(self.clock()) // 900 + 1) * 900
        waiting = self.ask(PHONE, authorization, workout=OTHER_WORKOUT)
        self.assertEqual(waiting["answer"], "waitUntil")
        self.clock.value = quarter_end
        self.assertEqual(self.ask(PHONE, authorization, workout=OTHER_WORKOUT)["answer"], "grant")

    def test_a_429_on_a_read_stops_the_job_until_its_window_ends(self):
        self.sent()
        daily = StravaLimitHeaders(read=StravaUsage(100, 1000, 20, 1000))
        self.reads.statuses.append((429, b'{"message": "Rate Limit Exceeded"}', daily))
        self.at(60)
        self.at(300)
        self.assertEqual(len(self.reads.calls), 1)
        authorization = self.integration.connection_status(PHONE)["authorization"]["id"]
        # A full read window holds no sends.
        self.assertEqual(self.ask(PHONE, authorization, workout=OTHER_WORKOUT)["answer"], "grant")
        self.clock.value = (int(self.clock()) // DAY + 1) * DAY
        self.settler.settle()
        # The ride's next status read; the other ride's grant ran out unreported
        # meanwhile and gets its list read.
        self.assertEqual(self.kinds(), ["status", "status", "list"])

    def test_a_phones_429_makes_the_server_look_at_the_numbers(self):
        authorization = self.connect(PHONE)
        grant = self.ask(PHONE, authorization)
        self.report(PHONE, grant, "rateLimited")
        self.settler.settle()
        self.assertEqual(self.kinds(), ["limits"])
        self.settler.settle()
        self.assertEqual(self.kinds(), ["limits"])
        # The answer showed the overall quarter hour full: every rider waits.
        self.assertEqual(
            self.ask(PHONE, authorization, workout=OTHER_WORKOUT)["answer"], "waitUntil",
        )

    # Retention

    def test_stravas_ids_go_after_seven_days_and_rows_after_180(self):
        self.sent("onStrava", activity_id="31")
        self.clock.value = self.granted_at + 7 * DAY - 1
        self.assertEqual(self.settler.prune()["forgottenStravaIds"], 0)
        self.clock.value += 1
        self.assertEqual(self.settler.prune()["forgottenStravaIds"], 1)
        ride = self.state()
        self.assertEqual((ride["state"], ride["activity_id"]), ("onStrava", None))
        authorization = self.integration.connection_status(PHONE)["authorization"]["id"]
        answer = self.ask(PHONE, authorization, rider_asked=True)
        self.assertEqual(answer["answer"], "alreadyOnStrava")
        self.assertNotIn("claim", answer)
        self.clock.value = self.granted_at + 180 * DAY - 1
        self.assertEqual(self.settler.prune()["removedRides"], 0)
        self.clock.value += 1
        self.assertEqual(self.settler.prune()["removedRides"], 1)

    def test_a_ride_sent_again_lives_180_days_from_that_send(self):
        authorization, grant = self.sent("deletedOnStrava")
        self.clock.value += 100 * DAY
        again = self.ask(PHONE, authorization, rider_asked=True, ended_ago=0)
        self.assertEqual(again["answer"], "grant")
        self.report(PHONE, again, "onStrava", activity_id="32")
        self.clock.value = self.granted_at + 180 * DAY + 1
        self.assertEqual(self.settler.prune()["removedRides"], 0)


class StravaClientReadTests(unittest.TestCase):
    def test_limit_headers_are_read_strictly(self):
        from map_platform.strava_client import limit_headers

        limits = limit_headers({
            "x-ratelimit-limit": "200,2000", "x-ratelimit-usage": "12, 340",
            "x-readratelimit-limit": "100,1000", "x-readratelimit-usage": "nope",
        })
        self.assertEqual(limits.overall, StravaUsage(200, 2000, 12, 340))
        self.assertIsNone(limits.read)
        self.assertEqual(limit_headers({"x-ratelimit-limit": "0,0", "x-ratelimit-usage": "1,1"}),
                         StravaLimitHeaders())

    def test_reads_keep_only_the_identity_of_an_activity(self):
        from map_platform.strava_client import StravaClient, StravaHTTPResponse

        class Transport:
            def __init__(self):
                self.urls = []

            def request(self, *, method, url, headers, body, timeout_seconds, maximum_body_bytes):
                self.urls.append(url)
                document = [{
                    "id": 1, "id_str": "9007199254740993", "name": "Morning Ride",
                    "external_id": "bicino-x.tcx", "upload_id": 2, "upload_id_str": "9007199254740995",
                    "map": {"summary_polyline": "abc"},
                }]
                return StravaHTTPResponse(
                    200, {"content-type": "application/json; charset=utf-8",
                          "x-readratelimit-limit": "100,1000", "x-readratelimit-usage": "1,2"},
                    json.dumps(document).encode(), url,
                )

        transport = Transport()
        client = StravaClient(
            client_id="1", client_secret="s", redirect_uri="https://example.test/callback",
            transport=transport,
        )
        page = client.athlete_activities("token", after=10, before=20, page=1)
        self.assertEqual(page.activities, (
            StravaActivityIdentity("9007199254740993", "bicino-x.tcx", "9007199254740995"),
        ))
        self.assertFalse(page.has_more)
        self.assertEqual(page.limits.read, StravaUsage(100, 1000, 1, 2))
        self.assertIn("after=10&before=20&page=1&per_page=200", transport.urls[0])
        for bad in ("0", "-1", "1/../2", "x"):
            with self.assertRaises(StravaClientError):
                client.upload_status(bad, "token")


del StravaRideTests  # its tests run in their own module


def load_tests(loader, standard_tests, pattern):
    """Only the tests written here; the ride tests this class inherits its
    helpers from run in their own module."""
    suite = unittest.TestSuite()
    for case in (StravaSettlingTests, StravaClientReadTests):
        for name in loader.getTestCaseNames(case):
            if name in case.__dict__:
                suite.addTest(case(name))
    return suite

if __name__ == "__main__":
    unittest.main()
