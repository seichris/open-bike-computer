import json
import logging
import sqlite3
import unittest

from map_platform.api import _StravaEventPathFilter
from map_platform.strava_client import StravaActivityIdentity, StravaActivityPage, StravaClientError
from map_platform.strava_events import StravaEventService, StravaWebhookConfig
from map_platform.strava_integrations import StravaIntegrationError
from test_strava_rides import DAY, OTHER_WORKOUT, PHONE, WORKOUT
from test_strava_settling import DELETED, NO_LIMITS, READY, StravaSettlingTests, duplicate

SECRET = "s" * 40
TOKEN = "t" * 40
SUBSCRIPTION = "120475"


def event(aspect="create", object_type="activity", object_id=31, owner=44, subscription=120475, **extra):
    return json.dumps({
        "aspect_type": aspect, "event_time": 1_900_000_000, "object_id": object_id,
        "object_type": object_type, "owner_id": owner, "subscription_id": subscription,
        "updates": extra.get("updates", {}),
    }).encode()


class StravaEventTests(StravaSettlingTests):
    def setUp(self):
        super().setUp()
        self.events = StravaEventService(
            self.settler,
            StravaWebhookConfig(path_secret=SECRET, verify_token=TOKEN, subscription_id=SUBSCRIPTION),
        )

    def settle(self):
        return self.settler.settle(before=(self.events.handle_events,), after=(self.events.do_looks,))

    def queued(self):
        with sqlite3.connect(self.store.path) as connection:
            return connection.execute("SELECT kind, activity_id FROM strava_events").fetchall()

    # The callback

    def test_the_subscription_check_answers_only_the_right_token(self):
        self.assertEqual(
            self.events.verify_subscription("subscribe", TOKEN, "15f7d1a91c1f40f8a748fd134752feb3"),
            {"hub.challenge": "15f7d1a91c1f40f8a748fd134752feb3"},
        )
        for mode, token in (("subscribe", "x" * 40), ("unsubscribe", TOKEN), ("subscribe", None)):
            with self.assertRaises(StravaIntegrationError):
                self.events.verify_subscription(mode, token, "challenge")
        self.assertTrue(self.events.config.matches_path(SECRET))
        self.assertFalse(self.events.config.matches_path(SECRET[:-1]))

    def test_events_that_concern_nothing_of_bicinos_are_dropped(self):
        self.sent()
        for body in (
            event(subscription=1),
            event(owner=99),
            event(aspect="update", updates={"title": "Messy"}),
            event(aspect="delete", object_id=55),
            b"not json",
            json.dumps({"object_id": "31"}).encode(),
        ):
            self.events.receive(body)
        self.assertEqual(self.queued(), [])

    def test_a_create_event_for_a_rider_with_nothing_to_settle_reads_nothing(self):
        authorization = self.connect(PHONE)
        grant = self.ask(PHONE, authorization)
        self.report(PHONE, grant, "onStrava", activity_id="5")
        self.events.receive(event())
        self.assertEqual(self.queued(), [])

    # Create events

    def test_a_create_event_settles_the_ride_it_matches_with_one_read(self):
        self.sent()
        self.reads.activities["31"] = (200, StravaActivityIdentity("31", "bicino-" + WORKOUT + ".tcx", None))
        self.events.receive(event())
        self.assertEqual(self.queued(), [("create", "31")])
        self.clock.value += 5
        self.settle()
        self.assertEqual(self.kinds(), ["activity"])
        ride = self.state()
        self.assertEqual((ride["state"], ride["activity_id"]), ("onStrava", "31"))
        self.assertEqual(self.queued(), [])

    def test_a_create_event_for_another_activity_settles_nothing(self):
        self.sent()
        self.reads.activities["31"] = (200, StravaActivityIdentity("31", "garmin_1", "7"))
        self.events.receive(event())
        self.clock.value += 5
        self.settle()
        self.assertEqual(self.state()["state"], "confirming")
        self.assertEqual(self.queued(), [])

    def test_good_news_reaches_a_ride_that_could_not_be_confirmed(self):
        self.sent("unclear")
        for after in (180, 1800, 7200, 21600):
            self.at(after)
        self.assertEqual(self.state()["state"], "couldNotConfirm")
        self.reads.activities["31"] = (200, StravaActivityIdentity("31", None, None))
        with sqlite3.connect(self.store.path) as connection:
            connection.execute("UPDATE strava_ride_sends SET upload_id = '9'")
        self.reads.activities["31"] = (200, StravaActivityIdentity("31", None, "9"))
        self.events.receive(event())
        self.settle()
        self.assertEqual(self.state()["state"], "onStrava")

    def test_a_passing_error_tries_the_event_again_then_drops_it(self):
        self.sent()
        self.events.receive(event())
        self.reads.activities["31"] = (503, None)
        for _ in range(3):
            self.settle()
            self.clock.value += 301
        self.assertEqual(self.kinds().count("activity"), 3)
        self.settle()
        self.assertEqual(self.queued(), [])

    # Delete events

    def test_a_delete_event_hides_the_link_at_once_and_the_upload_status_decides(self):
        authorization, _ = self.sent()
        self.reads.statuses.append((200, READY, NO_LIMITS))
        self.at(60)
        self.assertIn("claim", self.ask(PHONE, authorization, rider_asked=True))
        self.events.receive(event(aspect="delete"))
        answer = self.ask(PHONE, authorization, rider_asked=True)
        self.assertEqual(answer["answer"], "alreadyOnStrava")
        self.assertNotIn("claim", answer)
        self.reads.statuses.append((200, DELETED, NO_LIMITS))
        self.settle()
        self.assertEqual(self.state()["state"], "deletedOnStrava")

    def test_a_delete_event_strava_does_not_confirm_gives_the_link_back(self):
        authorization, _ = self.sent()
        self.reads.statuses.append((200, READY, NO_LIMITS))
        self.at(60)
        self.events.receive(event(aspect="delete"))
        self.reads.statuses.append((200, READY, NO_LIMITS))
        self.clock.value += 10
        self.settle()
        answer = self.ask(PHONE, authorization, rider_asked=True)
        self.assertEqual(answer["claim"]["confirmedSecondsAgo"], 0)

    def confirmed_duplicate(self):
        authorization, _ = self.sent()
        self.reads.statuses.append((200, duplicate("4242"), NO_LIMITS))
        self.reads.activities["4242"] = (200, StravaActivityIdentity("4242", "bicino-" + WORKOUT + ".tcx", "123"))
        self.at(60)
        self.at(61)
        self.assertEqual(self.state()["state"], "onStrava")
        self.reads.calls.clear()
        self.events.receive(event(aspect="delete", object_id=4242))
        return authorization

    def test_unavailable_creation_status_falls_back_to_current_activity(self):
        self.sent()
        self.reads.statuses.append((200, READY, NO_LIMITS))
        self.at(60)
        self.events.receive(event(aspect="delete"))
        self.reads.statuses.append((404, b"{}", NO_LIMITS))
        self.settle()
        self.assertEqual(self.kinds(), ["status", "status", "activity"])
        self.assertEqual(self.state()["state"], "deletedOnStrava")
        with sqlite3.connect(self.store.path) as connection:
            self.assertEqual(connection.execute("SELECT reads FROM strava_event_budget").fetchone(), (2,))

    def test_a_legacy_claim_can_be_renewed_without_trusting_an_old_upload(self):
        authorization, _ = self.sent()
        self.reads.statuses.append((200, READY, NO_LIMITS))
        self.at(60)
        with sqlite3.connect(self.store.path) as connection:
            connection.execute("UPDATE strava_rides SET confirmed_send_id = NULL")
        self.reads.activities["31"] = (200, StravaActivityIdentity("31", "bicino-" + WORKOUT, "1"))
        self.clock.value += 3600
        self.events.request_looks(authorization)
        self.settle()
        self.assertEqual(self.kinds(), ["status", "activity"])
        self.assertEqual(self.state()["activity_confirmed_at"], self.clock())

    def test_delete_of_own_duplicate_uses_claimed_activity_and_retries(self):
        authorization = self.confirmed_duplicate()
        self.reads.statuses.append((200, duplicate("4242"), NO_LIMITS))
        self.reads.activities["4242"] = (503, None)
        self.settle()
        self.assertTrue(self.queued())
        self.clock.value += 301
        self.reads.activities["4242"] = (404, None)
        self.settle()
        self.assertEqual(self.kinds(), ["activity", "activity"])
        self.assertEqual(self.ask(PHONE, authorization)["answer"], "deletedOnStrava")
        self.assertEqual(self.ask(PHONE, authorization, rider_asked=True)["answer"], "grant")

    def test_delete_of_still_present_duplicate_renews_claim(self):
        self.confirmed_duplicate()
        self.clock.value += 10
        self.settle()
        self.assertEqual(self.kinds(), ["activity"])
        self.assertEqual(self.state()["activity_confirmed_at"], self.clock())

    def test_partial_visibility_is_not_proof_of_deletion(self):
        self.confirmed_duplicate()
        self.connect(PHONE, scope="read,activity:read,activity:write")
        self.reads.activities["4242"] = (404, None)
        self.settle()
        self.assertEqual(self.kinds(), [])
        self.assertEqual(self.state()["state"], "onStrava")

    def test_a_list_match_ignores_the_unavailable_status_on_deletion(self):
        self.sent()
        self.reads.statuses.append((404, b'{"message":"Record Not Found"}', NO_LIMITS))
        self.at(60)
        self.reads.pages.append(StravaActivityPage(200, (
            StravaActivityIdentity("78", "bicino-" + WORKOUT + ".tcx", None),
        ), False, NO_LIMITS))
        self.at(180)
        self.assertEqual(self.state()["activity_id"], "78")
        self.events.receive(event(aspect="delete", object_id=78))
        self.settle()
        self.assertEqual(self.kinds(), ["status", "list", "activity"])
        self.assertEqual(self.state()["state"], "deletedOnStrava")

    def test_an_in_flight_lookup_cannot_delete_a_different_claim(self):
        self.confirmed_duplicate()
        original = self.reads.activity_identity

        def replace_claim(*args):
            with sqlite3.connect(self.store.path) as connection:
                connection.execute("UPDATE strava_rides SET activity_id = '900'")
            return original(*args)

        self.reads.activity_identity = replace_claim
        self.reads.activities["4242"] = (404, None)
        self.settle()
        self.assertEqual(self.state()["activity_id"], "900")

    def test_a_delete_event_ends_a_claim_about_another_activity(self):
        authorization, _ = self.sent("duplicate", activity_id="4242")
        self.reads.activities["4242"] = (200, StravaActivityIdentity("4242", "garmin_1", "8"))
        self.at(1)
        self.assertEqual(self.state()["state"], "otherActivity")
        self.events.receive(event(aspect="delete", object_id=4242))
        self.assertEqual(self.queued(), [])
        ride = self.state()
        self.assertEqual((ride["state"], ride["activity_id"]), ("otherActivity", None))
        answer = self.ask(PHONE, authorization)
        self.assertNotIn("claim", answer)

    # Revoked access

    def test_a_revoked_access_event_counts_once_strava_refuses_the_token(self):
        self.sent()
        self.events.receive(event(object_type="athlete", aspect="update", object_id=44,
                                  updates={"authorized": "false"}))
        self.assertEqual(self.queued(), [("deauthorized", None)])
        refreshes = self.client.refresh_count
        self.settle()
        # Strava still refreshes the token: the event changed nothing.
        self.assertEqual(self.client.refresh_count, refreshes + 1)
        self.assertEqual(self.ride_rows(), 1)
        self.assertEqual(self.queued(), [])

        self.events.receive(event(object_type="athlete", aspect="update", object_id=44,
                                  updates={"authorized": "false"}))
        self.client.refresh_error = StravaClientError("strava_token_rejected", status_code=400)
        # Strava is asked again for this rider only after a quarter hour.
        self.settle()
        self.assertEqual(self.ride_rows(), 1)
        self.clock.value += 15 * 60
        self.settle()
        self.assertEqual(self.ride_rows(), 0)
        ended = self.integration.connection_status(PHONE)
        self.assertFalse(ended["connected"])

    def test_a_revoked_access_event_that_cannot_be_checked_is_asked_again(self):
        self.sent()
        self.events.receive(event(object_type="athlete", aspect="update", object_id=44,
                                  updates={"authorized": "false"}))
        self.client.refresh_error = StravaClientError("strava_temporarily_unavailable", status_code=503)
        self.settle()
        self.assertEqual(self.queued(), [("deauthorized", None)])

    # Looks

    def test_looks_renew_old_claims_at_most_hourly_and_newest_first(self):
        authorization = self.connect(PHONE)
        for index in range(12):
            workout = WORKOUT[:-2] + f"{index:02d}"
            grant = self.ask(PHONE, authorization, workout=workout, ended_ago=DAY + index * 7200)
            self.report(PHONE, grant, "beingConfirmed", upload_id=str(100 + index))
            self.reads.statuses.append((200, READY, NO_LIMITS))
        self.clock.value += 60
        self.settler.settle()
        self.reads.calls.clear()
        self.assertEqual(self.events.request_looks(authorization), 0)  # confirmed just now
        self.clock.value += 3600
        self.assertEqual(self.events.request_looks(authorization), 10)
        for _ in range(10):
            self.reads.statuses.append((200, READY, NO_LIMITS))
        self.settle()
        self.assertEqual(sorted(call[1] for call in self.reads.calls),
                         sorted(str(100 + index) for index in range(10)))
        self.assertEqual(self.events.request_looks(authorization), 2)
        self.clock.value += 1800
        self.assertEqual(self.events.request_looks(authorization), 2)

    def test_a_look_finds_a_deletion(self):
        authorization, _ = self.sent()
        self.reads.statuses.append((200, READY, NO_LIMITS))
        self.at(60)
        self.clock.value += 3600
        self.events.request_looks(authorization)
        self.reads.statuses.append((200, DELETED, NO_LIMITS))
        self.settle()
        self.assertEqual(self.state()["state"], "deletedOnStrava")

    def test_events_go_with_the_authorization(self):
        self.sent()
        self.events.receive(event())
        self.integration.disconnect(PHONE)
        self.assertEqual(self.queued(), [])


    # Bounds on forged or repeated events

    def queued_count(self):
        with sqlite3.connect(self.store.path) as connection:
            return connection.execute("SELECT COUNT(*) FROM strava_events").fetchone()[0]

    def test_the_same_event_is_queued_once_and_a_rider_has_a_bound(self):
        self.sent()
        revoked = event(object_type="athlete", aspect="update", object_id=44, updates={"authorized": "false"})
        for _ in range(500):
            self.events.receive(revoked)
            self.events.receive(event())
        self.assertEqual(self.queued_count(), 2)
        for object_id in range(1000, 1100):
            self.events.receive(event(object_id=object_id))
        self.assertEqual(self.queued_count(), 20)

    def test_a_revoked_access_event_asks_strava_at_most_once_a_quarter_hour(self):
        self.sent()
        revoked = event(object_type="athlete", aspect="update", object_id=44, updates={"authorized": "false"})
        refreshes = self.client.refresh_count
        for _ in range(20):
            self.events.receive(revoked)
            self.settle()
            self.clock.value += 30
        self.assertEqual(self.client.refresh_count - refreshes, 1)
        self.clock.value += 15 * 60
        self.events.receive(revoked)
        self.settle()
        self.assertEqual(self.client.refresh_count - refreshes, 2)

    def test_forged_create_events_never_starve_the_scheduled_reads(self):
        self.sent()
        for object_id in range(1000, 1100):
            self.events.receive(event(object_id=object_id))
        self.clock.value = self.granted_at + 60
        for _ in range(4):
            self.settle()
            self.clock.value += 30
        self.assertIn("status", self.kinds())
        # At most ten event reads a day for one rider.
        for _ in range(200):
            self.events.receive(event(object_id=5000 + _))
            self.settle()
            self.clock.value += 30
        self.assertLessEqual(self.kinds().count("activity"), 10)

    def hold(self, until):
        with sqlite3.connect(self.store.path) as connection:
            connection.execute(
                "INSERT OR REPLACE INTO strava_limit_holds(scope, until) VALUES ('app', ?)", (until,),
            )

    def test_grants_run_out_while_strava_holds_the_reads(self):
        authorization, _ = self.sent()
        open_grant = self.ask(PHONE, authorization, workout=OTHER_WORKOUT, ended_ago=2 * DAY)
        self.assertEqual(open_grant["answer"], "grant")
        self.clock.value += 7 * 3600
        self.hold(self.clock() + DAY)
        self.events.receive(event())
        self.settle()
        with sqlite3.connect(self.store.path) as connection:
            self.assertEqual(
                connection.execute(
                    "SELECT open, outcome FROM strava_ride_sends WHERE send_id = ?",
                    (open_grant["sendId"],),
                ).fetchone(),
                (0, "noReport"),
            )

    def test_a_held_window_does_not_use_up_a_riders_event_reads(self):
        self.sent()
        self.reads.activities["31"] = (200, StravaActivityIdentity("31", "bicino-" + WORKOUT + ".tcx", None))
        self.events.receive(event())
        self.hold(self.clock() + 900)
        for _ in range(12):
            self.clock.value += 31
            self.settle()
        self.assertEqual(self.kinds(), [])
        self.clock.value += 900
        self.settle()
        self.assertEqual(self.kinds(), ["activity"])
        self.assertEqual(self.state()["state"], "onStrava")

    def test_a_rider_without_activity_reading_gets_no_event_reads(self):
        authorization = self.connect(PHONE, scope="read,activity:write")
        grant = self.ask(PHONE, authorization)
        self.report(PHONE, grant, "beingConfirmed", upload_id="9007199254740995")
        self.granted_at = self.clock()
        self.reads.activities["31"] = (401, None)
        self.events.receive(event())
        self.assertEqual(self.queued_count(), 0)
        refreshes = self.client.refresh_count
        for _ in range(4):
            self.settle()
            self.clock.value += 301
        self.assertEqual(self.kinds().count("activity"), 0)
        self.assertEqual(self.client.refresh_count, refreshes)


