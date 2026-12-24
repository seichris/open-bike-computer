import json
import sqlite3
import tempfile
import threading
import unittest
from dataclasses import replace
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import parse_qs, urlparse

from map_platform.strava_client import StravaClientError
from map_platform.strava_integrations import (
    StravaIntegrationError,
    StravaIntegrationService,
    StravaIntegrationStore,
    StravaTokenBundle,
)
from map_platform.strava_rides import (
    STRAVA_GRANT_OPEN_SECONDS,
    StravaRideReport,
    StravaRideService,
    StravaSendBudget,
    StravaSendRequest,
    parse_report,
    parse_ride_states,
    parse_send_request,
)
from test_strava_integrations import FakeStravaClient, MutableClock, config, key_ring

FULL_SCOPES = "read,read_all,activity:read,activity:read_all,activity:write"
PHONE = "inst_v2_" + "a" * 32
OTHER_PHONE = "inst_v2_" + "b" * 32
RECORD = "record-" + "a" * 16
OTHER_RECORD = "record-" + "b" * 16
WORKOUT = "0b6f9a3e-5d2c-4c1a-9e7f-111111111111"
OTHER_WORKOUT = "0b6f9a3e-5d2c-4c1a-9e7f-222222222222"
DAY = 24 * 60 * 60


def iso(value):
    return datetime.fromtimestamp(value, tz=timezone.utc).isoformat().replace("+00:00", "Z")


class StravaRideTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.clock = MutableClock()
        self.ring = key_ring()
        self.store = StravaIntegrationStore(
            Path(self.temp.name) / "strava.sqlite3", key_ring=self.ring, clock=self.clock,
        )
        self.client = FakeStravaClient()
        self.integration = StravaIntegrationService(
            config=config(self.ring, activity_upload_mode="on"),
            store=self.store, client=self.client, clock=self.clock,
        )
        self.rides = StravaRideService(integration=self.integration)

    def tearDown(self):
        self.temp.cleanup()

    # Helpers

    def connect(self, installation, *, athlete="44", scope=FULL_SCOPES, confirm=True):
        self.client.exchange_result = replace(
            self.client.exchange_result, athlete_id=athlete, access_token=f"token-{athlete}",
            expires_at=int(self.clock()) + 6 * 60 * 60,
        )
        started = self.integration.start_oauth(installation, purpose="connect")
        state = parse_qs(urlparse(started.web_authorization_url).query)["state"][0]
        returned = self.integration.complete_oauth(state=state, code="code", scope=scope, denied=False)
        if confirm:
            self.integration.confirm_sign_in(
                installation, session_id=returned.session_id, confirmation=returned.confirmation,
            )
        return self.integration.connection_status(installation)["authorization"]["id"]

    def request(self, authorization, *, workout=WORKOUT, record=RECORD, ended_ago=DAY,
                started_offset=0.0, ended_offset=0.0, **flags):
        ended = self.clock() - ended_ago
        return StravaSendRequest(
            workout_id=workout,
            started_at=ended - 3600 + started_offset,
            ended_at=ended + ended_offset,
            authorization_id=authorization,
            record_id=record,
            **flags,
        )

    def ask(self, installation, authorization, **values):
        return self.rides.send_request(installation, self.request(authorization, **values))

    def report(self, installation, grant, outcome, *, record=RECORD, **values):
        return self.rides.report(
            installation,
            StravaRideReport(send_id=grant["sendId"], record_id=record, outcome=outcome, **values),
        )

    def ride_rows(self):
        with sqlite3.connect(self.store.path) as connection:
            return connection.execute("SELECT COUNT(*) FROM strava_rides").fetchone()[0]

    # One ride, one grant

    def test_a_grant_names_the_ride_and_carries_the_riders_token(self):
        authorization = self.connect(PHONE)
        grant = self.ask(PHONE, authorization)
        self.assertEqual(grant["answer"], "grant")
        self.assertEqual(grant["attempt"], 1)
        self.assertEqual(grant["externalId"], "bicino-" + WORKOUT)
        self.assertEqual(grant["accessToken"], "token-44")
        self.assertEqual(grant["authorizationId"], authorization)
        self.assertRegex(grant["sendId"], r"^send_[A-Za-z0-9_-]{32}$")
        again = self.ask(PHONE, authorization, earlier_send_started=True)
        self.assertEqual(again["answer"], "beingSent")
        self.assertNotIn("accessToken", again)

    def test_two_phones_asking_at_once_under_two_uuids_get_one_grant(self):
        authorization = self.connect(PHONE)
        self.connect(OTHER_PHONE)
        for started_offset, ended_offset in ((0.0, 0.0), (0.6, -0.7)):
            with self.subTest(started_offset=started_offset):
                self.clock.value += 10 * DAY
                barrier = threading.Barrier(2)
                answers = {}

                def ask(installation, workout, record, offsets):
                    barrier.wait()
                    answers[installation] = self.ask(
                        installation, authorization, workout=workout, record=record,
                        started_offset=offsets[0], ended_offset=offsets[1],
                    )

                workout = WORKOUT[:-4] + f"{int(self.clock.value) % 10000:04d}"
                other_workout = OTHER_WORKOUT[:-4] + f"{int(self.clock.value) % 10000:04d}"
                threads = [
                    threading.Thread(target=ask, args=(PHONE, workout, RECORD, (0.0, 0.0))),
                    threading.Thread(
                        target=ask,
                        args=(OTHER_PHONE, other_workout, OTHER_RECORD,
                              (started_offset, ended_offset)),
                    ),
                ]
                for thread in threads:
                    thread.start()
                for thread in threads:
                    thread.join()
                kinds = sorted(answer["answer"] for answer in answers.values())
                self.assertEqual(kinds, ["beingSent", "grant"])
                self.assertEqual(
                    {answer["externalId"] for answer in answers.values()}, {
                        next(a["externalId"] for a in answers.values() if a["answer"] == "grant")
                    },
                )
        self.assertEqual(self.ride_rows(), 2)

    def test_a_ride_known_under_another_uuid_is_answered_from_its_row(self):
        authorization = self.connect(PHONE)
        self.connect(OTHER_PHONE)
        grant = self.ask(PHONE, authorization)
        self.report(PHONE, grant, "onStrava", activity_id="9007199254740993")
        # The other phone wakes later, knowing the ride under its own UUID.
        answer = self.ask(OTHER_PHONE, authorization, workout=OTHER_WORKOUT, record=OTHER_RECORD,
                          started_offset=0.4, ended_offset=-0.4)
        self.assertEqual(answer["answer"], "alreadyOnStrava")
        self.assertEqual(answer["externalId"], "bicino-" + WORKOUT)
        self.assertEqual(answer["claim"]["activityId"], "9007199254740993")
        states = self.rides.ride_states(OTHER_PHONE, authorization, parse_ride_states(json.dumps({
            "authorizationId": authorization,
            "rides": [{"workoutId": OTHER_WORKOUT, "startedAt": iso(0 + 1_000_000_000),
                       "endedAt": iso(1_000_000_100)}],
        }).encode(), now=self.clock())[1])
        # Known by its UUID now, whatever times are given.
        self.assertEqual(states["rides"][0]["answer"], "alreadyOnStrava")

    def test_never_started_frees_the_ride_only_from_the_granted_record(self):
        authorization = self.connect(PHONE)
        grant = self.ask(PHONE, authorization)
        with self.assertRaises(StravaIntegrationError) as caught:
            self.report(PHONE, grant, "neverStarted", record=OTHER_RECORD)
        self.assertEqual(caught.exception.status_code, 404)
        with self.assertRaises(StravaIntegrationError):
            self.report(OTHER_PHONE, grant, "neverStarted")
        self.assertEqual(self.report(PHONE, grant, "neverStarted")["answer"], "pending")
        again = self.ask(PHONE, authorization)
        self.assertEqual((again["answer"], again["attempt"]), ("grant", 2))

    def test_existing_grant_survives_the_request_identity_migration(self):
        authorization = self.connect(PHONE)
        grant = self.ask(PHONE, authorization)
        with sqlite3.connect(self.store.path) as connection:
            connection.execute("DROP INDEX strava_send_request")
            connection.execute("ALTER TABLE strava_ride_sends DROP COLUMN request_id")
            connection.execute("ALTER TABLE strava_ride_sends DROP COLUMN origin_workout_id")
            connection.execute("ALTER TABLE strava_ride_sends DROP COLUMN earlier_send_started")
            connection.execute("ALTER TABLE strava_rides DROP COLUMN confirmed_send_id")
        StravaIntegrationStore(self.store.path, key_ring=self.ring, clock=self.clock)
        self.assertEqual(self.ask(PHONE, authorization, request_id=WORKOUT)["answer"], "beingSent")
        self.assertEqual(self.report(PHONE, grant, "onStrava", activity_id="5")["answer"], "alreadyOnStrava")

    def test_an_open_grant_cannot_be_replaced_by_the_same_file(self):
        authorization = self.connect(PHONE)
        first = self.ask(PHONE, authorization)
        for args in ({}, {"record": OTHER_RECORD}, {"workout": OTHER_WORKOUT,
                     "started_offset": 0.3, "ended_offset": -0.2}):
            self.assertEqual(self.ask(PHONE, authorization, **args)["answer"], "beingSent")
        self.assertEqual(self.ride_rows(), 1)
        self.assertEqual(self.report(PHONE, first, "onStrava", activity_id="5")["answer"], "alreadyOnStrava")
        self.assertEqual(self.ask(PHONE, authorization, workout=OTHER_WORKOUT)["answer"], "alreadyOnStrava")

    def test_one_durable_request_replays_only_its_original_open_grant(self):
        authorization = self.connect(PHONE)
        request = self.request(authorization, request_id=WORKOUT)
        first = self.rides.send_request(PHONE, request)
        self.rides = StravaRideService(integration=self.integration)
        self.assertEqual(self.rides.send_request(PHONE, request), first)
        self.assertEqual(first["requestId"], WORKOUT)
        with self.assertRaises(StravaIntegrationError):
            self.rides.send_request(PHONE, replace(request, workout_id=OTHER_WORKOUT))
        for change in ({"earlier_send_started": True}, {"request_id": OTHER_WORKOUT}):
            self.assertEqual(self.rides.send_request(PHONE, replace(request, **change))["answer"], "beingSent")
        self.report(PHONE, first, "neverStarted")
        self.assertEqual(self.rides.send_request(PHONE, request)["answer"], "pending")
        second = self.ask(PHONE, authorization, request_id=OTHER_WORKOUT)
        self.assertEqual(second["attempt"], 2)
        self.assertEqual(self.rides.send_request(PHONE, request)["answer"], "beingSent")

    def test_a_lost_answer_to_send_again_recovers_its_grant(self):
        authorization = self.connect(PHONE)
        self.report(PHONE, self.ask(PHONE, authorization), "unclear")
        with sqlite3.connect(self.store.path) as connection:
            connection.execute("UPDATE strava_rides SET state = 'couldNotConfirm'")
        # The record already shows the earlier send when the rider asks again.
        request = self.request(authorization, request_id=WORKOUT, earlier_send_started=True, rider_asked=True)
        grant = self.rides.send_request(PHONE, request)
        self.assertEqual((grant["answer"], grant["attempt"]), ("grant", 2))
        self.rides = StravaRideService(integration=self.integration)
        self.assertEqual(self.rides.send_request(PHONE, request), grant)
        # A request that says something else of earlier sends is not that one.
        changed = replace(request, earlier_send_started=False)
        self.assertEqual(self.rides.send_request(PHONE, changed)["answer"], "beingSent")
        self.assertEqual(self.report(PHONE, grant, "beingConfirmed", upload_id="5")["answer"], "beingConfirmed")
        self.assertEqual(self.rides.send_request(PHONE, request)["answer"], "beingConfirmed")

    def test_a_grant_from_before_the_flag_was_kept_is_not_replayed_to_a_started_send(self):
        authorization = self.connect(PHONE)
        request = self.request(authorization, request_id=WORKOUT)
        grant = self.rides.send_request(PHONE, request)
        with sqlite3.connect(self.store.path) as connection:
            connection.execute("ALTER TABLE strava_ride_sends DROP COLUMN earlier_send_started")
        StravaIntegrationStore(self.store.path, key_ring=self.ring, clock=self.clock)
        self.assertEqual(self.rides.send_request(PHONE, request), grant)
        started = replace(request, earlier_send_started=True)
        self.assertEqual(self.rides.send_request(PHONE, started)["answer"], "beingSent")

    def test_a_success_superseded_by_a_legacy_server_survives_a_later_non_send(self):
        authorization = self.connect(PHONE)
        first = self.ask(PHONE, authorization)
        # Model an old server inferring neverStarted from the second phone record entry.
        self.report(PHONE, first, "neverStarted")
        other = self.ask(PHONE, authorization, workout=OTHER_WORKOUT)
        self.assertEqual(self.report(PHONE, first, "onStrava", activity_id="5")["answer"], "alreadyOnStrava")
        self.assertEqual(self.report(PHONE, other, "neverStarted")["answer"], "alreadyOnStrava")
        self.assertEqual(self.ask(PHONE, authorization)["answer"], "alreadyOnStrava")

    def test_a_send_the_server_never_saw_cannot_be_confirmed(self):
        authorization = self.connect(PHONE)
        answer = self.ask(PHONE, authorization, earlier_send_started=True)
        self.assertEqual(answer["answer"], "couldNotConfirm")
        self.assertEqual(self.ask(PHONE, authorization)["answer"], "couldNotConfirm")
        grant = self.ask(PHONE, authorization, rider_asked=True)
        self.assertEqual(grant["answer"], "grant")
        # Strava refusing the new file does not say the earlier send failed.
        self.assertEqual(self.report(PHONE, grant, "fileNotAccepted")["answer"], "couldNotConfirm")

    def test_an_open_grant_without_a_report_counts_as_unclear_after_six_hours(self):
        authorization = self.connect(PHONE)
        grant = self.ask(PHONE, authorization)
        self.clock.value += STRAVA_GRANT_OPEN_SECONDS - 1
        self.assertEqual(self.ask(PHONE, authorization, earlier_send_started=True)["answer"], "beingSent")
        self.clock.value += 1
        self.assertEqual(self.ask(PHONE, authorization, earlier_send_started=True)["answer"], "beingConfirmed")
        # A late report from the granted record still counts.
        late = self.report(PHONE, grant, "onStrava", activity_id="77")
        self.assertEqual(late["answer"], "alreadyOnStrava")

    # Whose account, and how old

    def test_a_ride_bound_to_another_authorization_needs_the_riders_ok(self):
        authorization = self.connect(PHONE)
        other = "auth_" + "z" * 32
        answer = self.ask(PHONE, other)
        self.assertEqual(answer, {"answer": "needsRiderOK", "authorizationId": authorization})
        self.assertEqual(self.ride_rows(), 0)
        self.assertEqual(self.ask(PHONE, other, rider_chose_account=True), answer)
        grant = self.ask(PHONE, authorization, rider_chose_account=True)
        self.assertEqual((grant["answer"], grant["authorizationId"]), ("grant", authorization))

    def test_account_choice_expires_when_the_phone_switches(self):
        authorization = self.connect(PHONE)
        prepared = self.request(authorization, rider_chose_account=True)
        self.connect(OTHER_PHONE)
        self.clock.value += 1
        changed = self.connect(PHONE, athlete="55")
        self.assertEqual(self.rides.send_request(PHONE, prepared),
                         {"answer": "needsRiderOK", "authorizationId": changed})
        self.assertEqual(self.ride_rows(), 0)

    def test_late_success_is_only_visible_to_the_original_athlete(self):
        authorization = self.connect(PHONE)
        self.connect(OTHER_PHONE)
        first = self.ask(PHONE, authorization)
        self.clock.value += 1
        changed = self.connect(PHONE, athlete="55")
        for _ in range(2):
            self.assertEqual(self.report(PHONE, first, "onStrava", activity_id="88"),
                             {"answer": "needsRiderOK"})
        self.assertIn("claim", self.ask(OTHER_PHONE, authorization))
        self.assertEqual(self.ask(PHONE, changed)["answer"], "grant")
        self.integration.disconnect(OTHER_PHONE)
        with self.assertRaises(StravaIntegrationError):
            self.report(PHONE, first, "onStrava", activity_id="88")

    def test_an_uncertain_ride_goes_to_another_account_only_on_its_own_request(self):
        authorization = self.connect(PHONE)
        self.connect(OTHER_PHONE)
        first = self.ask(PHONE, authorization)
        self.clock.value += 1
        changed = self.connect(PHONE, athlete="55")
        self.assertEqual(self.report(PHONE, first, "unclear"), {"answer": "needsRiderOK"})
        # The first athlete's account keeps what is known of the send.
        self.assertEqual(self.ask(OTHER_PHONE, authorization)["answer"], "beingConfirmed")
        # Choosing the account for many rides at once is no consent to a
        # possible duplicate of this one.
        refused = self.ask(PHONE, changed, earlier_send_started=True, rider_chose_account=True)
        self.assertEqual(refused["answer"], "couldNotConfirm")
        self.assertNotIn("accessToken", refused)
        granted = self.ask(PHONE, changed, earlier_send_started=True,
                           rider_asked=True, rider_chose_account=True)
        self.assertEqual((granted["answer"], granted["accessToken"]), ("grant", "token-55"))

    def test_a_ride_the_chosen_account_already_settled_needs_its_own_request(self):
        authorization = self.connect(PHONE)
        self.connect(OTHER_PHONE)
        grant = self.ask(OTHER_PHONE, authorization, record=OTHER_RECORD)
        self.report(OTHER_PHONE, grant, "deletedOnStrava", record=OTHER_RECORD)
        # The rider's answer for every waiting ride, which names no ride.
        self.assertEqual(self.ask(PHONE, authorization, rider_chose_account=True)["answer"], "deletedOnStrava")
        asked = self.ask(PHONE, authorization, rider_chose_account=True, rider_asked=True)
        self.assertEqual(asked["answer"], "grant")

    def test_a_ride_strava_did_not_take_goes_to_the_account_the_rider_chose(self):
        authorization = self.connect(PHONE)
        first = self.ask(PHONE, authorization)
        self.connect(OTHER_PHONE)
        self.clock.value += 1
        changed = self.connect(PHONE, athlete="55")
        self.assertEqual(self.report(PHONE, first, "neverStarted"), {"answer": "needsRiderOK"})
        granted = self.ask(PHONE, changed, rider_chose_account=True)
        self.assertEqual((granted["answer"], granted["accessToken"]), ("grant", "token-55"))

    def test_late_refusal_cannot_refresh_the_new_athlete(self):
        authorization = self.connect(OTHER_PHONE)
        self.clock.value += 1
        self.connect(PHONE)
        first = self.ask(PHONE, authorization)
        self.clock.value += 1
        self.connect(PHONE, athlete="55")
        self.clock.value += 1
        self.connect(PHONE, athlete="55")
        before = self.client.refresh_count
        self.assertEqual(self.report(PHONE, first, "tokenRefused"), {"answer": "needsRiderOK"})
        self.assertEqual(self.client.refresh_count, before)

    def test_old_rides_go_out_only_when_the_rider_asks(self):
        authorization = self.connect(PHONE)
        self.assertEqual(self.ask(PHONE, authorization, ended_ago=91 * DAY)["answer"],
                         "tooOldToSendUnasked")
        self.assertEqual(self.ride_rows(), 0)
        self.assertEqual(
            self.ask(PHONE, authorization, workout=OTHER_WORKOUT, ended_ago=89 * DAY)["answer"],
            "grant",
        )
        for flag in ("rider_asked", "rider_chose_account"):
            with self.subTest(flag=flag):
                workout = WORKOUT[:-1] + ("3" if flag == "rider_asked" else "4")
                self.assertEqual(
                    self.ask(PHONE, authorization, workout=workout, ended_ago=91 * DAY + 3600 + 10 * int(workout[-1]),
                             **{flag: True})["answer"],
                    "grant",
                )

    def test_a_phone_without_a_confirmed_sign_in_or_the_permission_gets_no_grant(self):
        authorization = self.connect(PHONE, scope="read,read_all,activity:read,activity:read_all")
        self.assertEqual(self.ask(PHONE, authorization)["answer"], "needsPermission")
        self.assertEqual(self.ride_rows(), 0)
        authorization = self.connect(PHONE)
        self.assertEqual(self.ask(PHONE, authorization)["answer"], "grant")

        # A phone linked by a sign-in its app did not confirm.
        production = StravaIntegrationService(
            config=replace(config(self.ring, activity_upload_mode="on"),
                           deployment_channel="production", return_scheme="bikecomputer"),
            store=self.store, client=self.client, clock=self.clock, development_open=True,
        )
        started = production.start_oauth(OTHER_PHONE, purpose="routeImport")
        state = parse_qs(urlparse(started.web_authorization_url).query)["state"][0]
        self.client.exchange_result = replace(self.client.exchange_result, athlete_id="55",
                                              expires_at=int(self.clock()) + 6 * 3600)
        production.complete_oauth(state=state, code="code", scope=FULL_SCOPES, denied=False)
        linked = production.connection_status(OTHER_PHONE)["authorization"]
        self.assertFalse(linked["signInConfirmed"])
        rides = StravaRideService(integration=production)
        answer = rides.send_request(OTHER_PHONE, self.request(linked["id"], record=OTHER_RECORD))
        self.assertEqual(answer["answer"], "needsPermission")
        self.assertNotIn("accessToken", answer)

    def test_legacy_owned_connection_preserves_states_and_denies_grants(self):
        production = StravaIntegrationService(
            config=replace(config(self.ring, activity_upload_mode="on"),
                           deployment_channel="production", return_scheme="bikecomputer"),
            store=self.store, client=self.client, clock=self.clock, development_open=True,
        )
        rides = StravaRideService(integration=production)
        self.store.put_connection(
            PHONE,
            StravaTokenBundle(
                athlete_id="44",
                granted_scopes=tuple(FULL_SCOPES.split(",")),
                access_token="token-owned",
                refresh_token="refresh-owned",
                expires_at=int(self.clock()) + 6 * 3600,
            ),
            connected_at=self.clock(),
        )
        self.assertTrue(self.store.allow_activity_upload("production", PHONE, PHONE))
        status = production.connection_status(PHONE)
        self.assertTrue(status["connected"])
        self.assertFalse(status["authorization"]["signInConfirmed"])
        authorization = status["authorization"]["id"]
        other_auth = "auth_" + "z" * 32
        queries = parse_ride_states(json.dumps({
            "authorizationId": authorization,
            "rides": [{
                "workoutId": WORKOUT,
                "startedAt": iso(self.clock() - DAY - 3600),
                "endedAt": iso(self.clock() - DAY),
            }],
        }).encode(), now=self.clock())[1]

        # Read states and permission semantics work on the owned production channel.
        states = rides.ride_states(PHONE, authorization, queries)
        self.assertEqual(states, {
            "authorizationId": authorization,
            "rides": [{"workoutId": WORKOUT, "answer": "unknown"}],
        })
        self.assertEqual(
            rides.ride_states(PHONE, other_auth, queries),
            {
                "authorizationId": authorization,
                "rides": [{"workoutId": WORKOUT, "answer": "needsRiderOK"}],
            },
        )
        # Never issue a grant or token for a legacy owned connection, even with upload consent.
        refused = rides.send_request(PHONE, self.request(authorization, rider_asked=True))
        self.assertEqual(refused, {"answer": "needsPermission", "authorizationId": authorization})
        self.assertNotIn("accessToken", refused)
        self.assertEqual(self.ride_rows(), 0)
        self.assertEqual(
            rides.send_request(PHONE, self.request(other_auth)),
            {"answer": "needsRiderOK", "authorizationId": authorization},
        )

        # Existing ride state under the owned authorization is still readable without granting.
        unclear = rides.send_request(PHONE, self.request(authorization, earlier_send_started=True))
        self.assertEqual(unclear["answer"], "couldNotConfirm")
        self.assertNotIn("accessToken", unclear)
        self.assertEqual(
            rides.ride_states(PHONE, authorization, queries)["rides"][0]["answer"],
            "couldNotConfirm",
        )
        still_refused = rides.send_request(PHONE, self.request(authorization, rider_asked=True))
        self.assertEqual(still_refused["answer"], "needsPermission")
        self.assertNotIn("accessToken", still_refused)

        # Scoped to the right phone and channel.
        for call in (
            lambda: rides.ride_states(OTHER_PHONE, authorization, queries),
            lambda: rides.send_request(OTHER_PHONE, self.request(authorization, record=OTHER_RECORD)),
            lambda: rides.ride_states(PHONE, authorization, queries, development=True),
            lambda: rides.send_request(PHONE, self.request(authorization), development=True),
        ):
            with self.assertRaises(StravaIntegrationError) as caught:
                call()
            self.assertEqual(caught.exception.status_code, 401)
            self.assertEqual(caught.exception.code, "strava_not_connected")

        with sqlite3.connect(self.store.path) as connection:
            connection.row_factory = sqlite3.Row
            self.assertIsNone(
                self.store.linked_authorization(connection, "development", PHONE, authorization)
            )
            self.assertIsNone(
                self.store.linked_authorization(connection, "production", OTHER_PHONE, authorization, allow_owned=True)
            )

        # Once the phone is linked on production, lookup never falls back to a stale owned row.
        self.client.exchange_result = replace(
            self.client.exchange_result, athlete_id="55", access_token="token-55",
            expires_at=int(self.clock()) + 6 * 3600,
        )
        started = production.start_oauth(PHONE, purpose="connect")
        state = parse_qs(urlparse(started.web_authorization_url).query)["state"][0]
        returned = production.complete_oauth(state=state, code="code", scope=FULL_SCOPES, denied=False)
        production.confirm_sign_in(PHONE, session_id=returned.session_id, confirmation=returned.confirmation)
        with sqlite3.connect(self.store.path) as connection:
            connection.row_factory = sqlite3.Row
            self.assertIsNone(
                self.store.linked_authorization(connection, "production", PHONE, authorization, allow_owned=True)
            )

    def test_a_phone_not_given_private_routes_gets_no_token_that_carries_them(self):
        authorization = self.connect(PHONE, scope="read,activity:read,activity:write")
        grant = self.ask(PHONE, authorization)
        self.assertEqual(grant["answer"], "grant")
        self.report(PHONE, grant, "neverStarted")
        # Another phone of the rider grants private routes: the shared token
        # now carries read_all, which this phone was never given.
        self.connect(OTHER_PHONE)
        answer = self.ask(PHONE, authorization, workout=OTHER_WORKOUT)
        self.assertEqual(answer["answer"], "needsPermission")
        self.assertNotIn("accessToken", answer)
        self.assertEqual(
            self.ask(OTHER_PHONE, authorization, workout=OTHER_WORKOUT, record=OTHER_RECORD)["answer"],
            "grant",
        )

    def test_an_authorization_that_ends_during_the_request_gets_nothing(self):
        authorization = self.connect(PHONE)
        self.check_mid_request_unlink(authorization)

    def test_a_phone_unlinked_during_token_lookup_gets_nothing(self):
        authorization = self.connect(PHONE)
        self.connect(OTHER_PHONE)
        self.check_mid_request_unlink(authorization)

    def check_mid_request_unlink(self, authorization):
        original = self.integration._usable_connection

        def ended_meanwhile(*args, **kwargs):
            record = original(*args, **kwargs)
            self.integration.disconnect(PHONE)
            return record

        self.integration._usable_connection = ended_meanwhile
        with self.assertRaises(StravaIntegrationError) as caught:
            self.ask(PHONE, authorization)
        self.assertEqual(caught.exception.status_code, 401)
        with sqlite3.connect(self.store.path) as connection:
            self.assertEqual(connection.execute("SELECT COUNT(*) FROM strava_ride_sends").fetchone(), (0,))
        self.assertEqual(self.ride_rows(), 0)

    def test_a_token_replaced_during_the_request_is_not_handed_out(self):
        authorization = self.connect(PHONE)
        original = self.integration._usable_connection

        def replaced_meanwhile(*args, **kwargs):
            record = original(*args, **kwargs)
            self.integration._usable_connection = original
            self.clock.value += 60
            self.connect(PHONE)
            return record

        self.integration._usable_connection = replaced_meanwhile
        with self.assertRaises(StravaIntegrationError) as caught:
            self.ask(PHONE, authorization)
        self.assertEqual(caught.exception.status_code, 503)
        self.assertEqual(self.ride_rows(), 0)
        self.assertEqual(self.ask(PHONE, authorization)["answer"], "grant")

    # Reports

    def test_reports_move_the_ride_and_repeats_change_nothing(self):
        authorization = self.connect(PHONE)
        grant = self.ask(PHONE, authorization)
        confirming = self.report(PHONE, grant, "beingConfirmed", upload_id="9007199254740995")
        self.assertEqual(confirming["answer"], "beingConfirmed")
        self.assertEqual(self.report(PHONE, grant, "beingConfirmed", upload_id="9007199254740995"),
                         confirming)
        self.assertEqual(self.report(PHONE, grant, "neverStarted")["answer"], "beingConfirmed")
        self.assertEqual(self.ask(PHONE, authorization, rider_asked=True)["answer"], "beingConfirmed")

    def test_a_claim_about_strava_runs_out_after_a_day(self):
        authorization = self.connect(PHONE)
        grant = self.ask(PHONE, authorization)
        self.report(PHONE, grant, "onStrava", activity_id="12345")
        self.clock.value += DAY - 10
        claim = self.ask(PHONE, authorization, rider_asked=True)["claim"]
        self.assertEqual(claim, {"activityId": "12345", "confirmedSecondsAgo": DAY - 10})
        self.clock.value += 10
        answer = self.ask(PHONE, authorization, rider_asked=True)
        self.assertEqual(answer["answer"], "alreadyOnStrava")
        self.assertNotIn("claim", answer)

    def test_a_ride_deleted_on_strava_goes_out_again_only_when_the_rider_asks(self):
        authorization = self.connect(PHONE)
        self.connect(OTHER_PHONE)
        grant = self.ask(PHONE, authorization)
        self.report(PHONE, grant, "onStrava", activity_id="12345")
        second = self.ask(PHONE, authorization, rider_asked=True)
        self.assertEqual(second["answer"], "alreadyOnStrava")
        with sqlite3.connect(self.store.path) as connection:
            connection.execute("UPDATE strava_rides SET state = 'confirming'")
            connection.execute("UPDATE strava_ride_sends SET open = 1, outcome = NULL")
        self.report(PHONE, grant, "deletedOnStrava")
        for installation, record in ((PHONE, RECORD), (OTHER_PHONE, OTHER_RECORD)):
            self.assertEqual(
                self.ask(installation, authorization, record=record)["answer"], "deletedOnStrava",
            )
        with sqlite3.connect(self.store.path) as connection:
            self.assertEqual(
                connection.execute(
                    "SELECT activity_id, strava_ids_given_at FROM strava_rides"
                ).fetchone(),
                (None, None),
            )
        again = self.ask(OTHER_PHONE, authorization, record=OTHER_RECORD, rider_asked=True)
        self.assertEqual((again["answer"], again["attempt"]), ("grant", 2))

    def test_a_duplicate_answer_waits_for_the_duplicate_rule(self):
        authorization = self.connect(PHONE)
        grant = self.ask(PHONE, authorization)
        answer = self.report(PHONE, grant, "duplicate", activity_id="4242")
        self.assertEqual(answer["answer"], "beingConfirmed")
        without = self.ask(PHONE, authorization, workout=OTHER_WORKOUT, ended_ago=2 * DAY)
        self.assertEqual(self.report(PHONE, without, "duplicate")["answer"], "beingConfirmed")
        with sqlite3.connect(self.store.path) as connection:
            self.assertEqual(
                sorted(row[0] for row in connection.execute("SELECT duplicate_of FROM strava_rides")),
                ["4242", "unknown"],
            )

    def test_a_file_strava_refused_is_not_sent_by_itself(self):
        authorization = self.connect(PHONE)
        grant = self.ask(PHONE, authorization)
        answer = self.report(PHONE, grant, "fileNotAccepted")
        self.assertEqual((answer["answer"], answer["reason"]), ("notSent", "fileNotAccepted"))
        self.assertEqual(self.ask(PHONE, authorization)["answer"], "notSent")
        self.assertEqual(self.ask(PHONE, authorization, rider_asked=True)["answer"], "grant")

    def test_a_refused_token_gets_one_new_grant_then_waits_for_a_sign_in(self):
        authorization = self.connect(PHONE)
        grant = self.ask(PHONE, authorization)
        self.assertEqual(self.report(PHONE, grant, "tokenRefused")["answer"], "pending")
        # The server asked Strava whether the connection stands.
        self.assertEqual(self.client.refresh_count, 1)
        second = self.ask(PHONE, authorization)
        self.assertEqual(second["answer"], "grant")
        self.assertEqual(self.report(PHONE, second, "tokenRefused")["answer"], "needsPermission")
        self.assertEqual(self.ask(PHONE, authorization)["answer"], "needsPermission")
        # A sign-in under the same authorization lets it go on by itself.
        self.clock.value += 60
        self.assertEqual(self.connect(PHONE), authorization)
        third = self.ask(PHONE, authorization)
        self.assertEqual((third["answer"], third["attempt"]), ("grant", 3))

    def test_a_ride_waiting_for_a_sign_in_keeps_the_state_it_had(self):
        authorization = self.connect(PHONE)
        grant = self.ask(PHONE, authorization)
        self.assertEqual(self.report(PHONE, grant, "unclear")["answer"], "beingConfirmed")
        with sqlite3.connect(self.store.path) as connection:
            connection.execute("UPDATE strava_rides SET state = 'couldNotConfirm'")
        # The rider sends it again; Strava refuses the token twice.
        second = self.ask(PHONE, authorization, rider_asked=True)
        self.assertEqual(self.report(PHONE, second, "tokenRefused")["answer"], "couldNotConfirm")
        third = self.ask(PHONE, authorization, rider_asked=True)
        self.assertEqual(self.report(PHONE, third, "tokenRefused")["answer"], "needsPermission")
        # After a new sign-in the next send still knows the earlier one is
        # unclear: a refused file does not turn the ride into "not sent".
        self.clock.value += 60
        self.assertEqual(self.connect(PHONE), authorization)
        fourth = self.ask(PHONE, authorization, rider_asked=True)
        self.assertEqual(fourth["answer"], "grant")
        self.assertEqual(self.report(PHONE, fourth, "fileNotAccepted")["answer"], "couldNotConfirm")
        fifth = self.ask(PHONE, authorization, rider_asked=True)
        self.assertEqual(self.report(PHONE, fifth, "neverStarted")["answer"], "couldNotConfirm")

    def test_a_refused_token_strava_confirms_ends_the_connection(self):
        authorization = self.connect(PHONE)
        grant = self.ask(PHONE, authorization)
        self.client.refresh_error = StravaClientError("strava_token_rejected", status_code=400)
        with self.assertRaises(StravaIntegrationError) as caught:
            self.report(PHONE, grant, "tokenRefused")
        self.assertEqual(caught.exception.status_code, 401)
        self.assertEqual(self.ride_rows(), 0)
        ended = self.integration.connection_status(PHONE, authorization_id=authorization)["ended"]
        self.assertEqual(ended["reason"], "revoked")

    # Strava's limits

    def test_a_phones_429_holds_only_that_riders_sends(self):
        authorization = self.connect(PHONE)
        other = self.connect(OTHER_PHONE, athlete="55")
        grant = self.ask(PHONE, authorization)
        quarter_end = (int(self.clock()) // 900 + 1) * 900
        answer = self.report(PHONE, grant, "rateLimited", limit_window="quarterHour")
        self.assertEqual(answer["answer"], "pending")
        waiting = self.ask(PHONE, authorization, workout=OTHER_WORKOUT)
        self.assertEqual(waiting["answer"], "waitUntil")
        self.assertEqual(waiting["until"], iso(quarter_end).replace("+00:00", "Z")[:19] + ".000Z")
        self.assertEqual(self.ask(OTHER_PHONE, other, record=OTHER_RECORD)["answer"], "grant")
        self.clock.value = quarter_end
        self.assertEqual(self.ask(PHONE, authorization)["answer"], "grant")

    def test_a_daily_429_waits_for_midnight_utc(self):
        authorization = self.connect(PHONE)
        grant = self.ask(PHONE, authorization)
        self.report(PHONE, grant, "rateLimited", limit_window="day")
        midnight = (int(self.clock()) // DAY + 1) * DAY
        self.clock.value = midnight - 1
        self.assertEqual(self.ask(PHONE, authorization)["answer"], "waitUntil")
        self.clock.value = midnight
        self.assertEqual(self.ask(PHONE, authorization)["answer"], "grant")

    def test_a_429_without_headers_doubles_and_gives_up_after_seven_days(self):
        authorization = self.connect(PHONE)
        self.clock.value = (int(self.clock()) // DAY) * DAY + 60
        waits = []
        while True:
            grant = self.ask(PHONE, authorization, ended_ago=0)
            if grant["answer"] != "grant":
                break
            before = self.clock()
            answer = self.report(PHONE, grant, "rateLimited")
            if answer["answer"] != "pending":
                break
            self.assertEqual(self.ask(PHONE, authorization, ended_ago=0)["answer"], "waitUntil")
            until = datetime.fromisoformat(answer["until"].replace("Z", "+00:00")).timestamp()
            waits.append(until - before)
            self.clock.value = until
        self.assertEqual(waits[:3], [900, 1800, 3600])
        self.assertLessEqual(max(waits), DAY)
        self.assertEqual((answer["answer"], answer["reason"]), ("notSent", "limitWaitedTooLong"))

    def test_the_send_budget_says_wait_before_strava_would_refuse(self):
        self.rides = StravaRideService(
            integration=self.integration, budget=StravaSendBudget(quarter_hour=2, day=10),
        )
        self.clock.value = (int(self.clock()) // 900) * 900 + 1
        riders = [("inst_v2_" + letter * 32, str(50 + index)) for index, letter in enumerate("cde")]
        authorizations = [self.connect(phone, athlete=athlete) for phone, athlete in riders]
        for (phone, _), authorization in zip(riders[:2], authorizations):
            self.assertEqual(self.ask(phone, authorization)["answer"], "grant")
        third = self.ask(riders[2][0], authorizations[2])
        self.assertEqual(third["answer"], "waitUntil")
        self.clock.value += 900
        self.assertEqual(self.ask(riders[2][0], authorizations[2])["answer"], "grant")

    def test_one_rider_takes_at_most_a_fifth_of_the_send_budget(self):
        self.rides = StravaRideService(
            integration=self.integration, budget=StravaSendBudget(quarter_hour=10, day=1000),
        )
        self.clock.value = (int(self.clock()) // 900) * 900 + 1
        authorization = self.connect(PHONE)
        for index in range(2):
            workout = WORKOUT[:-1] + str(index)
            self.assertEqual(self.ask(PHONE, authorization, workout=workout, ended_ago=DAY + 10 * (index + 1))["answer"], "grant")
        # A phone asking again and again for rides that never start gets no
        # more of the budget than its share.
        self.assertEqual(
            self.ask(PHONE, authorization, workout=WORKOUT[:-1] + "9")["answer"], "waitUntil",
        )
        repeat = self.ask(PHONE, authorization, workout=WORKOUT[:-1] + "0", record=OTHER_RECORD)
        self.assertNotEqual(repeat["answer"], "grant")
        # Another rider is not held up by it.
        other = self.connect(OTHER_PHONE, athlete="45")
        self.assertEqual(self.ask(OTHER_PHONE, other)["answer"], "grant")
        self.clock.value += 900
        self.assertEqual(
            self.ask(PHONE, authorization, workout=WORKOUT[:-1] + "9")["answer"], "grant",
        )

    # Ending

    def test_rides_go_with_the_authorization(self):
        authorization = self.connect(PHONE)
        self.ask(PHONE, authorization)
        self.assertEqual(self.ride_rows(), 1)
        self.integration.disconnect(PHONE)
        self.assertEqual(self.ride_rows(), 0)
        with sqlite3.connect(self.store.path) as connection:
            for table in ("strava_ride_workouts", "strava_ride_sends", "strava_limit_holds"):
                self.assertEqual(connection.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0], 0)

    def test_upload_switched_off_on_the_server_answers_unavailable(self):
        authorization = self.connect(PHONE)
        off = StravaRideService(integration=StravaIntegrationService(
            config=config(self.ring, activity_upload_mode="off"),
            store=self.store, client=self.client, clock=self.clock,
        ))
        with self.assertRaises(StravaIntegrationError) as caught:
            off.send_request(PHONE, self.request(authorization))
        self.assertEqual(caught.exception.status_code, 404)


class StravaRideParsingTests(unittest.TestCase):
    now = 1_900_000_000.0

    def body(self, **values):
        document = {
            "workoutId": WORKOUT.upper(),
            "startedAt": "2030-03-16T07:00:00Z",
            "endedAt": "2030-03-16T08:00:00.250+00:00",
            "authorizationId": "auth_" + "a" * 32,
            "recordId": RECORD,
        }
        document.update(values)
        return json.dumps({key: value for key, value in document.items() if value is not None}).encode()

    def test_swift_grant_uuid_fields_are_canonicalized_independently(self):
        request = parse_send_request(
            self.body(requestId=OTHER_WORKOUT.upper(), workoutId=WORKOUT.upper()),
            now=self.now,
        )
        self.assertEqual(request.request_id, OTHER_WORKOUT)
        self.assertEqual(request.workout_id, WORKOUT)

    def test_a_send_request_is_read_strictly(self):
        request = parse_send_request(self.body(riderAsked=True), now=self.now)
        self.assertEqual(request.workout_id, WORKOUT)
        self.assertEqual(request.ended_at - request.started_at, 3600.25)
        self.assertTrue(request.rider_asked)
        self.assertIsNone(request.request_id)
        self.assertEqual(parse_send_request(self.body(requestId=WORKOUT), now=self.now).request_id, WORKOUT)
        with self.assertRaises(StravaIntegrationError):
            parse_send_request(self.body(requestId="not-an-id"), now=self.now)
        self.assertFalse(request.earlier_send_started)
        for bad in (
            {"workoutId": "not-a-uuid"},
            {"workoutId": "{" + WORKOUT + "}"},
            {"startedAt": "2030-03-16T07:00:00"},
            {"endedAt": "2030-03-16T06:00:00Z"},
            {"endedAt": "2030-04-30T08:00:00Z"},
            {"authorizationId": "auth_short"},
            {"recordId": "short"},
            {"riderAsked": "yes"},
            {"name": "Morning Ride"},
        ):
            with self.subTest(bad=bad):
                with self.assertRaises(StravaIntegrationError) as caught:
                    parse_send_request(self.body(**bad), now=self.now)
                self.assertEqual(caught.exception.status_code, 422)
        with self.assertRaises(StravaIntegrationError):
            parse_send_request(b"[]", now=self.now)

    def test_a_report_carries_only_bicinos_codes_and_strava_ids(self):
        send = "send_" + "s" * 32
        report = parse_report(json.dumps({
            "sendId": send, "recordId": RECORD, "outcome": "onStrava", "activityId": "9007199254740993",
        }).encode())
        self.assertEqual(report.activity_id, "9007199254740993")
        for bad in (
            {"outcome": "onStrava"},
            {"outcome": "beingConfirmed"},
            {"outcome": "Your activity is ready."},
            {"outcome": "unclear", "activityId": "5"},
            {"outcome": "unclear", "limitWindow": "day"},
            {"outcome": "rateLimited", "limitWindow": "hour"},
            {"outcome": "duplicate", "activityId": 5},
            {"outcome": "unclear", "error": "duplicate of activity 5"},
        ):
            with self.subTest(bad=bad):
                with self.assertRaises(StravaIntegrationError):
                    parse_report(json.dumps({"sendId": send, "recordId": RECORD, **bad}).encode())

    def test_ride_states_are_asked_in_bounded_batches(self):
        ride = {"workoutId": WORKOUT, "startedAt": "2030-03-16T07:00:00Z",
                "endedAt": "2030-03-16T08:00:00Z"}
        authorization, queries, look = parse_ride_states(json.dumps({
            "authorizationId": "auth_" + "a" * 32, "rides": [ride] * 200,
        }).encode(), now=self.now)
        self.assertEqual(len(queries), 200)
        self.assertFalse(look)
        for rides in ([], [ride] * 201, [dict(ride, extra=1)]):
            with self.assertRaises(StravaIntegrationError):
                parse_ride_states(json.dumps({
                    "authorizationId": authorization, "rides": rides,
                }).encode(), now=self.now)


if __name__ == "__main__":
    unittest.main()
