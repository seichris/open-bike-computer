import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from cryptography.fernet import Fernet
from fastapi.testclient import TestClient

from app_attest_support import AppAttestTestClient
from map_platform.api import create_app
from map_platform.komoot import KomootError, KomootPartner, Publications, chrome_export, tour_link
from map_platform.strava_client import StravaHTTPResponse

LINK = "https://www.komoot.com/de-de/tour/123?share_token=private-share&ref=wtd"
GPX = b'<gpx><trk><trkseg><trkpt lat="25" lon="55"/><trkpt lat="26" lon="56"/></trkseg></trk></gpx>'
BASE = "/v1/integrations/komoot/"


class FakePartner:
    def __init__(self):
        self.responses = []
        self.requests = []

    def request(self, **kw):
        self.requests.append(kw)
        status, payload = self.responses.pop(0)
        data = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
        return StravaHTTPResponse(status, {}, data, kw["url"])


class KomootTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.catalog = Publications(self.root)
        env = patch.dict(
            os.environ,
            {
                "MAP_PLATFORM_DATA_ROOT": tmp.name,
                "MAP_PLATFORM_INSTALLATION_SECRET": "test-installation-secret-32-bytes-minimum",
                "MAP_PLATFORM_DOWNLOAD_SECRET": "test-download-secret-32-bytes-minimum",
                "MAP_PLATFORM_DEPLOYMENT_CHANNEL": "development",
                "MAP_PLATFORM_ARTIFACT_STORE": "filesystem",
                "MAP_PLATFORM_KOMOOT_ROUTE_IMPORT_LIMIT_PER_HOUR": "4",
                "KOMOOT_CLIENT_ID": "bicino-test",
                "KOMOOT_CLIENT_SECRET": "mock-client-secret",
                "KOMOOT_TOKEN_KEY": Fernet.generate_key().decode(),
            },
            clear=True,
        )
        env.start()
        self.addCleanup(env.stop)
        self.transport = FakePartner()
        attest = AppAttestTestClient()
        self.client = TestClient(
            create_app(
                komoot_transport=self.transport, app_attest_verifier=attest.verifier
            )
        )
        self.addCleanup(self.client.close)
        self.credentials = attest.issue_installation(self.client)

    def call(self, path, body=None, method="POST"):
        return self.client.request(
            method,
            BASE + path,
            params={"clientInstallationId": self.credentials["clientInstallationId"]},
            headers={
                "X-Installation-Token": self.credentials["clientInstallationToken"]
            },
            json=body,
        )

    def test_publication_requires_matching_link_and_installation(self):
        self.catalog.publish(LINK, GPX)
        self.assertEqual(self.call("routes/import", {"link": LINK}).content, GPX)
        self.assertEqual(
            self.client.post(BASE + "routes/import", json={"link": LINK}).status_code,
            422,
        )
        for link in (LINK.split("?")[0], LINK.replace("private-share", "wrong-share")):
            self.assertEqual(
                self.call("routes/import", {"link": link}).status_code, 409
            )
        self.catalog.unpublish(LINK)
        self.assertEqual(self.call("routes/import", {"link": LINK}).status_code, 409)
        self.assertEqual(self.transport.requests, [])

    def test_invalid_urls_and_invalid_republication(self):
        for link in (
            "https://evil.example/tour/123",
            "https://www.komoot.com@evil.example/tour/123",
            LINK + "&share_token=two",
            "http://komoot.com/tour/123",
        ):
            with self.assertRaises(KomootError):
                tour_link(link)
        self.catalog.publish(LINK, GPX)
        with self.assertRaises(KomootError):
            self.catalog.publish(LINK, b"<html/>")
        self.assertEqual(self.catalog.find(*tour_link(LINK)), GPX)

    def test_chrome_publisher_only_accepts_a_new_matching_download(self):
        stale = self.root / "old_123.gpx"
        stale.write_bytes(GPX)
        fresh = self.root / "today_123_tour.gpx"

        def chrome(args, *, check):
            self.assertEqual(
                args,
                [
                    "open",
                    "-a",
                    "Google Chrome",
                    "https://www.komoot.com/tour/123?share_token=private-share",
                ],
            )
            (self.root / "other_1234.gpx").write_bytes(GPX)
            fresh.write_bytes(GPX)

        with patch("map_platform.komoot.subprocess.run", side_effect=chrome):
            self.assertEqual(chrome_export(LINK, self.root), fresh)

    def test_partner_connect_refresh_export_and_disconnect(self):
        device = {
            "device_code": "device-secret",
            "user_code": "DEMO-CODE",
            "interval": 2,
            "expires_in": 120,
        }
        grant = {
            "access_token": "user-access",
            "refresh_token": "user-refresh",
            "expires_in": 900,
        }
        self.transport.responses.extend(
            [
                (200, device),
                (204, b""),
                (400, {"error": "authorization_pending"}),
                (400, {"error": "slow_down"}),
                (200, grant),
                (401, b""),
                (200, {**grant, "access_token": "renewed"}),
                (200, GPX),
                (403, b""),
            ]
        )
        second = AppAttestTestClient().issue_installation(self.client)
        with patch("map_platform.komoot.time.time", return_value=100) as clock:
            start = self.call("connection/start")
            self.assertEqual(
                start.json(), {"userCode": "DEMO-CODE", "interval": 2, "expiresIn": 120}
            )
            self.assertFalse(self.call("connection/poll").json()["connected"])
            clock.return_value = 103
            self.assertFalse(self.call("connection/poll").json()["connected"])
            clock.return_value = 106
            self.assertFalse(self.call("connection/poll").json()["connected"])
            clock.return_value = 108
            self.assertFalse(self.call("connection/poll").json()["connected"])
            clock.return_value = 114
            self.assertFalse(self.call("connection/poll").json()["connected"])
            self.assertEqual(len(self.transport.requests), 4)
            clock.return_value = 115
            self.assertTrue(self.call("connection/poll").json()["connected"])
            with patch.object(self, "credentials", second):
                self.assertFalse(
                    self.call("connection", method="GET").json()["connected"]
                )
                self.assertEqual(
                    self.call("routes/import", {"link": LINK}).status_code, 409
                )
            self.assertEqual(self.call("routes/import", {"link": LINK}).content, GPX)
            self.assertEqual(
                self.transport.requests[-1]["url"],
                "https://external-api.komoot.de/v007/tours/123.gpx?share_token=private-share",
            )
            self.assertEqual(
                self.transport.requests[-1]["headers"]["Authorization"],
                "Bearer renewed",
            )
            self.assertEqual(
                self.call("routes/import", {"link": LINK}).status_code, 403
            )
            self.assertEqual(self.call("connection", method="DELETE").status_code, 204)
            self.assertEqual(
                self.call("routes/import", {"link": LINK}).status_code, 409
            )

    def test_import_quota_is_separate_from_connection_requests(self):
        self.catalog.publish(LINK, GPX)
        for _ in range(4):
            self.assertEqual(self.call("routes/import", {"link": LINK}).status_code, 200)
        self.assertEqual(self.call("routes/import", {"link": LINK}).status_code, 429)
        self.assertEqual(self.call("connection", method="GET").status_code, 200)

    def test_record_contention_and_recovery(self):
        partner = KomootPartner(self.root)
        installation = self.credentials["clientInstallationId"]
        with partner.locked_path(installation) as path:
            self.assertEqual(self.call("connection", method="GET").status_code, 429)
        for raw in (b"truncated", partner.cipher.encrypt(b"{")):
            with self.subTest(raw_length=len(raw)):
                path.write_bytes(raw)
                with self.assertLogs("map_platform.komoot", level="WARNING"):
                    self.assertEqual(self.call("routes/import", {"link": LINK}).status_code, 409)
                self.assertEqual(self.call("connection", method="DELETE").status_code, 204)
                self.assertFalse(path.exists())

    def test_gpx_fetch_releases_lock_and_reuses_rotated_token(self):
        partner = KomootPartner(self.root, self.transport)
        installation = self.credentials["clientInstallationId"]
        with partner.record(installation) as (state, save):
            state["grant"] = {"access": "old", "refresh": "old-refresh", "expires": 4e9}
            save()

        def fetch(**kw):
            if kw["headers"]["Authorization"] == "Bearer old":
                with partner.record(installation) as (state, save):
                    state["grant"].update(access="rotated", refresh="new-refresh")
                    save()
                return StravaHTTPResponse(401, {}, b"", kw["url"])
            self.assertEqual(kw["headers"]["Authorization"], "Bearer rotated")
            with partner.locked_path(installation):
                return StravaHTTPResponse(200, {}, GPX, kw["url"])

        with patch.object(self.transport, "request", side_effect=fetch):
            self.assertEqual(partner.download(installation, *tour_link(LINK)), GPX)

    def test_denied_and_expired_codes_clear_only_pending_state(self):
        partner = KomootPartner(self.root, self.transport)
        for reason, status in (("access_denied", 403), ("expired_token", 410)):
            with partner.record("installation") as (state, save):
                state.update(grant={"access": "existing"}, pending={
                    "code": "pending", "next": 0, "interval": 2, "expires": 4e9,
                })
                save()
            self.transport.responses.append((400, {"error": reason}))
            with self.assertRaises(KomootError) as error:
                partner.poll("installation")
            self.assertEqual(error.exception.status, status)
            with partner.record("installation") as (state, _):
                self.assertEqual(state, {"grant": {"access": "existing"}})