class StravaEventConfigTests(unittest.TestCase):
    def test_settings_are_checked(self):
        from unittest.mock import patch

        good = {
            "MAP_PLATFORM_STRAVA_WEBHOOK_PATH_SECRET": SECRET,
            "MAP_PLATFORM_STRAVA_WEBHOOK_VERIFY_TOKEN": TOKEN,
            "MAP_PLATFORM_STRAVA_WEBHOOK_SUBSCRIPTION_ID": SUBSCRIPTION,
        }
        with patch.dict("os.environ", good, clear=False):
            self.assertTrue(StravaWebhookConfig.from_environment().enabled)
        for name, value in (
            ("MAP_PLATFORM_STRAVA_WEBHOOK_PATH_SECRET", "short"),
            ("MAP_PLATFORM_STRAVA_WEBHOOK_SUBSCRIPTION_ID", "12a"),
        ):
            with patch.dict("os.environ", {**good, name: value}, clear=False):
                with self.assertRaises(ValueError):
                    StravaWebhookConfig.from_environment()
        with patch.dict("os.environ", {"MAP_PLATFORM_STRAVA_WEBHOOK_VERIFY_TOKEN": TOKEN}, clear=False):
            with self.assertRaises(ValueError):
                StravaWebhookConfig.from_environment()

    def test_access_logs_never_show_the_secret(self):
        record = logging.LogRecord(
            "uvicorn.access", logging.INFO, __file__, 1, '%s - "%s %s HTTP/%s" %d',
            ("1.2.3.4:5", "POST", f"/v1/integrations/strava/events/{SECRET}?hub.mode=x", "1.1", 200),
            None,
        )
        _StravaEventPathFilter().filter(record)
        self.assertNotIn(SECRET, record.getMessage())
        self.assertIn("/v1/integrations/strava/events/<redacted>?hub.mode=x", record.getMessage())


def load_tests(loader, standard_tests, pattern):
    suite = unittest.TestSuite()
    for case in (StravaEventTests, StravaEventConfigTests):
        for name in loader.getTestCaseNames(case):
            if name in case.__dict__:
                suite.addTest(case(name))
    return suite


if __name__ == "__main__":
    unittest.main()
