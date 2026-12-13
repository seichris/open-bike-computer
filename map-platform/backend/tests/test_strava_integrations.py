import base64
import os
import sqlite3
import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from pathlib import Path
from urllib.parse import parse_qs, urlparse
from unittest.mock import patch

from map_platform.strava_client import (
    StravaAuthorizationURLs,
    StravaAthleteRoute,
    StravaAthleteRoutePage,
    StravaClientError,
    StravaRouteMetadata,
    StravaTokenResponse,
)
from map_platform.strava_integrations import (
    STRAVA_ENDED_AUTHORIZATION_RETENTION_SECONDS,
    STRAVA_PENDING_REVOCATION_SECONDS,
    STRAVA_ROUTE_CACHE_SECONDS,
    StravaConnectionRecord,
    StravaIntegrationConfig,
    StravaIntegrationError,
    StravaIntegrationService,
    StravaIntegrationStore,
    StravaTokenBundle,
    StravaTokenKeyRing,
)


INSTALLATION_ID = "inst_v2_" + "a" * 32
ROUTE_ID = "3009840108578231836"


class MutableClock:
    def __init__(self, value=1_900_000_000.0):
        self.value = value

    def __call__(self):
        return self.value


class FakeStravaClient:
    def __init__(self):
        self.exchange_result = StravaTokenResponse(
            access_token="access-one",
            refresh_token="refresh-one",
            expires_at=2_000_000_000,
            athlete_id="44",
        )
        self.refresh_result = StravaTokenResponse(
            access_token="access-two",
            refresh_token="refresh-two",
            expires_at=2_100_000_000,
            athlete_id=None,
        )
        self.metadata = StravaRouteMetadata(
            route_id=ROUTE_ID,
            athlete_id="44",
            route_type=1,
        )
        self.gpx = b"<gpx><rte><rtept lat='1' lon='2'/></rte></gpx>"
        self.routes_page = StravaAthleteRoutePage(
            page=1,
            next_page=None,
            routes=(
                StravaAthleteRoute(
                    route_id=ROUTE_ID,
                    name="Morning Ride",
                    distance_meters=42_195.5,
                    elevation_gain_meters=612.0,
                    route_kind="ride",
                ),
            ),
        )
        self.exchange_error = None
        self.refresh_error = None
        self.metadata_error = None
        self.gpx_error = None
        self.routes_error = None
        self.revoke_error = None
        self.refresh_count = 0
        self.metadata_count = 0
        self.routes_calls = []
        self.revoke_count = 0
        self.upload_scope_requests = []
        self.full_access_requests = []
        self.exchanged_codes = []
        self._lock = threading.Lock()

    def authorization_urls(self, state, *, activity_upload=False, full_access=False):
        self.upload_scope_requests.append(activity_upload)
        self.full_access_requests.append(full_access)
        return StravaAuthorizationURLs(
            app_url=f"strava://oauth/mobile/authorize?state={state}",
            web_url=f"https://www.strava.com/oauth/mobile/authorize?state={state}",
        )

    def exchange_code(self, code):
        self.exchanged_codes.append(code)
        if self.exchange_error:
            raise self.exchange_error
        return self.exchange_result

    def refresh_token(self, refresh_token):
        with self._lock:
            self.refresh_count += 1
        if self.refresh_error:
            raise self.refresh_error
        return self.refresh_result

    def route_metadata(self, route_id, access_token):
        with self._lock:
            self.metadata_count += 1
        if self.metadata_error:
            raise self.metadata_error
        return self.metadata

    def export_gpx(self, route_id, access_token):
        if self.gpx_error:
            raise self.gpx_error
        return self.gpx

    def athlete_routes(self, athlete_id, access_token, *, page):
        self.routes_calls.append((athlete_id, access_token, page))
        if self.routes_error:
            raise self.routes_error
        return self.routes_page

    def revoke(self, access_token):
        with self._lock:
            self.revoke_count += 1
        if self.revoke_error:
            raise self.revoke_error


def key_ring(key_byte=1, *, current_id="key-current", previous=None):
    keys = {current_id: bytes([key_byte]) * 32}
    keys.update(previous or {})
    return StravaTokenKeyRing(current_key_id=current_id, keys=keys)


def config(
    ring, *, enabled=True, activity_upload_mode="development",
    sign_in_confirmation_mode="development",
):
    return StravaIntegrationConfig(
        activity_upload_mode=activity_upload_mode,
        sign_in_confirmation_mode=sign_in_confirmation_mode,
        enabled=enabled,
        deployment_channel="development",
        client_id="12345",
        client_secret="secret",
        redirect_uri=(
            "https://maps-dev.8o.vc/v1/integrations/strava/oauth/callback"
        ),
        return_scheme="bikecomputer-dev",
        key_ring=ring,
        connection_idle_days=30,
    )


def bundle(*, expires_at=2_000_000_000):
    return StravaTokenBundle(
        athlete_id="44",
        granted_scopes=("read", "read_all"),
        access_token="access-secret",
        refresh_token="refresh-secret",
        expires_at=expires_at,
    )


class StravaConfigurationTests(unittest.TestCase):
    strava_environment = {
        "MAP_PLATFORM_STRAVA_ENABLED": "0",
        "MAP_PLATFORM_STRAVA_CLIENT_ID": "",
        "MAP_PLATFORM_STRAVA_CLIENT_SECRET": "",
        "MAP_PLATFORM_STRAVA_REDIRECT_URI": "",
        "MAP_PLATFORM_STRAVA_TOKEN_KEY_ID": "",
        "MAP_PLATFORM_STRAVA_TOKEN_KEY_BASE64": "",
        "MAP_PLATFORM_STRAVA_PREVIOUS_TOKEN_KEYS": "",
        "MAP_PLATFORM_STRAVA_CONNECTION_IDLE_TTL_DAYS": "30",
    }

    def test_disabled_configuration_needs_no_strava_secrets(self):
        with patch.dict(os.environ, self.strava_environment, clear=False):
            value = StravaIntegrationConfig.from_environment("development")
        self.assertFalse(value.enabled)
        self.assertIsNone(value.key_ring)
        self.assertEqual(value.return_scheme, "bikecomputer-dev")

    def test_ride_upload_mode_defaults_to_development_and_rejects_unknown_values(self):
        for value, expected in (
            (None, "development"), ("", "development"), ("off", "off"),
            (" On ", "on"), ("development", "development"),
        ):
            environment = dict(self.strava_environment)
            if value is not None:
                environment["MAP_PLATFORM_STRAVA_ACTIVITY_UPLOAD"] = value
            with patch.dict(os.environ, environment, clear=True):
                self.assertEqual(
                    StravaIntegrationConfig.from_environment("production").activity_upload_mode,
                    expected,
                )
        with patch.dict(
            os.environ, self.strava_environment | {"MAP_PLATFORM_STRAVA_ACTIVITY_UPLOAD": "1"},
            clear=True,
        ):
            with self.assertRaises(ValueError):
                StravaIntegrationConfig.from_environment("production")

    def test_idle_limit_may_reach_one_hundred_eighty_days(self):
        for value, expected in (("30", 30), ("180", 180), ("1", 1)):
            with patch.dict(
                os.environ,
                self.strava_environment | {"MAP_PLATFORM_STRAVA_CONNECTION_IDLE_TTL_DAYS": value},
                clear=True,
            ):
                self.assertEqual(
                    StravaIntegrationConfig.from_environment("production").connection_idle_days,
                    expected,
                )
        for value in ("0", "181"):
            with patch.dict(
                os.environ,
                self.strava_environment | {"MAP_PLATFORM_STRAVA_CONNECTION_IDLE_TTL_DAYS": value},
                clear=True,
            ):
                with self.assertRaises(ValueError):
                    StravaIntegrationConfig.from_environment("production")

    def test_sign_in_confirmation_defaults_to_development_and_rejects_unknown_values(self):
        for value, expected in (
            (None, "development"), ("", "development"), (" On ", "on"),
            ("development", "development"),
        ):
            environment = dict(self.strava_environment)
            if value is not None:
                environment["MAP_PLATFORM_STRAVA_SIGN_IN_CONFIRMATION"] = value
            with patch.dict(os.environ, environment, clear=True):
                self.assertEqual(
                    StravaIntegrationConfig.from_environment(
                        "production"
                    ).sign_in_confirmation_mode,
                    expected,
                )
        # A switch that protects riders cannot be turned off for everyone.
        for value in ("off", "1", "all"):
            with patch.dict(
                os.environ,
                self.strava_environment | {"MAP_PLATFORM_STRAVA_SIGN_IN_CONFIRMATION": value},
                clear=True,
            ):
                with self.assertRaises(ValueError):
                    StravaIntegrationConfig.from_environment("production")

    def test_enabled_configuration_is_channel_bound_and_key_is_exact(self):
        environment = {
            **self.strava_environment,
            "MAP_PLATFORM_STRAVA_ENABLED": "1",
            "MAP_PLATFORM_STRAVA_CLIENT_ID": "12345",
            "MAP_PLATFORM_STRAVA_CLIENT_SECRET": "client-secret",
            "MAP_PLATFORM_STRAVA_REDIRECT_URI": (
                "https://maps-dev.8o.vc/v1/integrations/strava/oauth/callback"
            ),
            "MAP_PLATFORM_STRAVA_TOKEN_KEY_ID": "current",
            "MAP_PLATFORM_STRAVA_TOKEN_KEY_BASE64": base64.b64encode(
                b"a" * 32
            ).decode("ascii"),
            "MAP_PLATFORM_STRAVA_PREVIOUS_TOKEN_KEYS": (
                "previous=" + base64.b64encode(b"b" * 32).decode("ascii")
            ),
        }
        with patch.dict(os.environ, environment, clear=False):
            value = StravaIntegrationConfig.from_environment("development")
        self.assertTrue(value.enabled)
        self.assertEqual(set(value.key_ring.keys), {"current", "previous"})

        environment["MAP_PLATFORM_STRAVA_REDIRECT_URI"] = (
            "https://maps.8o.vc/v1/integrations/strava/oauth/callback"
        )
        with patch.dict(os.environ, environment, clear=False):
            with self.assertRaises(ValueError):
                StravaIntegrationConfig.from_environment("development")

        environment["MAP_PLATFORM_STRAVA_REDIRECT_URI"] = (
            "https://maps-dev.8o.vc/v1/integrations/strava/oauth/callback"
        )
        environment["MAP_PLATFORM_STRAVA_TOKEN_KEY_BASE64"] = base64.b64encode(
            b"short"
        ).decode("ascii")
        with patch.dict(os.environ, environment, clear=False):
            with self.assertRaises(ValueError):
                StravaIntegrationConfig.from_environment("development")


class StravaIntegrationStoreTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.path = Path(self.temp.name) / "strava.sqlite3"
        self.clock = MutableClock()
        self.store = StravaIntegrationStore(
            self.path,
            key_ring=key_ring(),
            clock=self.clock,
        )

    def tearDown(self):
        self.temp.cleanup()

    def test_tokens_are_encrypted_and_ciphertext_is_installation_bound(self):
        self.store.put_connection(
            INSTALLATION_ID,
            bundle(),
            connected_at=self.clock(),
        )
        raw = self.path.read_bytes()
        self.assertNotIn(b"access-secret", raw)
        self.assertNotIn(b"refresh-secret", raw)
        self.assertNotIn(b'"athleteId":"44"', raw)

        record = self.store.connection(INSTALLATION_ID)
        self.assertEqual(record.bundle, bundle())
        with sqlite3.connect(self.path) as connection:
            connection.execute(
                "UPDATE connections SET installation_id = ? WHERE installation_id = ?",
                ("inst_v2_" + "b" * 32, INSTALLATION_ID),
            )
        with self.assertRaises(StravaIntegrationError):
            self.store.connection("inst_v2_" + "b" * 32)

    def test_key_rotation_reencrypts_on_read_without_changing_token_revision(self):
        old_ring = key_ring(1, current_id="old")
        old_store = StravaIntegrationStore(
            self.path,
            key_ring=old_ring,
            clock=self.clock,
        )
        old_store.put_connection(INSTALLATION_ID, bundle(), connected_at=self.clock())
        rotated = StravaIntegrationStore(
            self.path,
            key_ring=key_ring(
                2,
                current_id="new",
                previous={"old": bytes([1]) * 32},
            ),
            clock=self.clock,
        )

        record = rotated.connection(INSTALLATION_ID)

        self.assertEqual(record.token_revision, 1)
        with sqlite3.connect(self.path) as connection:
            stored_key_id = connection.execute(
                "SELECT key_id FROM connections WHERE installation_id = ?",
                (INSTALLATION_ID,),
            ).fetchone()[0]
        self.assertEqual(stored_key_id, "new")

    def test_oauth_state_is_hashed_expiring_and_one_time(self):
        state = "s" * 48
        self.store.create_oauth_session(
            session_id="oauth_" + "x" * 32,
            state=state,
            installation_id=INSTALLATION_ID,
            deployment_channel="development",
            created_at=self.clock(),
            expires_at=self.clock() + 600,
        )
        self.assertNotIn(state.encode("ascii"), self.path.read_bytes())
        session = self.store.consume_oauth_session(state)
        self.assertEqual(session.installation_id, INSTALLATION_ID)
        with self.assertRaises(StravaIntegrationError):
            self.store.consume_oauth_session(state)

        expired_state = "e" * 48
        self.store.create_oauth_session(
            session_id="oauth_" + "y" * 32,
            state=expired_state,
            installation_id=INSTALLATION_ID,
            deployment_channel="development",
            created_at=self.clock(),
            expires_at=self.clock() + 1,
        )
        self.clock.value += 2
        with self.assertRaises(StravaIntegrationError):
            self.store.consume_oauth_session(expired_state)

    def test_repeated_pending_mark_does_not_extend_revocation_deadline(self):
        self.store.put_connection(
            INSTALLATION_ID,
            bundle(),
            connected_at=self.clock(),
        )
        self.store.mark_pending_revocation(INSTALLATION_ID)
        self.clock.value += 10 * 24 * 60 * 60
        self.store.mark_pending_revocation(INSTALLATION_ID)
        self.clock.value += 20 * 24 * 60 * 60

        expired = self.store.expired_pending_revocation_ids(
            cutoff=self.clock() - STRAVA_PENDING_REVOCATION_SECONDS
        )

        self.assertEqual(expired, (INSTALLATION_ID,))


class StravaIntegrationServiceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.clock = MutableClock()
        self.ring = key_ring()
        self.store = StravaIntegrationStore(
            Path(self.temp.name) / "strava.sqlite3",
            key_ring=self.ring,
            clock=self.clock,
        )
        self.client = FakeStravaClient()
        self.service = StravaIntegrationService(
            config=config(self.ring),
            store=self.store,
            client=self.client,
            clock=self.clock,
        )

    def tearDown(self):
        self.temp.cleanup()

    def connect(self):
        self.store.put_connection(
            INSTALLATION_ID,
            bundle(expires_at=int(self.clock()) + 3_600),
            connected_at=self.clock(),
        )

    def test_production_reconnects_after_owner_forwarding_is_paused(self):
        production = replace(config(self.ring), deployment_channel="production", return_scheme="bikecomputer")
        dev_installation = "inst_v2_" + "b" * 32
        sharing = StravaIntegrationService(
            config=production, store=self.store, client=self.client, clock=self.clock,
            development_owner=(dev_installation, "44"),
        )
        paused = StravaIntegrationService(
            config=production, store=self.store, client=self.client, clock=self.clock,
        )

        def authorize(service, installation, *, development=False):
            self.authorize(service, installation, "read,read_all", development=development)

        authorize(sharing, INSTALLATION_ID)
        authorize(sharing, dev_installation, development=True)
        self.client.exchange_result = replace(self.client.exchange_result, access_token="same-athlete")
        authorize(paused, INSTALLATION_ID)
        sharing.athlete_routes(dev_installation, development=True, page=1)
        self.assertEqual(self.client.routes_calls[-1][:2], ("44", "same-athlete"))
        self.assertFalse(self.store.connection_exists(INSTALLATION_ID))
        self.assertFalse(self.store.pending_revocation_ids())

        self.client.exchange_result = replace(
            self.client.exchange_result, athlete_id="55", access_token="different-athlete",
        )
        authorize(paused, INSTALLATION_ID)
        paused.athlete_routes(INSTALLATION_ID, page=1)
        self.assertEqual(self.client.routes_calls[-1][:2], ("55", "different-athlete"))
        sharing.athlete_routes(dev_installation, development=True, page=1)
        self.assertEqual(self.client.routes_calls[-1][:2], ("44", "same-athlete"))
        self.assertFalse(self.store.pending_revocation_ids())

    def test_upgraded_store_preserves_owner_view_for_older_controllers(self):
        owner_grant = "strava_shared_owner"
        first = "inst_v2_" + "b" * 32
        both_scopes = bundle(expires_at=int(self.clock()) + 3600)
        self.store.put_connection(
            owner_grant, both_scopes, connected_at=self.clock(), link=("development", INSTALLATION_ID)
        )
        self.store.put_connection(
            "strava_athlete_random", replace(both_scopes, athlete_id="55"),
            connected_at=self.clock(), link=("development", first),
        )

        upgraded = StravaIntegrationStore(self.store.path, key_ring=self.ring, clock=self.clock)
        self.assertEqual(
            upgraded.use_connection_link("development", INSTALLATION_ID), (owner_grant, True)
        )
        with sqlite3.connect(self.store.path) as connection:
            legacy_write = (
                "UPDATE shared_owner_links SET last_used_at = ? "
                "WHERE deployment_channel = ? AND installation_id = ? RETURNING allows_private_routes"
            )
            self.assertEqual(
                connection.execute(legacy_write, (self.clock(), "development", INSTALLATION_ID)).fetchone(),
                (1,),
            )
            self.assertIsNone(
                connection.execute(legacy_write, (self.clock(), "development", first)).fetchone()
            )

    def test_provider_mutations_time_out_when_another_process_holds_lock(self):
        with self.store.serialize_provider_mutations(maintenance=True):
            with patch("map_platform.strava_integrations._PROVIDER_LOCK_WAIT_SECONDS", 0.05):
                with self.assertRaises(StravaIntegrationError) as caught:
                    with self.store.serialize_provider_mutations():
                        self.fail("A second writer should not enter the lock")
            self.assertEqual(caught.exception.status_code, 503)
        with self.store.serialize_provider_mutations():
            pass

    def test_scope_reduction_is_persisted_for_all_links_to_the_athlete(self):
        production = replace(config(self.ring), deployment_channel="production", return_scheme="bikecomputer")
        service = StravaIntegrationService(
            config=production, store=self.store, client=self.client, clock=self.clock,
            development_open=True,
        )
        first = "inst_v2_" + "b" * 32

        def authorize(installation, scope, *, development=False):
            self.authorize(service, installation, scope, development=development)

        authorize(INSTALLATION_ID, "read,read_all")
        self.assertTrue(service.connection_status(INSTALLATION_ID)["canReadPrivateRoutes"])
        self.client.exchange_result = replace(self.client.exchange_result, refresh_token="newer-token")
        authorize(first, "read", development=True)
        grant_id = self.store.athlete_grant_id("44")
        self.assertEqual(self.store.connection(grant_id).bundle.refresh_token, "newer-token")
        self.assertEqual(self.store.use_connection_link("production", INSTALLATION_ID), (grant_id, False))
        self.assertFalse(service.connection_status(INSTALLATION_ID)["canReadPrivateRoutes"])

        authorize(first, "read,read_all", development=True)
        self.assertTrue(service.connection_status(first, development=True)["canReadPrivateRoutes"])
        self.assertFalse(service.connection_status(INSTALLATION_ID)["canReadPrivateRoutes"])

    def authorize(
        self, service, installation, scope, *,
        development=False, purpose="routeImport", confirm=True,
    ):
        """Sign in. ``confirm`` plays the app returning from Strava's page."""
        started = service.start_oauth(installation, development=development, purpose=purpose)
        state = parse_qs(urlparse(started.web_authorization_url).query)["state"][0]
        result = service.complete_oauth(state=state, code="code", scope=scope, denied=False)
        self.assertEqual(result.result, "connected")
        if confirm and result.confirmation is not None:
            service.confirm_sign_in(
                installation, session_id=result.session_id,
                confirmation=result.confirmation, development=development,
            )
        return result

    FULL_SCOPES = "read,read_all,activity:read,activity:read_all,activity:write"

    def connect_phone(self, service, installation, *, athlete="44", token="access", confirm=True):
        """The one sign-in, approved by ``athlete`` on Strava's page."""
        self.client.exchange_result = replace(
            self.client.exchange_result, athlete_id=athlete, access_token=token,
            expires_at=int(self.clock()) + 6 * 60 * 60,
        )
        started = service.start_oauth(installation, purpose="connect")
        state = parse_qs(urlparse(started.web_authorization_url).query)["state"][0]
        returned = service.complete_oauth(
            state=state, code="code", scope=self.FULL_SCOPES, denied=False,
        )
        self.assertEqual(returned.result, "connected")
        # The one sign-in is always held for its app's confirmation.
        self.assertIsNotNone(returned.confirmation)
        if confirm:
            service.confirm_sign_in(
                installation, session_id=returned.session_id,
                confirmation=returned.confirmation,
            )
        return returned

    def test_one_sign_in_asks_for_every_permission_and_reports_its_authorization(self):
        service = self.own_connections()
        self.connect_phone(service, INSTALLATION_ID, confirm=False)
        self.assertEqual(self.client.full_access_requests[-1], True)
        # Until the app confirms it, the sign-in has changed nothing.
        self.assertFalse(service.connection_status(INSTALLATION_ID)["connected"])

        self.connect_phone(service, INSTALLATION_ID)
        status = service.connection_status(INSTALLATION_ID)
        self.assertTrue(status["connected"])
        # Released apps reject any other scope in this list.
        self.assertEqual(status["grantedScopes"], ["read", "read_all"])
        authorization = status["authorization"]
        self.assertRegex(authorization["id"], r"^auth_[A-Za-z0-9_-]{32}$")
        self.assertEqual(authorization["grantedScopes"], sorted(self.FULL_SCOPES.split(",")))
        self.assertTrue(authorization["signInConfirmed"])
        self.assertEqual(authorization["otherPhones"], 0)
        # The one sign-in records no upload consent of its own.
        self.assertFalse(status["canUploadActivities"])
        self.assertNotIn("ended", status)

        # A later sign-in by the same athlete keeps the authorization's ID.
        self.connect_phone(service, INSTALLATION_ID, token="newer")
        self.assertEqual(
            service.connection_status(INSTALLATION_ID)["authorization"]["id"],
            authorization["id"],
        )

    def test_routes_only_sign_in_asks_for_the_route_scopes_as_before(self):
        service = self.own_connections()
        service.start_oauth(INSTALLATION_ID, purpose="routeImport")
        self.assertEqual(self.client.full_access_requests[-1], False)
        self.assertEqual(self.client.upload_scope_requests[-1], False)

    def test_a_later_route_sign_in_is_served_with_its_own_scope_list(self):
        # Apps from before the one sign-in reject any other list, even under a
        # grant that reads activities (plan, decision 14).
        service = self.own_connections()
        first, second = INSTALLATION_ID, "inst_v2_" + "b" * 32
        self.connect_phone(service, first)
        self.connect_phone(service, second)
        service.start_oauth(second, purpose="routeImport")
        self.assertEqual(self.client.full_access_requests[-1], False)
        service.start_oauth(second, purpose="rideUpload")
        self.assertEqual(self.client.full_access_requests[-1], False)

    def test_phones_of_one_rider_share_the_authorization_until_the_last_leaves(self):
        service = self.own_connections()
        first, second = INSTALLATION_ID, "inst_v2_" + "b" * 32
        self.connect_phone(service, first)
        self.connect_phone(service, second)
        known = service.connection_status(first)["authorization"]["id"]
        self.assertEqual(service.connection_status(second)["authorization"]["id"], known)
        self.assertEqual(service.connection_status(first)["authorization"]["otherPhones"], 1)

        left = service.disconnect(first)
        self.assertEqual(
            (left["otherPhones"], left["serverDeleted"], left["authorizationId"]),
            (1, False, known),
        )
        self.assertEqual(self.client.revoke_count, 0)
        self.assertTrue(service.connection_status(second)["connected"])

        last = service.disconnect(second)
        self.assertEqual(
            (last["otherPhones"], last["serverDeleted"], last["revocationPending"]),
            (0, True, False),
        )
        self.assertEqual(self.client.revoke_count, 1)
        ended = service.connection_status(second, authorization_id=known)["ended"]
        self.assertEqual(ended["authorizationId"], known)
        self.assertEqual(ended["reason"], "disconnected")
        self.assertIsNotNone(ended["deletedAt"])
        self.assertIsNone(self.store.active_grant_for_authorization(known))

    def test_disconnect_replay_cannot_unlink_the_next_authorization(self):
        service = self.own_connections()
        self.connect_phone(service, INSTALLATION_ID)
        previous = service.connection_status(INSTALLATION_ID)["authorization"]["id"]
        for _ in range(2):
            result = service.disconnect_bound(INSTALLATION_ID, previous)
            self.assertTrue(result["serverDeleted"])
        self.connect_phone(service, INSTALLATION_ID)
        current = service.connection_status(INSTALLATION_ID)["authorization"]["id"]
        self.assertNotEqual(previous, current)
        replay = service.disconnect_bound(INSTALLATION_ID, previous)
        self.assertTrue(replay["connectionChanged"])
        self.assertEqual(service.connection_status(INSTALLATION_ID)["authorization"]["id"], current)
        self.assertEqual(self.client.revoke_count, 1)

    def test_a_phone_dropped_from_a_live_authorization_learns_it_was_idle(self):
        service = self.own_connections()
        first, second = INSTALLATION_ID, "inst_v2_" + "b" * 32
        self.connect_phone(service, first)
        self.connect_phone(service, second)
        known = service.connection_status(first)["authorization"]["id"]
        self.clock.value += 20 * 24 * 60 * 60
        service.connection_status(second)
        self.clock.value += 15 * 24 * 60 * 60
        service.maintenance()

        status = service.connection_status(first, authorization_id=known)
        self.assertFalse(status["connected"])
        self.assertEqual(status["ended"]["reason"], "idle")
        self.assertIsNone(status["ended"]["deletedAt"])
        self.assertTrue(service.connection_status(second)["connected"])

    def test_a_phone_that_left_a_live_authorization_learns_it_disconnected(self):
        service = self.own_connections()
        first, second = INSTALLATION_ID, "inst_v2_" + "b" * 32
        self.connect_phone(service, first)
        self.connect_phone(service, second)
        known = service.connection_status(first)["authorization"]["id"]
        answer = service.disconnect(first)
        self.assertFalse(answer["serverDeleted"])
        self.clock.value += 60
        status = service.connection_status(first, authorization_id=known)
        self.assertFalse(status["connected"])
        self.assertEqual(status["ended"]["reason"], "disconnected")
        self.assertIsNotNone(status["ended"]["endedAt"])
        self.assertIsNone(status["ended"]["deletedAt"])
        # Another phone that never held it is told nothing.
        stranger = service.connection_status("inst_v2_" + "c" * 32, authorization_id=known)
        self.assertNotIn("ended", stranger)
        # Once the authorization itself ends, its ending answers instead.
        service.disconnect(second)
        ended = service.connection_status(first, authorization_id=known)["ended"]
        self.assertEqual(ended["reason"], "disconnected")
        self.assertIsNotNone(ended["deletedAt"])

    def test_an_authorization_no_phone_used_ends_as_idle_and_is_deleted(self):
        service = self.own_connections()
        self.connect_phone(service, INSTALLATION_ID)
        known = service.connection_status(INSTALLATION_ID)["authorization"]["id"]
        self.clock.value += 31 * 24 * 60 * 60
        service.maintenance()

        ended = service.connection_status(INSTALLATION_ID, authorization_id=known)["ended"]
        self.assertEqual(ended["reason"], "idle")
        self.assertIsNotNone(ended["deletedAt"])
        self.assertEqual(self.client.revoke_count, 1)

    def test_last_disconnect_while_strava_is_away_is_finished_by_maintenance(self):
        service = self.own_connections()
        self.connect_phone(service, INSTALLATION_ID)
        known = service.connection_status(INSTALLATION_ID)["authorization"]["id"]
        self.client.revoke_error = StravaClientError("strava_temporarily_unavailable", status_code=503)

        result = service.disconnect(INSTALLATION_ID)
        self.assertEqual((result["revocationPending"], result["serverDeleted"]), (True, False))
        self.assertFalse(service.connection_status(INSTALLATION_ID)["connected"])
        ended = service.connection_status(INSTALLATION_ID, authorization_id=known)["ended"]
        self.assertEqual((ended["reason"], ended["deletedAt"]), ("disconnected", None))

        self.client.revoke_error = None
        self.assertEqual(service.maintenance()["completedRevocations"], 1)
        ended = service.connection_status(INSTALLATION_ID, authorization_id=known)["ended"]
        self.assertEqual(ended["reason"], "disconnected")
        self.assertIsNotNone(ended["deletedAt"])

    def test_disconnect_everywhere_ends_the_authorization_for_every_phone(self):
        service = self.own_connections()
        first, second = INSTALLATION_ID, "inst_v2_" + "b" * 32
        self.connect_phone(service, first)
        self.connect_phone(service, second)
        known = service.connection_status(first)["authorization"]["id"]

        result = service.disconnect_everywhere(second)
        self.assertEqual(
            (result["authorizationId"], result["serverDeleted"], result["revocationPending"]),
            (known, True, False),
        )
        self.assertEqual(self.client.revoke_count, 1)
        for phone in (first, second):
            status = service.connection_status(phone, authorization_id=known)
            self.assertFalse(status["connected"])
            self.assertEqual(status["ended"]["reason"], "disconnectedEverywhere")
            self.assertIsNotNone(status["ended"]["deletedAt"])
        with self.assertRaises(StravaIntegrationError) as caught:
            service.disconnect_everywhere(first)
        self.assertEqual(caught.exception.status_code, 401)

    def test_disconnect_everywhere_needs_a_sign_in_this_phone_confirmed(self):
        # Production in its default confirmation mode does not hold the
        # route-import sign-ins of released apps, so their links are unconfirmed.
        service = self.open_production()
        rider, forwarded = INSTALLATION_ID, "inst_v2_" + "b" * 32
        self.authorize(service, rider, "read,read_all")
        self.authorize(service, forwarded, "read,read_all")
        self.assertFalse(service.connection_status(forwarded)["authorization"]["signInConfirmed"])
        with self.assertRaises(StravaIntegrationError) as caught:
            service.disconnect_everywhere(forwarded)
        self.assertEqual(
            (caught.exception.code, caught.exception.status_code),
            ("strava_sign_in_unconfirmed", 403),
        )
        self.assertEqual(self.client.revoke_count, 0)
        self.assertTrue(service.connection_status(rider)["connected"])

        # A sign-in this phone confirms makes the link its own.
        self.authorize(service, forwarded, self.FULL_SCOPES, purpose="connect")
        self.assertTrue(service.connection_status(forwarded)["authorization"]["signInConfirmed"])
        service.disconnect_everywhere(forwarded)
        self.assertFalse(service.connection_status(rider)["connected"])

    def test_disconnect_everywhere_while_strava_is_away_stops_every_phone_at_once(self):
        service = self.own_connections()
        first, second = INSTALLATION_ID, "inst_v2_" + "b" * 32
        self.connect_phone(service, first)
        self.connect_phone(service, second)
        self.client.revoke_error = StravaClientError("strava_rate_limited", status_code=429)

        result = service.disconnect_everywhere(first)
        self.assertEqual((result["revocationPending"], result["serverDeleted"]), (True, False))
        for phone in (first, second):
            self.assert_upload_refused(service, phone, "strava_not_connected")
        self.client.revoke_error = None
        self.assertEqual(service.maintenance()["completedRevocations"], 1)

    def test_a_new_athlete_on_an_owned_connection_gets_a_new_authorization(self):
        self.store.put_connection(
            INSTALLATION_ID, bundle(expires_at=int(self.clock()) + 3600), connected_at=self.clock(),
        )
        first_id = self.store.connection(INSTALLATION_ID).authorization_id
        self.store.put_connection(
            INSTALLATION_ID, bundle(expires_at=int(self.clock()) + 7200), connected_at=self.clock(),
        )
        self.assertEqual(self.store.connection(INSTALLATION_ID).authorization_id, first_id)
        self.assertIsNone(self.store.ending(first_id))

        other = replace(bundle(expires_at=int(self.clock()) + 3600), athlete_id="55")
        self.store.put_connection(INSTALLATION_ID, other, connected_at=self.clock())
        second_id = self.store.connection(INSTALLATION_ID).authorization_id
        self.assertNotEqual(second_id, first_id)
        ending = self.store.ending(first_id)
        self.assertEqual(ending.reason, "disconnected")
        self.assertIsNotNone(ending.deleted_at)

    def test_a_refused_sign_in_write_records_no_ending(self):
        grant = "strava_athlete_random"
        self.store.put_connection(
            grant, bundle(expires_at=int(self.clock()) + 3600), connected_at=self.clock(),
            link=("production", INSTALLATION_ID),
        )
        known = self.store.connection(grant).authorization_id
        self.store.unlink_connection("production", INSTALLATION_ID)
        self.assertEqual(self.store.ending(known).reason, "disconnected")
        # A linked sign-in cannot take over a row that is being revoked. The
        # refusal must leave no trace of a deletion that never happened.
        with self.assertRaises(StravaIntegrationError):
            self.store.put_connection(
                grant, bundle(expires_at=int(self.clock()) + 7200), connected_at=self.clock(),
                link=("production", "inst_v2_" + "b" * 32),
            )
        self.assertIsNone(self.store.ending(known).deleted_at)
        self.assertEqual(
            self.store.connection(grant, include_pending=True).authorization_id, known,
        )

    def test_an_authorization_strava_refused_ends_as_revoked(self):
        self.connect()
        record = self.store.connection(INSTALLATION_ID)
        self.store.delete_rejected_connection(record)
        ending = self.store.ending(record.authorization_id)
        self.assertEqual(ending.reason, "revoked")
        self.assertIsNotNone(ending.deleted_at)

    def test_endings_are_forgotten_ninety_days_after_deletion(self):
        service = self.own_connections()
        self.connect_phone(service, INSTALLATION_ID)
        known = service.connection_status(INSTALLATION_ID)["authorization"]["id"]
        service.disconnect(INSTALLATION_ID)
        self.clock.value += STRAVA_ENDED_AUTHORIZATION_RETENTION_SECONDS - 60
        service.maintenance()
        self.assertIsNotNone(self.store.ending(known))
        self.clock.value += 120
        service.maintenance()
        self.assertIsNone(self.store.ending(known))
        self.assertNotIn(
            "ended", service.connection_status(INSTALLATION_ID, authorization_id=known),
        )
        # Nothing but Bicino's own ID, the reason and two times is kept.
        with sqlite3.connect(self.store.path) as connection:
            columns = [
                row[1] for row in
                connection.execute("PRAGMA table_info(strava_ended_authorizations)")
            ]
        self.assertEqual(columns, ["authorization_id", "reason", "ended_at", "deleted_at"])

    def test_a_phone_that_switched_athletes_is_not_told_it_was_idle(self):
        service = self.own_connections()
        first, second = INSTALLATION_ID, "inst_v2_" + "b" * 32
        self.connect_phone(service, first)
        self.connect_phone(service, second)
        known = service.connection_status(first)["authorization"]["id"]
        self.connect_phone(service, first, athlete="55", token="other")
        status = service.connection_status(first, authorization_id=known)
        self.assertNotEqual(status["authorization"]["id"], known)
        self.assertNotIn("ended", status)
        self.assertTrue(service.connection_status(second)["connected"])

    def test_an_unknown_authorization_id_tells_nothing(self):
        service = self.own_connections()
        self.connect_phone(service, INSTALLATION_ID)
        for unknown in ("auth_" + "x" * 32, "not-an-id"):
            self.assertNotIn(
                "ended", service.connection_status(INSTALLATION_ID, authorization_id=unknown),
            )

    def open_production(self, mode="on", *, sign_in_confirmation="development"):
        return StravaIntegrationService(
            config=replace(
                config(
                    self.ring, activity_upload_mode=mode,
                    sign_in_confirmation_mode=sign_in_confirmation,
                ),
                deployment_channel="production", return_scheme="bikecomputer",
            ),
            store=self.store, client=self.client, clock=self.clock, development_open=True,
        )

    def assert_confirmation_refused(self, service, installation, session_id, confirmation,
                                    *, development=False, code="strava_oauth_session_invalid"):
        with self.assertRaises(StravaIntegrationError) as caught:
            service.confirm_sign_in(
                installation, session_id=session_id, confirmation=confirmation,
                development=development,
            )
        self.assertEqual(caught.exception.code, code)

    def test_a_sign_in_takes_effect_only_when_the_app_that_started_it_confirms(self):
        # Strava's redirect ends in whichever browser opened the sign-in link.
        # The confirmation goes back only with that browser, so only the app
        # it returns to can finish the sign-in.
        service = self.open_production()
        sender, other = INSTALLATION_ID, "inst_v2_" + "b" * 32
        upload_scopes = "read,read_all,activity:write"

        opened = self.authorize(service, sender, upload_scopes, purpose="rideUpload", confirm=False)
        self.assertRegex(opened.confirmation, r"\A[A-Za-z0-9_-]{43}\Z")
        self.assertNotIn(opened.confirmation, repr(opened))
        # Held: Strava has not even been asked for tokens yet.
        self.assertEqual(self.client.exchanged_codes, [])
        self.assertFalse(service.connection_status(sender)["connected"])
        self.assert_upload_refused(service, sender, "strava_not_connected")

        # One attempt per sign-in: after a wrong value the right one is void too.
        self.assert_confirmation_refused(service, sender, opened.session_id, "x" * 43)
        self.assert_confirmation_refused(service, sender, opened.session_id, opened.confirmation)
        self.assertFalse(service.connection_status(sender)["connected"])
        self.assertEqual(self.client.exchanged_codes, [])

        # Another installation cannot use it, and trying leaves it intact.
        signed_in = self.authorize(
            service, sender, upload_scopes, purpose="rideUpload", confirm=False,
        )
        self.assert_confirmation_refused(
            service, other, signed_in.session_id, signed_in.confirmation,
        )
        self.assert_confirmation_refused(
            service, sender, signed_in.session_id, signed_in.confirmation,
            development=True,
        )
        self.assert_confirmation_refused(service, sender, "not-a-session", "x" * 43)
        self.assert_confirmation_refused(service, sender, signed_in.session_id, "short")
        self.assertEqual(self.client.exchanged_codes, [])
        status = service.confirm_sign_in(
            sender, session_id=signed_in.session_id, confirmation=signed_in.confirmation,
        )
        self.assertTrue(status["connected"])
        self.assertTrue(status["canUploadActivities"])
        self.assertEqual(self.client.exchanged_codes, ["code"])
        self.assertEqual(service.activity_upload_token(sender).access_token, "access-one")
        # It works once.
        self.assert_confirmation_refused(
            service, sender, signed_in.session_id, signed_in.confirmation,
        )
        self.assertEqual(self.client.exchanged_codes, ["code"])

        # It has to arrive within minutes of the sign-in.
        late = self.authorize(service, other, upload_scopes, purpose="rideUpload", confirm=False)
        self.clock.value += 5 * 60
        self.assert_confirmation_refused(service, other, late.session_id, late.confirmation)
        self.assertFalse(service.connection_status(other)["connected"])

        # The same holds for an app that just reconnects for routes, and for a
        # Bicino Dev installation, under the default switch.
        for development in (False, True):
            with self.subTest(development=development):
                kept = self.authorize(
                    service, sender, "read,read_all", purpose="routeImport",
                    development=development, confirm=False,
                )
                self.assertIsNotNone(kept.confirmation)
                self.assertTrue(service.connection_status(sender)["canUploadActivities"])
        # A production installation that never uploaded still signs in at the
        # callback until the switch is on, and gets no confirmation.
        routes_only = self.authorize(service, other, "read,read_all", purpose="routeImport")
        self.assertIsNone(routes_only.confirmation)
        self.assertTrue(service.connection_status(other)["connected"])

    def forwarded_route_sign_in(self, service, *, development=False):
        """Rider B uploads from their own phone; A forwards a route sign-in link."""
        rider, sender = "inst_v2_" + "b" * 32, INSTALLATION_ID
        upload_scopes = "read,read_all,activity:write"
        self.client.exchange_result = replace(
            self.client.exchange_result, athlete_id="77", access_token="access-of-b",
            refresh_token="refresh-of-b", expires_at=int(self.clock()) + 6 * 60 * 60,
        )
        self.authorize(service, rider, upload_scopes, purpose="rideUpload")
        rider_status = service.connection_status(rider)
        self.assertTrue(rider_status["canUploadActivities"])
        self.assertTrue(rider_status["canReadPrivateRoutes"])
        rider_grant = self.store.use_connection_link_access("production", rider)
        rider_tokens = self.store.connection(rider_grant[0] if rider_grant else rider)
        exchanged = list(self.client.exchanged_codes)

        # A asks for routes only. A has no grant yet, so the link asks Strava
        # for exactly the two route scopes, and B approves it in B's browser.
        started = service.start_oauth(sender, development=development, purpose="routeImport")
        query = parse_qs(urlparse(started.web_authorization_url).query)
        self.assertEqual(self.client.upload_scope_requests[-1], False)
        returned = service.complete_oauth(
            state=query["state"][0], code="code-approved-by-b", scope="read,read_all",
            denied=False,
        )
        return rider, sender, rider_grant, rider_tokens, exchanged, returned

    def test_a_forwarded_route_sign_in_gives_the_sender_nothing_and_leaves_the_rider_untouched(self):
        cases = (
            # Production, once the switch is on for everyone.
            ("production", lambda: self.open_production(sign_in_confirmation="on"), False),
            # A Bicino Dev installation under the default switch.
            ("bicino-dev", self.open_production, True),
            # A deployment where each connection belongs to one installation.
            ("own-connections", self.own_connections, False),
        )
        for name, make_service, development in cases:
            with self.subTest(case=name):
                self.tearDown()
                self.setUp()
                service = make_service()
                channel = "development" if development else (
                    "production" if service.config.deployment_channel == "production"
                    else "development"
                )
                rider, sender, rider_grant, rider_tokens, exchanged, returned = (
                    self.forwarded_route_sign_in(service, development=development)
                )
                # B's browser is told to return to Bicino with the confirmation.
                self.assertEqual(returned.result, "connected")
                self.assertIsNotNone(returned.confirmation)

                # Bicino asked Strava for nothing, and stored no trace of B.
                self.assertEqual(self.client.exchanged_codes, exchanged)
                for stored in self.store.path.parent.glob(self.store.path.name + "*"):
                    self.assertNotIn(b"code-approved-by-b", stored.read_bytes())

                # A is not linked to B's authorization and can do nothing with it.
                self.assertIsNone(self.store.use_connection_link_access(channel, sender))
                self.assertFalse(self.store.connection_exists(sender))
                status = service.connection_status(sender, development=development)
                self.assertFalse(status["connected"])
                self.assertFalse(status["canUploadActivities"])
                for attempt in (
                    lambda: service.athlete_routes(sender, page=1, development=development),
                    lambda: service.fetch_route(sender, ROUTE_ID, development=development),
                    lambda: service.validate_route(sender, ROUTE_ID, development=development),
                    lambda: service.activity_upload_token(sender, development=development),
                ):
                    with self.assertRaises(StravaIntegrationError) as caught:
                        attempt()
                    self.assertEqual(caught.exception.code, "strava_not_connected")
                self.assertEqual(self.client.routes_calls, [])

                # B's own app may receive the return, but cannot use it either.
                self.assert_confirmation_refused(
                    service, rider, returned.session_id, returned.confirmation,
                )
                # A cannot guess it, and the guess ends the sign-in.
                self.assert_confirmation_refused(
                    service, sender, returned.session_id, "A" * 43, development=development,
                )
                self.assert_confirmation_refused(
                    service, sender, returned.session_id, returned.confirmation,
                    development=development,
                )

                # B's scopes, tokens and upload consent are exactly as before.
                self.assertEqual(
                    self.store.use_connection_link_access("production", rider), rider_grant,
                )
                after = self.store.connection(rider_grant[0] if rider_grant else rider)
                self.assertEqual(after.bundle, rider_tokens.bundle)
                self.assertEqual(after.token_revision, rider_tokens.token_revision)
                self.assertEqual(after.allows_activity_upload, rider_tokens.allows_activity_upload)
                rider_status = service.connection_status(rider)
                self.assertTrue(rider_status["canUploadActivities"])
                self.assertTrue(rider_status["canReadPrivateRoutes"])
                self.assertEqual(rider_status["grantedScopes"], ["read", "read_all"])
                self.assertEqual(service.activity_upload_token(rider).access_token, "access-of-b")
                self.assertEqual(self.client.exchanged_codes, exchanged)

                # The held code goes with its expired session.
                self.clock.value += 15 * 60
                service.maintenance()
                with sqlite3.connect(self.store.path) as connection:
                    self.assertEqual(
                        connection.execute(
                            "SELECT COUNT(*) FROM oauth_sessions WHERE held_ciphertext IS NOT NULL"
                        ).fetchone(),
                        (0,),
                    )

    def test_an_app_that_cannot_confirm_is_refused_before_it_reaches_strava(self):
        # Released apps send no purpose and reject the confirmation in the
        # return address. Where sign-ins must be confirmed, they are told to
        # update instead of being sent through Strava's page for nothing.
        cases = (
            (self.open_production(sign_in_confirmation="on"), INSTALLATION_ID, False),
            (self.open_production(), INSTALLATION_ID, True),
            (self.service, INSTALLATION_ID, False),
        )
        for service, installation, development in cases:
            with self.subTest(channel=service.config.deployment_channel, development=development):
                requests = len(self.client.upload_scope_requests)
                with self.assertRaises(StravaIntegrationError) as caught:
                    service.start_oauth(installation, development=development)
                self.assertEqual(caught.exception.code, "strava_app_update_required")
                self.assertEqual(caught.exception.status_code, 403)
                self.assertEqual(len(self.client.upload_scope_requests), requests)
        # Until the switch is on, a production installation of a released app
        # signs in as before, at the callback and without uploads.
        released = self.open_production()
        started = released.start_oauth(INSTALLATION_ID)
        state = parse_qs(urlparse(started.web_authorization_url).query)["state"][0]
        returned = released.complete_oauth(
            state=state, code="code", scope="read,read_all", denied=False,
        )
        self.assertEqual((returned.result, returned.confirmation), ("connected", None))
        self.assertTrue(released.connection_status(INSTALLATION_ID)["connected"])

        # A sign-in started before the switch was turned on and approved after
        # it is held too; such an app cannot confirm it, so it fails closed.
        started = released.start_oauth("inst_v2_" + "c" * 32)
        state = parse_qs(urlparse(started.web_authorization_url).query)["state"][0]
        returned = self.open_production(sign_in_confirmation="on").complete_oauth(
            state=state, code="code", scope="read,read_all", denied=False,
        )
        self.assertIsNotNone(returned.confirmation)
        self.assertFalse(released.connection_status("inst_v2_" + "c" * 32)["connected"])

    def test_a_failed_exchange_after_confirmation_ends_the_sign_in(self):
        service = self.open_production(sign_in_confirmation="on")
        held = self.authorize(service, INSTALLATION_ID, "read,read_all", confirm=False)
        self.client.exchange_error = StravaClientError(
            "strava_temporarily_unavailable", status_code=503,
        )
        self.assert_confirmation_refused(
            service, INSTALLATION_ID, held.session_id, held.confirmation,
            code="strava_temporarily_unavailable",
        )
        self.client.exchange_error = None
        # The code may be spent at Strava; the rider signs in again.
        self.assert_confirmation_refused(
            service, INSTALLATION_ID, held.session_id, held.confirmation,
        )
        self.assertFalse(service.connection_status(INSTALLATION_ID)["connected"])
        self.client.exchange_error = StravaClientError("strava_invalid_response", status_code=502)
        held = self.authorize(service, INSTALLATION_ID, "read,read_all", confirm=False)
        self.assert_confirmation_refused(
            service, INSTALLATION_ID, held.session_id, held.confirmation,
        )
        self.client.exchange_error = None
        self.authorize(service, INSTALLATION_ID, "read,read_all")
        self.assertTrue(service.connection_status(INSTALLATION_ID)["connected"])

        # A held sign-in whose stored code cannot be read is refused, not used.
        held = self.authorize(service, INSTALLATION_ID, "read,read_all", confirm=False)
        with sqlite3.connect(self.store.path) as connection:
            connection.execute(
                "UPDATE oauth_sessions SET held_ciphertext = X'00' WHERE session_id = ?",
                (held.session_id,),
            )
        exchanged = len(self.client.exchanged_codes)
        self.assert_confirmation_refused(
            service, INSTALLATION_ID, held.session_id, held.confirmation,
        )
        self.assertEqual(len(self.client.exchanged_codes), exchanged)

    def test_consent_left_by_a_rollback_does_not_return_with_the_scope(self):
        service = self.open_production()
        first, second = INSTALLATION_ID, "inst_v2_" + "b" * 32
        upload_scopes = "read,read_all,activity:write"
        self.authorize(service, first, upload_scopes, purpose="rideUpload")
        grant = self.store.use_connection_link_access("production", first)[0]

        # The controller before ride upload rewrites the tokens without the
        # scope and knows nothing of the consent column.
        self.store.put_connection(
            grant, bundle(expires_at=int(self.clock()) + 3600), connected_at=self.clock(),
            link=("production", second),
        )
        with sqlite3.connect(self.store.path) as connection:
            connection.execute("UPDATE strava_athlete_links SET allows_activity_upload = 1")
        self.assertFalse(service.connection_status(first)["canUploadActivities"])

        # Back on this controller, another installation regains the scope. The
        # first one's old consent must not come back with it.
        self.authorize(service, second, upload_scopes, purpose="rideUpload")
        self.assertTrue(service.connection_status(second)["canUploadActivities"])
        self.assertFalse(service.connection_status(first)["canUploadActivities"])
        self.assert_upload_refused(service, first, "strava_activity_scope_required")

    def test_upload_token_gives_no_installation_private_routes_it_was_not_allowed(self):
        service = self.open_production()
        public_only, full = INSTALLATION_ID, "inst_v2_" + "b" * 32

        # This rider unticked private routes on Strava's page.
        self.authorize(service, public_only, "read,activity:write", purpose="rideUpload")
        status = service.connection_status(public_only)
        self.assertTrue(status["canUploadActivities"])
        self.assertFalse(status["canReadPrivateRoutes"])
        service.activity_upload_token(public_only)

        # The same athlete's other installation allows them. The shared token
        # now reads private routes, so the first installation no longer gets it.
        self.authorize(service, full, "read,read_all,activity:write", purpose="rideUpload")
        self.assertTrue(service.connection_status(full)["canUploadActivities"])
        service.activity_upload_token(full)
        status = service.connection_status(public_only)
        self.assertFalse(status["canReadPrivateRoutes"])
        self.assertFalse(status["canUploadActivities"])
        self.assert_upload_refused(service, public_only, "strava_activity_scope_required")

        # Signing in again and allowing them brings its uploads back.
        self.authorize(service, public_only, "read,read_all,activity:write")
        self.assertTrue(service.connection_status(public_only)["canUploadActivities"])
        service.activity_upload_token(public_only)

    def test_narrowing_the_mode_ends_uploads_that_were_already_agreed(self):
        on, development_only, off = (
            self.open_production(mode) for mode in ("on", "development", "off")
        )
        upload_scopes = "read,read_all,activity:write"
        self.authorize(on, INSTALLATION_ID, upload_scopes, purpose="rideUpload")
        self.assertTrue(on.connection_status(INSTALLATION_ID)["canUploadActivities"])

        # Its consent and the grant's scope are both still stored.
        for narrowed in (development_only, off):
            status = narrowed.connection_status(INSTALLATION_ID)
            self.assertFalse(status["activityUploadAvailable"])
            self.assertFalse(status["canUploadActivities"])
            self.assert_upload_refused(
                narrowed, INSTALLATION_ID, "strava_activity_upload_unavailable",
            )
        self.assertTrue(on.connection_status(INSTALLATION_ID)["canUploadActivities"])

        # A sign-in begun while uploads were offered and confirmed after they
        # were withdrawn connects for routes and records no consent.
        for narrowed in (off, development_only):
            with self.subTest(mode=narrowed.config.activity_upload_mode):
                self.authorize(on, INSTALLATION_ID, upload_scopes, purpose="rideUpload")
                self.assertTrue(on.connection_status(INSTALLATION_ID)["canUploadActivities"])
                pending = self.authorize(
                    on, INSTALLATION_ID, upload_scopes, purpose="rideUpload", confirm=False,
                )
                status = narrowed.confirm_sign_in(
                    INSTALLATION_ID, session_id=pending.session_id,
                    confirmation=pending.confirmation,
                )
                self.assertTrue(status["connected"])
                self.assertFalse(status["canUploadActivities"])
                self.assertFalse(on.connection_status(INSTALLATION_ID)["canUploadActivities"])

    def own_connections(self):
        """One deployment and no bridge: each connection belongs to one installation."""
        return StravaIntegrationService(
            config=config(self.ring, activity_upload_mode="on"),
            store=self.store, client=self.client, clock=self.clock,
        )

    def sign_in_as(self, service, installation, *, athlete, token, scope, confirm=True):
        """Start a sign-in that another Strava account approves.

        With ``confirm`` the app confirms it, as when the rider switched
        accounts in their own browser; without it, the link was forwarded.
        """
        started = service.start_oauth(installation, purpose="rideUpload")
        state = parse_qs(urlparse(started.web_authorization_url).query)["state"][0]

        def complete():
            self.client.exchange_result = replace(
                self.client.exchange_result, athlete_id=athlete, access_token=token,
                expires_at=int(self.clock()) + 6 * 60 * 60,
            )
            returned = service.complete_oauth(
                state=state, code="code", scope=scope, denied=False,
            )
            if confirm and returned.confirmation is not None:
                service.confirm_sign_in(
                    installation, session_id=returned.session_id,
                    confirmation=returned.confirmation,
                )
            return returned

        return complete

    def test_joining_a_grant_that_already_uploads_gives_no_uploads(self):
        # The rider already uploads from one phone and signs in for routes on
        # another. That installation joins the shared grant without uploads.
        service = self.open_production()
        rider, second_phone = INSTALLATION_ID, "inst_v2_" + "b" * 32
        upload_scopes = "read,read_all,activity:write"
        self.authorize(service, rider, upload_scopes, purpose="rideUpload")
        self.assertTrue(service.connection_status(rider)["canUploadActivities"])

        for development in (False, True):
            with self.subTest(development=development):
                self.authorize(
                    service, second_phone, upload_scopes, development=development,
                )
                status = service.connection_status(second_phone, development=development)
                self.assertTrue(status["connected"])
                self.assertFalse(status["canUploadActivities"])
                self.assert_upload_refused(
                    service, second_phone, "strava_activity_scope_required",
                    development=development,
                )
                self.assertTrue(service.connection_status(rider)["canUploadActivities"])
                service.activity_upload_token(rider)

    def test_a_held_sign_in_applies_its_own_approval_when_confirmed(self):
        service = self.open_production()
        first, second = INSTALLATION_ID, "inst_v2_" + "b" * 32
        opened = self.authorize(
            service, first, "read,read_all,activity:write", purpose="rideUpload", confirm=False,
        )
        # An app from before ride upload signs the same athlete in for routes
        # while the first sign-in waits. Confirming it afterwards applies what
        # that sign-in approved, so the first installation uploads and the
        # second, which asked for routes only, does not.
        self.authorize(service, second, "read,read_all", purpose=None)
        self.assertTrue(service.confirm_sign_in(
            first, session_id=opened.session_id, confirmation=opened.confirmation,
        )["canUploadActivities"])
        self.assertTrue(service.connection_status(second)["connected"])
        self.assertFalse(service.connection_status(second)["canUploadActivities"])

    def test_an_installations_own_connection_uploads_only_for_its_confirmed_sign_in(self):
        service = self.own_connections()
        upload_scopes = "read,read_all,activity:write"

        opened = self.authorize(
            service, INSTALLATION_ID, upload_scopes, purpose="rideUpload", confirm=False,
        )
        self.assertFalse(service.connection_status(INSTALLATION_ID)["connected"])
        self.assert_upload_refused(service, INSTALLATION_ID, "strava_not_connected")
        self.assertTrue(service.confirm_sign_in(
            INSTALLATION_ID, session_id=opened.session_id,
            confirmation=opened.confirmation,
        )["canUploadActivities"])
        self.assertEqual(service.activity_upload_token(INSTALLATION_ID).access_token, "access-one")

        # A sign-in link opened by another athlete changes nothing.
        forwarded = self.sign_in_as(
            service, INSTALLATION_ID, athlete="77", token="access-of-another-rider",
            scope="read,read_all,activity:write", confirm=False,
        )
        self.assertEqual(forwarded().result, "connected")
        self.assertEqual(self.store.connection(INSTALLATION_ID).bundle.athlete_id, "44")
        self.assertEqual(service.activity_upload_token(INSTALLATION_ID).access_token, "access-one")

        # The connection is rewritten in place by its next confirmed sign-in.
        # When that is another athlete's who unticked uploads, the earlier
        # consent must not carry over.
        switched = self.sign_in_as(
            service, INSTALLATION_ID, athlete="77", token="access-of-another-rider",
            scope="read,read_all",
        )
        switched()
        self.assertEqual(self.store.connection(INSTALLATION_ID).bundle.athlete_id, "77")
        self.assertFalse(service.connection_status(INSTALLATION_ID)["canUploadActivities"])
        self.assert_upload_refused(service, INSTALLATION_ID, "strava_activity_scope_required")

    def test_a_sign_in_that_lands_during_a_token_request_cannot_borrow_the_old_consent(self):
        # The token request checked the consent, then waited for a refresh.
        # Meanwhile the rider confirmed a sign-in with another Strava account
        # that did not allow uploads. The tokens it returns are that athlete's;
        # the consent it checked was for the tokens before.
        service = self.own_connections()
        self.authorize(
            service, INSTALLATION_ID, "read,read_all,activity:write", purpose="rideUpload",
        )
        self.assertTrue(service.connection_status(INSTALLATION_ID)["canUploadActivities"])
        complete = self.sign_in_as(
            service, INSTALLATION_ID, athlete="77", token="access-of-another-rider",
            scope="read,read_all",
        )
        wait_for_tokens = service._usable_connection

        def sign_in_lands_first(*args, **kwargs):
            service._usable_connection = wait_for_tokens
            self.assertEqual(complete().result, "connected")
            return wait_for_tokens(*args, **kwargs)

        service._usable_connection = sign_in_lands_first
        self.assert_upload_refused(service, INSTALLATION_ID, "strava_activity_scope_required")
        self.assertEqual(self.store.connection(INSTALLATION_ID).bundle.athlete_id, "77")
        self.assertFalse(service.connection_status(INSTALLATION_ID)["canUploadActivities"])

    def test_a_kept_confirmation_applies_only_its_own_approval(self):
        # An installation keeps the confirmation of its own sign-in unused and
        # gets another athlete to approve a second one. Confirming the first
        # applies only the first: the other athlete's sign-in is never used.
        for name, mark, make_service in (
            ("own", "c", self.own_connections), ("shared", "d", self.open_production),
        ):
            with self.subTest(connection=name):
                installation = "inst_v2_" + mark * 32
                service = make_service()
                self.client.exchange_result = replace(self.client.exchange_result, athlete_id="44")
                kept = self.authorize(
                    service, installation, "read,read_all,activity:write",
                    purpose="rideUpload", confirm=False,
                )
                forwarded = self.sign_in_as(
                    service, installation, athlete="77", token="access-of-another-rider",
                    scope="read,read_all,activity:write", confirm=False,
                )()
                self.client.exchange_result = replace(
                    self.client.exchange_result, athlete_id="44", access_token="access-one",
                )
                self.assertTrue(service.confirm_sign_in(
                    installation, session_id=kept.session_id, confirmation=kept.confirmation,
                )["canUploadActivities"])
                self.assertIsNone(self.store.athlete_grant_id("77"))
                self.assertEqual(
                    service.activity_upload_token(installation).access_token, "access-one",
                )
                self.assert_confirmation_refused(
                    service, installation, forwarded.session_id, "B" * 43,
                )

    def assert_upload_refused(self, service, installation, code, *, development=False):
        with self.assertRaises(StravaIntegrationError) as caught:
            service.activity_upload_token(installation, development=development)
        self.assertEqual(caught.exception.code, code)

    def test_ride_upload_consent_belongs_to_one_installation_of_a_shared_grant(self):
        production = replace(
            config(self.ring, activity_upload_mode="on"),
            deployment_channel="production", return_scheme="bikecomputer",
        )
        service = StravaIntegrationService(
            config=production, store=self.store, client=self.client, clock=self.clock,
            development_open=True,
        )
        uploader, route_only = INSTALLATION_ID, "inst_v2_" + "b" * 32
        upload_scopes = "read,read_all,activity:write"

        self.authorize(service, route_only, "read,read_all", development=True)
        self.assertEqual(self.client.upload_scope_requests, [False])
        self.authorize(service, uploader, upload_scopes, purpose="rideUpload")
        self.assertEqual(self.client.upload_scope_requests, [False, True])

        status = service.connection_status(uploader)
        self.assertTrue(status["canUploadActivities"])
        # Released apps reject any scope they do not know in this list.
        self.assertEqual(status["grantedScopes"], ["read", "read_all"])
        token = service.activity_upload_token(uploader)
        self.assertEqual(token.access_token, "access-one")
        self.assertNotIn("access-one", repr(token))

        # The other installation shares the athlete's token but never agreed
        # to uploads, so it gets neither the permission nor the token.
        other = service.connection_status(route_only, development=True)
        self.assertTrue(other["activityUploadAvailable"])
        self.assertFalse(other["canUploadActivities"])
        self.assert_upload_refused(
            service, route_only, "strava_activity_scope_required", development=True,
        )

        # Its route-only reconnect keeps asking Strava for the scope the grant
        # already has, and its own consent stays off.
        self.authorize(service, route_only, upload_scopes, development=True)
        self.assertEqual(self.client.upload_scope_requests[-1], True)
        self.assertFalse(service.connection_status(route_only, development=True)["canUploadActivities"])
        self.assertTrue(service.connection_status(uploader)["canUploadActivities"])

        # A later reconnect by the uploader keeps the consent it already gave.
        self.authorize(service, uploader, upload_scopes)
        self.assertTrue(service.connection_status(uploader)["canUploadActivities"])

    def test_app_released_before_ride_upload_is_only_ever_asked_for_route_scopes(self):
        production = replace(
            config(self.ring, activity_upload_mode="on"),
            deployment_channel="production", return_scheme="bikecomputer",
        )
        dev_installation = "inst_v2_" + "b" * 32
        service = StravaIntegrationService(
            config=production, store=self.store, client=self.client, clock=self.clock,
            development_owner=(dev_installation, "44"),
        )
        upload_scopes = "read,read_all,activity:write"
        self.authorize(service, INSTALLATION_ID, "read,read_all", purpose=None)
        self.authorize(
            service, dev_installation, upload_scopes, development=True, purpose="rideUpload",
        )
        self.assertTrue(
            service.connection_status(dev_installation, development=True)["canUploadActivities"]
        )

        # The released app sends no purpose and rejects any other scope list in
        # the sign-in address, so it must get exactly the route scopes, and its
        # sign-in must still succeed on the grant it shares.
        self.authorize(service, INSTALLATION_ID, "read,read_all", purpose=None)
        self.assertEqual(self.client.upload_scope_requests[-1], False)
        self.assertTrue(service.connection_status(INSTALLATION_ID)["connected"])
        self.assertFalse(
            service.connection_status(dev_installation, development=True)["canUploadActivities"]
        )
        self.assert_upload_refused(
            service, dev_installation, "strava_activity_scope_required", development=True,
        )

        # A Bicino Dev build from before sign-in confirmation cannot confirm,
        # so it is told to update before it reaches Strava.
        self.authorize(
            service, dev_installation, upload_scopes, development=True, purpose="rideUpload",
        )
        requests = len(self.client.upload_scope_requests)
        with self.assertRaises(StravaIntegrationError) as caught:
            service.start_oauth(dev_installation, development=True)
        self.assertEqual(caught.exception.code, "strava_app_update_required")
        self.assertEqual(len(self.client.upload_scope_requests), requests)
        self.assertTrue(
            service.connection_status(dev_installation, development=True)["canUploadActivities"]
        )
        # Route permissions on the shared grant stay protected as before.
        held = self.authorize(
            service, dev_installation, "read", development=True, confirm=False,
        )
        self.assert_confirmation_refused(
            service, dev_installation, held.session_id, held.confirmation, development=True,
        )
        self.assertTrue(
            service.connection_status(dev_installation, development=True)["canReadPrivateRoutes"]
        )

    def test_losing_the_upload_scope_ends_upload_for_every_installation_of_the_athlete(self):
        production = replace(
            config(self.ring, activity_upload_mode="on"),
            deployment_channel="production", return_scheme="bikecomputer",
        )
        service = StravaIntegrationService(
            config=production, store=self.store, client=self.client, clock=self.clock,
            development_open=True,
        )
        newcomer = "inst_v2_" + "c" * 32
        self.authorize(
            service, INSTALLATION_ID, "read,read_all,activity:write", purpose="rideUpload",
        )
        self.assertTrue(service.connection_status(INSTALLATION_ID)["canUploadActivities"])

        # A first connection cannot know which athlete will sign in, so it asks
        # for routes only. Strava then holds one narrower authorization.
        self.authorize(service, newcomer, "read,read_all")
        self.assertEqual(self.client.upload_scope_requests[-1], False)
        self.assertFalse(service.connection_status(INSTALLATION_ID)["canUploadActivities"])
        self.assert_upload_refused(service, INSTALLATION_ID, "strava_activity_scope_required")

        # The rider who unticks the upload box on Strava's page gets no consent.
        self.authorize(service, INSTALLATION_ID, "read,read_all", purpose="rideUpload")
        self.assertEqual(self.client.upload_scope_requests[-1], True)
        self.assertFalse(service.connection_status(INSTALLATION_ID)["canUploadActivities"])

    def test_route_only_connection_never_records_the_upload_scope(self):
        # A connection owned by one installation: Strava's redirect passes
        # through the rider's browser, so a scope nobody asked for is dropped.
        self.authorize(self.service, INSTALLATION_ID, "read,read_all,activity:write")
        self.assertEqual(
            self.store.connection(INSTALLATION_ID).bundle.granted_scopes, ("read", "read_all"),
        )
        self.assertFalse(self.service.connection_status(INSTALLATION_ID)["canUploadActivities"])
        self.assert_upload_refused(
            self.service, INSTALLATION_ID, "strava_activity_scope_required",
        )

        self.authorize(
            self.service, INSTALLATION_ID, "read,read_all,activity:write", purpose="rideUpload",
        )
        self.assertTrue(self.service.connection_status(INSTALLATION_ID)["canUploadActivities"])
        # Once given, a route reconnect keeps the consent and asks for the scope.
        self.authorize(self.service, INSTALLATION_ID, "read,read_all,activity:write")
        self.assertEqual(self.client.upload_scope_requests[-1], True)
        self.assertTrue(self.service.connection_status(INSTALLATION_ID)["canUploadActivities"])

    def test_upload_token_is_fresh_enough_for_one_upload(self):
        self.client.exchange_result = replace(
            self.client.exchange_result, expires_at=int(self.clock()) + 6 * 60 * 60,
        )
        self.authorize(
            self.service, INSTALLATION_ID, "read,read_all,activity:write", purpose="rideUpload",
        )
        token = self.service.activity_upload_token(INSTALLATION_ID)
        self.assertEqual(token.access_token, "access-one")
        self.assertEqual(self.client.refresh_count, 0)

        # Ten minutes left is enough for a route import but not for an upload
        # and its status checks, so the token is renewed first.
        self.clock.value += 6 * 60 * 60 - 10 * 60
        self.service.athlete_routes(INSTALLATION_ID, page=1)
        self.assertEqual(self.client.refresh_count, 0)
        self.client.refresh_result = replace(
            self.client.refresh_result, expires_at=int(self.clock()) + 6 * 60 * 60,
        )
        token = self.service.activity_upload_token(INSTALLATION_ID)
        self.assertEqual(token.access_token, "access-two")
        self.assertEqual(self.client.refresh_count, 1)
        self.assertTrue(token.expires_at.endswith("Z"))
        # The renewed token keeps the permission; the refresh token stays here.
        self.assertIn(
            "activity:write", self.store.connection(INSTALLATION_ID).bundle.granted_scopes,
        )
        self.assertFalse(hasattr(token, "refresh_token"))

        self.assert_upload_refused(self.service, "inst_v2_" + "d" * 32, "strava_not_connected")

    def test_upload_using_the_connection_keeps_it_from_idle_revocation(self):
        self.authorize(
            self.service, INSTALLATION_ID, "read,read_all,activity:write", purpose="rideUpload",
        )
        self.clock.value += 60
        self.service.activity_upload_token(INSTALLATION_ID)
        self.assertEqual(self.store.connection(INSTALLATION_ID).last_used_at, self.clock())

    def test_upload_mode_decides_who_may_ask_for_the_permission(self):
        def service_for(mode, channel="production"):
            return StravaIntegrationService(
                config=replace(
                    config(self.ring, activity_upload_mode=mode),
                    deployment_channel=channel, return_scheme="bikecomputer",
                ),
                store=self.store, client=self.client, clock=self.clock,
                development_open=channel == "production",
            )

        development_only = service_for("development")
        with self.assertRaises(StravaIntegrationError) as caught:
            development_only.start_oauth(INSTALLATION_ID, purpose="rideUpload")
        self.assertEqual(caught.exception.code, "strava_activity_upload_unavailable")
        self.assertEqual(caught.exception.status_code, 404)
        self.assertFalse(development_only.connection_status(INSTALLATION_ID)["activityUploadAvailable"])
        self.assert_upload_refused(
            development_only, INSTALLATION_ID, "strava_activity_upload_unavailable",
        )

        tester = "inst_v2_" + "b" * 32
        self.authorize(
            development_only, tester, "read,read_all,activity:write",
            development=True, purpose="rideUpload",
        )
        self.assertTrue(
            development_only.connection_status(tester, development=True)["canUploadActivities"]
        )
        # The same athlete's production app shares the token. Its first sign-in
        # asks for routes only and narrows the grant; the tester reconnects.
        self.authorize(development_only, INSTALLATION_ID, "read,read_all")
        self.assertEqual(self.client.upload_scope_requests[-1], False)
        self.assertFalse(
            development_only.connection_status(tester, development=True)["canUploadActivities"]
        )
        self.authorize(development_only, tester, "read,read_all,activity:write",
                       development=True, purpose="rideUpload")
        # From then on the production app's reconnect keeps the scope, so the
        # tester's uploads survive, while it may not upload itself.
        self.authorize(development_only, INSTALLATION_ID, "read,read_all,activity:write")
        self.assertEqual(self.client.upload_scope_requests[-1], True)
        self.assertFalse(development_only.connection_status(INSTALLATION_ID)["canUploadActivities"])
        self.assertTrue(
            development_only.connection_status(tester, development=True)["canUploadActivities"]
        )

        # Switched off, nobody uploads and nobody is asked for the scope.
        off = service_for("off")
        self.assertFalse(off.connection_status(tester, development=True)["canUploadActivities"])
        self.assert_upload_refused(
            off, tester, "strava_activity_upload_unavailable", development=True,
        )
        with self.assertRaises(StravaIntegrationError):
            off.start_oauth(tester, development=True, purpose="rideUpload")
        off.start_oauth(tester, development=True, purpose="routeImport")
        self.assertEqual(self.client.upload_scope_requests[-1], False)

        with self.assertRaises(StravaIntegrationError) as caught:
            service_for("on").start_oauth(INSTALLATION_ID, purpose="somethingElse")
        self.assertEqual(caught.exception.status_code, 409)

    def test_store_from_the_previous_release_gains_upload_columns_without_consent(self):
        both_scopes = bundle(expires_at=int(self.clock()) + 3600)
        self.store.put_connection(
            "strava_athlete_random", both_scopes, connected_at=self.clock(),
            link=("production", INSTALLATION_ID),
        )
        with sqlite3.connect(self.store.path) as connection:
            for table in ("strava_athlete_links", "shared_owner_links"):
                connection.execute(f"ALTER TABLE {table} DROP COLUMN allows_activity_upload")
                connection.execute(f"ALTER TABLE {table} DROP COLUMN sign_in_confirmed")
            connection.execute("DROP INDEX connections_authorization")
            connection.execute("ALTER TABLE connections DROP COLUMN authorization_id")
            connection.execute("DROP TABLE strava_ended_authorizations")
            connection.execute("ALTER TABLE oauth_sessions DROP COLUMN activity_upload")
            for column in (
                "confirmation_required", "confirmation_hash", "held_key_id", "held_nonce",
                "held_ciphertext", "full_access",
            ):
                connection.execute(f"ALTER TABLE oauth_sessions DROP COLUMN {column}")
            # The release with ride upload added these two; they are unused now.
            connection.execute("ALTER TABLE oauth_sessions ADD COLUMN upload_confirmation_hash TEXT")
            connection.execute("ALTER TABLE oauth_sessions ADD COLUMN upload_confirmation_grant TEXT")
            connection.execute("ALTER TABLE connections DROP COLUMN allows_activity_upload")

        upgraded = StravaIntegrationStore(self.store.path, key_ring=self.ring, clock=self.clock)
        # A link from before is not one its own app confirmed.
        self.assertEqual(
            upgraded.use_connection_link_access("production", INSTALLATION_ID),
            ("strava_athlete_random", True, False, False),
        )
        # Every authorization from before gets an ID of its own.
        backfilled = upgraded.connection("strava_athlete_random").authorization_id
        self.assertRegex(backfilled, r"^auth_[A-Za-z0-9_-]{32}$")
        self.assertEqual(
            StravaIntegrationStore(
                self.store.path, key_ring=self.ring, clock=self.clock,
            ).connection("strava_athlete_random").authorization_id,
            backfilled,
        )
        # The previous controller names its columns, so a rollback keeps working.
        with sqlite3.connect(self.store.path) as connection:
            connection.execute(
                "INSERT INTO strava_athlete_links(deployment_channel, installation_id, grant_id,"
                " last_used_at, allows_private_routes) VALUES ('production', ?, ?, ?, 1)",
                ("inst_v2_" + "e" * 32, "strava_athlete_random", self.clock()),
            )
            connection.execute(
                "INSERT INTO oauth_sessions(session_id, state_hash, installation_id,"
                " deployment_channel, created_at, expires_at, consumed_at, terminal_result)"
                " VALUES ('oauth_legacy', 'hash', ?, 'production', 1, 2, NULL, NULL)",
                (INSTALLATION_ID,),
            )
        self.assertEqual(
            upgraded.use_connection_link_access("production", "inst_v2_" + "e" * 32),
            ("strava_athlete_random", True, False, False),
        )
        self.assertEqual(
            StravaIntegrationStore(
                self.store.path, key_ring=self.ring, clock=self.clock,
            ).use_connection_link("production", INSTALLATION_ID),
            ("strava_athlete_random", True),
        )

    def test_open_development_preserves_production_links_and_revokes_only_last_link(self):
        production = replace(config(self.ring), deployment_channel="production", return_scheme="bikecomputer")
        service = StravaIntegrationService(
            config=production, store=self.store, client=self.client, clock=self.clock,
            development_open=True,
        )
        self.store.put_connection(
            INSTALLATION_ID, bundle(expires_at=int(self.clock()) + 3600), connected_at=self.clock()
        )
        first = "inst_v2_" + "b" * 32
        second = "inst_v2_" + "c" * 32

        for installation, athlete_id in ((first, "44"), (second, "55")):
            self.client.exchange_result = replace(
                self.client.exchange_result, athlete_id=athlete_id,
                access_token=f"access-{athlete_id}", refresh_token=f"refresh-{athlete_id}",
            )
            self.authorize(service, installation, "read,read_all", development=True)

        self.assertFalse(self.store.connection_exists(INSTALLATION_ID))
        service.athlete_routes(INSTALLATION_ID, page=1)
        self.assertEqual(self.client.routes_calls[-1], ("44", "access-44", 1))
        self.assertFalse(service.disconnect(first, development=True)["revocationPending"])
        self.assertEqual(service.maintenance()["completedRevocations"], 0)
        self.assertTrue(service.connection_status(INSTALLATION_ID)["connected"])
        # The last phone's disconnect withdraws access at Strava and deletes
        # the authorization at once.
        revocations = self.client.revoke_count
        last = service.disconnect(INSTALLATION_ID)
        self.assertEqual(
            (last["revocationPending"], last["serverDeleted"], last["otherPhones"]),
            (False, True, 0),
        )
        self.assertEqual(self.client.revoke_count, revocations + 1)
        self.assertEqual(service.maintenance()["completedRevocations"], 0)
        service.athlete_routes(second, development=True, page=1)
        self.assertEqual(self.client.routes_calls[-1], ("55", "access-55", 1))

    def test_oauth_connection_and_scope_status(self):
        start = self.service.start_oauth(INSTALLATION_ID, purpose="routeImport")
        state = parse_qs(urlparse(start.web_authorization_url).query)["state"][0]

        callback = self.service.complete_oauth(
            state=state,
            code="oauth-code",
            scope="read,read_all",
            denied=False,
        )
        self.assertEqual(callback.session_id, start.session_id)
        self.assertEqual(callback.result, "connected")
        self.assertFalse(self.service.connection_status(INSTALLATION_ID)["connected"])
        status = self.service.confirm_sign_in(
            INSTALLATION_ID, session_id=callback.session_id, confirmation=callback.confirmation,
        )
        self.assertEqual(self.client.exchanged_codes, ["oauth-code"])
        self.assertEqual(status, self.service.connection_status(INSTALLATION_ID))
        self.assertTrue(status["connected"])
        self.assertTrue(status["canReadPrivateRoutes"])
        replay = self.service.complete_oauth(
            state=state,
            code="oauth-code",
            scope="read,read_all",
            denied=False,
        )
        self.assertEqual(replay.result, "invalid")

    def test_fetch_and_validation_allow_other_athletes_cycling_route(self):
        self.connect()
        self.client.metadata = StravaRouteMetadata(
            route_id=ROUTE_ID,
            athlete_id="45",
            route_type=1,
        )
        download = self.service.fetch_route(INSTALLATION_ID, ROUTE_ID)
        validation = self.service.validate_route(INSTALLATION_ID, ROUTE_ID)

        self.assertEqual(download.gpx, self.client.gpx)
        self.assertEqual(
            _timestamp(download.delete_after) - _timestamp(download.fetched_at),
            STRAVA_ROUTE_CACHE_SECONDS,
        )
        self.assertEqual(validation.route_id, ROUTE_ID)

    def test_athlete_routes_require_read_all_and_keep_credentials_server_side(self):
        self.connect()

        page = self.service.athlete_routes(INSTALLATION_ID, page=1)

        self.assertEqual(page, self.client.routes_page)
        self.assertEqual(
            self.client.routes_calls,
            [("44", "access-secret", 1)],
        )

        self.store.put_connection(
            INSTALLATION_ID,
            StravaTokenBundle(
                athlete_id="44",
                granted_scopes=("read",),
                access_token="access-secret",
                refresh_token="refresh-secret",
                expires_at=int(self.clock()) + 3_600,
            ),
            connected_at=self.clock(),
        )
        with self.assertRaises(StravaIntegrationError) as scope_error:
            self.service.athlete_routes(INSTALLATION_ID, page=1)
        self.assertEqual(scope_error.exception.code, "strava_scope_required")
        self.assertEqual(len(self.client.routes_calls), 1)

    def test_athlete_route_token_rejection_disconnects_connection(self):
        self.connect()
        self.client.routes_error = StravaClientError(
            "strava_token_rejected",
            status_code=401,
        )
        with self.assertRaises(StravaIntegrationError) as raised:
            self.service.athlete_routes(INSTALLATION_ID, page=1)
        self.assertEqual(raised.exception.code, "strava_not_connected")
        self.assertFalse(self.store.connection_exists(INSTALLATION_ID))

    def test_fetch_and_validation_reject_non_cycling_route(self):
        self.connect()
        self.client.metadata = StravaRouteMetadata(
            route_id=ROUTE_ID,
            athlete_id="45",
            route_type=2,
        )
        with self.assertRaises(StravaIntegrationError) as type_error:
            self.service.validate_route(INSTALLATION_ID, ROUTE_ID)
        self.assertEqual(type_error.exception.code, "strava_route_not_importable")

    def test_concurrent_expired_token_use_performs_one_rotating_refresh(self):
        self.store.put_connection(
            INSTALLATION_ID,
            bundle(expires_at=int(self.clock()) - 1),
            connected_at=self.clock(),
        )
        with ThreadPoolExecutor(max_workers=2) as executor:
            results = list(
                executor.map(
                    lambda _: self.service.validate_route(INSTALLATION_ID, ROUTE_ID),
                    range(2),
                )
            )

        self.assertEqual(len(results), 2)
        self.assertEqual(self.client.refresh_count, 1)
        refreshed = self.store.connection(INSTALLATION_ID)
        self.assertEqual(refreshed.bundle.refresh_token, "refresh-two")
        self.assertEqual(refreshed.token_revision, 2)

    def test_authoritative_token_rejection_disconnects_connection(self):
        self.connect()
        self.client.metadata_error = StravaClientError(
            "strava_token_rejected",
            status_code=401,
        )
        with self.assertRaises(StravaIntegrationError) as raised:
            self.service.validate_route(INSTALLATION_ID, ROUTE_ID)
        self.assertEqual(raised.exception.code, "strava_not_connected")
        self.assertFalse(self.store.connection_exists(INSTALLATION_ID))

    def test_disconnect_is_immediate_and_retryable_revocation_is_maintained(self):
        self.connect()
        self.client.revoke_error = StravaClientError(
            "strava_temporarily_unavailable",
            status_code=503,
        )
        result = self.service.disconnect(INSTALLATION_ID)
        self.assertTrue(result["disconnected"])
        self.assertTrue(result["revocationPending"])
        self.assertIsNone(self.store.connection(INSTALLATION_ID))
        self.assertEqual(self.store.pending_revocation_ids(), (INSTALLATION_ID,))

        self.client.revoke_error = None
        maintenance = self.service.maintenance()
        self.assertEqual(maintenance["completedRevocations"], 1)
        self.assertEqual(maintenance["expiredPendingRevocations"], 0)
        self.assertFalse(self.store.connection_exists(INSTALLATION_ID))

    def test_failed_revocation_credential_is_deleted_at_thirty_day_limit(self):
        self.connect()
        self.client.revoke_error = StravaClientError(
            "strava_temporarily_unavailable",
            status_code=503,
        )
        self.service.disconnect(INSTALLATION_ID)
        self.clock.value += STRAVA_PENDING_REVOCATION_SECONDS

        maintenance = self.service.maintenance()

        self.assertEqual(maintenance["completedRevocations"], 0)
        self.assertEqual(maintenance["expiredPendingRevocations"], 1)
        self.assertEqual(maintenance["pendingRevocations"], 0)
        self.assertFalse(self.store.connection_exists(INSTALLATION_ID))

    def test_expired_revocation_credential_is_deleted_without_strava_client(self):
        self.connect()
        self.client.revoke_error = StravaClientError(
            "strava_temporarily_unavailable",
            status_code=503,
        )
        self.service.disconnect(INSTALLATION_ID)
        self.clock.value += STRAVA_PENDING_REVOCATION_SECONDS
        self.service.client = None

        maintenance = self.service.maintenance()

        self.assertEqual(maintenance["expiredPendingRevocations"], 1)
        self.assertEqual(maintenance["pendingRevocations"], 0)
        self.assertFalse(self.store.connection_exists(INSTALLATION_ID))

    def test_disconnect_removes_an_undecryptable_local_connection(self):
        self.connect()
        previous = self.service.connection_status(INSTALLATION_ID)["authorization"]["id"]
        with sqlite3.connect(self.store.path) as connection:
            connection.execute(
                "UPDATE connections SET ciphertext = ? WHERE installation_id = ?",
                (b"corrupted", INSTALLATION_ID),
            )

        result = self.service.disconnect(INSTALLATION_ID)

        self.assertTrue(result["disconnected"])
        self.assertFalse(result["revocationPending"])
        self.assertTrue(result["serverDeleted"])
        self.assertEqual(result["authorizationId"], previous)
        self.assertFalse(self.store.connection_exists(INSTALLATION_ID))
        self.assertEqual(self.client.revoke_count, 0)

    def test_disconnect_bound_removes_an_undecryptable_local_connection(self):
        self.connect()
        previous = self.service.connection_status(INSTALLATION_ID)["authorization"]["id"]
        other = "auth_" + "0" * 32
        self.assertNotEqual(previous, other)
        with sqlite3.connect(self.store.path) as connection:
            connection.execute(
                "UPDATE connections SET ciphertext = ? WHERE installation_id = ?",
                (b"corrupted", INSTALLATION_ID),
            )

        mismatch = self.service.disconnect_bound(INSTALLATION_ID, other)
        self.assertTrue(mismatch["disconnected"])
        self.assertTrue(mismatch["connectionChanged"])
        self.assertFalse(mismatch["serverDeleted"])
        self.assertEqual(mismatch["authorizationId"], other)
        self.assertTrue(self.store.connection_exists(INSTALLATION_ID))

        result = self.service.disconnect_bound(INSTALLATION_ID, previous)
        self.assertTrue(result["disconnected"])
        self.assertFalse(result["revocationPending"])
        self.assertTrue(result["serverDeleted"])
        self.assertEqual(result["authorizationId"], previous)
        self.assertEqual(result["otherPhones"], 0)
        self.assertFalse(self.store.connection_exists(INSTALLATION_ID))
        self.assertEqual(self.client.revoke_count, 0)

        replay = self.service.disconnect_bound(INSTALLATION_ID, previous)
        self.assertTrue(replay["disconnected"])
        self.assertFalse(replay["revocationPending"])
        self.assertTrue(replay["serverDeleted"])
        self.assertFalse(replay["connectionChanged"])
        self.assertEqual(replay["authorizationId"], previous)

    def test_disconnect_bound_removes_an_undecryptable_linked_connection(self):
        service = self.own_connections()
        first, second = INSTALLATION_ID, "inst_v2_" + "b" * 32
        self.connect_phone(service, first)
        self.connect_phone(service, second)
        previous = service.connection_status(first)["authorization"]["id"]
        other = "auth_" + "f" * 32
        self.assertNotEqual(previous, other)
        grant_id = self.store.active_grant_for_authorization(previous)
        self.assertIsNotNone(grant_id)
        with sqlite3.connect(self.store.path) as connection:
            connection.execute(
                "UPDATE connections SET key_id = ? WHERE installation_id = ?",
                ("retired-key", grant_id),
            )

        mismatch = service.disconnect_bound(first, other)
        self.assertTrue(mismatch["disconnected"])
        self.assertTrue(mismatch["connectionChanged"])
        self.assertFalse(mismatch["serverDeleted"])
        self.assertEqual(mismatch["authorizationId"], other)
        self.assertTrue(self.store.connection_exists(grant_id))

        left = service.disconnect_bound(first, previous)
        self.assertEqual(
            (
                left["disconnected"],
                left["revocationPending"],
                left["otherPhones"],
                left["serverDeleted"],
                left["authorizationId"],
            ),
            (True, False, 1, False, previous),
        )
        self.assertTrue(self.store.connection_exists(grant_id))
        self.assertEqual(self.client.revoke_count, 0)

        first_replay = service.disconnect_bound(first, previous)
        self.assertEqual(
            (
                first_replay["disconnected"],
                first_replay["connectionChanged"],
                first_replay["otherPhones"],
                first_replay["serverDeleted"],
                first_replay["authorizationId"],
            ),
            (True, False, 1, False, previous),
        )

        last = service.disconnect_bound(second, previous)
        self.assertEqual(
            (
                last["disconnected"],
                last["revocationPending"],
                last["otherPhones"],
                last["serverDeleted"],
                last["authorizationId"],
            ),
            (True, False, 0, True, previous),
        )
        self.assertFalse(self.store.connection_exists(grant_id))
        self.assertIsNone(self.store.active_grant_for_authorization(previous))
        self.assertEqual(self.client.revoke_count, 0)

        second_replay = service.disconnect_bound(second, previous)
        self.assertEqual(
            (
                second_replay["disconnected"],
                second_replay["revocationPending"],
                second_replay["serverDeleted"],
                second_replay["connectionChanged"],
                second_replay["authorizationId"],
            ),
            (True, False, True, False, previous),
        )

    def test_idle_connection_is_revoked_by_maintenance(self):
        self.connect()
        self.clock.value += 31 * 24 * 60 * 60
        result = self.service.maintenance()
        self.assertEqual(result["markedIdleConnections"], 1)
        self.assertEqual(result["completedRevocations"], 1)
        self.assertFalse(self.store.connection_exists(INSTALLATION_ID))

    def test_idle_connection_credential_is_deleted_if_revocation_is_unavailable(self):
        self.connect()
        self.client.revoke_error = StravaClientError(
            "strava_temporarily_unavailable",
            status_code=503,
        )
        self.clock.value += 31 * 24 * 60 * 60

        result = self.service.maintenance()

        self.assertEqual(result["markedIdleConnections"], 1)
        self.assertEqual(result["completedRevocations"], 0)
        self.assertEqual(result["expiredPendingRevocations"], 1)
        self.assertFalse(self.store.connection_exists(INSTALLATION_ID))


def _timestamp(value):
    from datetime import datetime

    return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()


if __name__ == "__main__":
    unittest.main()
