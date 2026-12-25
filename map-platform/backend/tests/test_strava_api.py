import base64
import html
import json
import os
import re
import tempfile
import time
import unittest
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import parse_qs, urlparse
from unittest.mock import patch

from fastapi.testclient import TestClient

from app_attest_support import AppAttestTestClient
from map_platform.api import create_app
from map_platform.strava_client import StravaHTTPResponse
from map_platform.strava_development import DEVELOPMENT_HEADER
from map_platform.strava_integrations import STRAVA_SIGN_IN_CONFIRMATION_HEADER


def return_to_app(callback_page):
    """The address Strava's return page sends the rider's browser to."""
    address = html.unescape(re.search(r'href="([^"]+)"', callback_page).group(1))
    return urlparse(address), {
        name: values[0] for name, values in parse_qs(urlparse(address).query).items()
    }


ROUTE_ID = "3009840108578231836"


class FakeTransport:
    def __init__(self):
        self.requests = []
        self.responses = []

    def queue_json(self, document, *, status=200):
        self.responses.append((status, "application/json", json.dumps(document).encode()))

    def queue_gpx(self, data=b"<gpx><rte></rte></gpx>"):
        self.responses.append((200, "application/gpx+xml", data))

    def request(self, **request):
        self.requests.append(request)
        status, content_type, body = self.responses.pop(0)
        return StravaHTTPResponse(
            status_code=status,
            headers={"content-type": content_type},
            body=body,
            final_url=request["url"],
        )


class StravaAPITests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.repo_root = Path(__file__).resolve().parents[3]
        self.transport = FakeTransport()
        self.environment = patch.dict(
            os.environ,
            {
                "MAP_PLATFORM_REPO_ROOT": str(self.repo_root),
                "MAP_PLATFORM_DATA_ROOT": self.temp.name,
                "MAP_PLATFORM_SOURCE_INDEX": str(
                    self.repo_root
                    / "map-platform"
                    / "backend"
                    / "config"
                    / "source-regions.json"
                ),
                "MAP_PLATFORM_INSTALLATION_SECRET": (
                    "test-installation-secret-32-bytes-minimum"
                ),
                "MAP_PLATFORM_DOWNLOAD_SECRET": "test-download-secret-32-bytes-minimum",
                "MAP_PLATFORM_ARTIFACT_STORE": "filesystem",
                "MAP_PLATFORM_ARTIFACT_ROOT": str(Path(self.temp.name) / "artifacts"),
                "MAP_PLATFORM_DEPLOYMENT_CHANNEL": "development",
                "MAP_PLATFORM_MAP_STREAM_ROLLOUT_MODE": "disabled",
                "MAP_PLATFORM_PREPARATION_ESTIMATES_MODE": "off",
                "MAP_PLATFORM_PUBLIC_REQUEST_LIMIT_PER_MINUTE": "10000",
                "MAP_PLATFORM_INSTALLATION_ISSUE_LIMIT_PER_DAY": "10000",
                "MAP_PLATFORM_STRAVA_ENABLED": "1",
                "MAP_PLATFORM_STRAVA_CLIENT_ID": "12345",
                "MAP_PLATFORM_STRAVA_CLIENT_SECRET": "client-secret",
                "MAP_PLATFORM_STRAVA_REDIRECT_URI": (
                    "https://maps-dev.8o.vc/v1/integrations/strava/oauth/callback"
                ),
                "MAP_PLATFORM_STRAVA_TOKEN_KEY_ID": "test-key",
                "MAP_PLATFORM_STRAVA_TOKEN_KEY_BASE64": base64.b64encode(
                    b"k" * 32
                ).decode("ascii"),
                "MAP_PLATFORM_STRAVA_PREVIOUS_TOKEN_KEYS": "",
                "MAP_PLATFORM_STRAVA_CONNECTION_IDLE_TTL_DAYS": "30",
                "MAP_PLATFORM_STRAVA_OAUTH_START_LIMIT_PER_HOUR": "10000",
                "MAP_PLATFORM_STRAVA_ROUTE_IMPORT_LIMIT_PER_HOUR": "10000",
                "MAP_PLATFORM_STRAVA_ROUTE_LIST_LIMIT_PER_HOUR": "10000",
                "MAP_PLATFORM_STRAVA_ROUTE_VALIDATION_LIMIT_PER_HOUR": "10000",
                "MAP_PLATFORM_STRAVA_DISCONNECT_LIMIT_PER_HOUR": "10000",
            },
            clear=True,
        )
        self.environment.start()
        self.app_attest = AppAttestTestClient()
        self.client = TestClient(
            create_app(
                strava_transport=self.transport,
                app_attest_verifier=self.app_attest.verifier,
            )
        )
        self.credential = self.app_attest.issue_installation(self.client)
        self.assertIsInstance(self.credential, dict)
        self.params = {
            "clientInstallationId": self.credential["clientInstallationId"]
        }
        self.headers = {
            "X-Installation-Token": self.credential["clientInstallationToken"]
        }

    def tearDown(self):
        self.client.close()
        self.environment.stop()
        self.temp.cleanup()

    def confirm_sign_in(self, client, installation, returned):
        return client.post(
            "/v1/integrations/strava/oauth/confirm",
            params=installation["params"] | {"sessionId": returned["sessionId"]},
            headers=installation["headers"] | {
                STRAVA_SIGN_IN_CONFIRMATION_HEADER: returned["confirmation"],
            },
        )

    def connect(self, *, scope="read,read_all", purpose="routeImport", confirm=True):
        started = self.client.post(
            "/v1/integrations/strava/oauth/start",
            params=self.params | ({"purpose": purpose} if purpose else {}),
            headers=self.headers,
        )
        self.assertEqual(started.status_code, 200)
        start = started.json()
        state = parse_qs(urlparse(start["webAuthorizationUrl"]).query)["state"][0]
        # Strava is asked for tokens at the callback, or for a held sign-in
        # only once the app confirms it.
        self.transport.queue_json(
            {
                "token_type": "Bearer",
                "access_token": "access-token",
                "refresh_token": "refresh-token",
                "expires_at": 2_100_000_000,
                "athlete": {"id": 44},
            }
        )
        callback = self.client.get(
            "/v1/integrations/strava/oauth/callback",
            params={"state": state, "code": "oauth-code", "scope": scope},
        )
        self.assertEqual(callback.status_code, 200)
        self.assertIn("result=connected", callback.text)
        self.returned = return_to_app(callback.text)[1]
        if "confirmation" in self.returned:
            if confirm:
                confirmed = self.confirm_sign_in(
                    self.client, {"params": self.params, "headers": self.headers}, self.returned,
                )
                self.assertEqual(confirmed.status_code, 200)
            else:
                self.transport.responses.pop()
        return start

    def test_shared_registration_restricts_development_and_shares_owner_grant(self):
        prefix = "/v1/integrations/strava"
        bridge_secret = "a" * 43
        bridge_environment = {
            "MAP_PLATFORM_STRAVA_DEVELOPMENT_BRIDGE_SECRET": bridge_secret,
            "MAP_PLATFORM_STRAVA_DEVELOPMENT_INSTALLATION": self.params["clientInstallationId"],
        }
        other_credential = self.app_attest.issue_installation(self.client)
        other_params = {"clientInstallationId": other_credential["clientInstallationId"]}
        other_headers = {"X-Installation-Token": other_credential["clientInstallationToken"]}

        with patch.dict(os.environ, bridge_environment | {
            "MAP_PLATFORM_DATA_ROOT": str(Path(self.temp.name) / "production"),
            "MAP_PLATFORM_DEPLOYMENT_CHANNEL": "production",
            "MAP_PLATFORM_STRAVA_REDIRECT_URI": f"https://maps.8o.vc{prefix}/oauth/callback",
            "MAP_PLATFORM_STRAVA_DEVELOPMENT_ATHLETE": "44",
        }):
            production_app = create_app(
                strava_transport=self.transport, app_attest_verifier=self.app_attest.verifier
            )
        with patch.dict(os.environ, bridge_environment | {
            "MAP_PLATFORM_STRAVA_ENABLED": "0",
            "MAP_PLATFORM_STRAVA_CLIENT_ID": "",
            "MAP_PLATFORM_STRAVA_CLIENT_SECRET": "",
            "MAP_PLATFORM_STRAVA_REDIRECT_URI": "",
            "MAP_PLATFORM_STRAVA_TOKEN_KEY_ID": "",
            "MAP_PLATFORM_STRAVA_TOKEN_KEY_BASE64": "",
        }):
            development_app = create_app(
                strava_transport=self.transport, app_attest_verifier=self.app_attest.verifier
            )

        def queue_oauth(athlete_id, access_token):
            self.transport.queue_json({
                "token_type": "Bearer",
                "access_token": access_token,
                "refresh_token": f"refresh-{access_token}",
                "expires_at": 2_100_000_000,
                "athlete": {"id": athlete_id},
            })

        def finish_oauth(production, started, athlete_id, access_token, *, scope="read,read_all"):
            self.assertEqual(started.status_code, 200)
            start = started.json()
            query = parse_qs(urlparse(start["webAuthorizationUrl"]).query)
            self.assertEqual(query["redirect_uri"], [f"https://maps.8o.vc{prefix}/oauth/callback"])
            queue_oauth(athlete_id, access_token)
            return production.get(
                f"{prefix}/oauth/callback",
                params={"state": query["state"][0], "code": "code", "scope": scope},
            )

        with TestClient(production_app) as production, TestClient(development_app) as development:
            prod_credential = self.app_attest.issue_installation(production)
            prod_params = {"clientInstallationId": prod_credential["clientInstallationId"]}
            prod_headers = {"X-Installation-Token": prod_credential["clientInstallationToken"]}

            def route_to_production(transport, **request):
                target = urlparse(request["url"])
                self.assertEqual((target.scheme, target.netloc), ("https", "maps.8o.vc"))
                forwarded = dict(request["headers"])
                if target.path == f"{prefix}/oauth/confirm":
                    self.assertRegex(
                        forwarded.pop(STRAVA_SIGN_IN_CONFIRMATION_HEADER), r"\A[A-Za-z0-9_-]{43}\Z",
                    )
                if target.path.startswith(f"{prefix}/rides/"):
                    self.assertEqual(forwarded.pop("Content-Type"), "application/json")
                    self.assertIsNotNone(request["body"])
                else:
                    self.assertIsNone(request["body"])
                self.assertEqual(forwarded, {DEVELOPMENT_HEADER: bridge_secret})
                reply = production.request(
                    request["method"], f"{target.path}?{target.query}", headers=request["headers"],
                    content=request["body"],
                )
                return StravaHTTPResponse(
                    reply.status_code, dict(reply.headers), reply.content, request["url"]
                )

            with patch("map_platform.strava_development.UrllibStravaTransport.request",
                       autospec=True, side_effect=route_to_production):
                for params, headers, enabled in (
                    (self.params, self.headers, True), (other_params, other_headers, False)
                ):
                    cap = development.get("/v1/capabilities", params=params, headers=headers)
                    self.assertEqual(cap.status_code, 200)
                    self.assertEqual(cap.json()["integrations"]["stravaRouteImport"]["enabled"], enabled)
                not_owner = development.post(
                    f"{prefix}/oauth/start", params=other_params, headers=other_headers
                )
                self.assertEqual(not_owner.status_code, 404)
                forged = production.post(
                    f"{prefix}/oauth/start", params=self.params,
                    headers={DEVELOPMENT_HEADER: "incorrect"},
                )
                self.assertEqual(forged.status_code, 404)
                wrong_installation = production.post(
                    f"{prefix}/oauth/start", params=other_params,
                    headers={DEVELOPMENT_HEADER: bridge_secret},
                )
                self.assertEqual(wrong_installation.status_code, 404)
                # A Bicino Dev build that cannot confirm is told to update.
                outdated = development.post(
                    f"{prefix}/oauth/start", params=self.params, headers=self.headers
                )
                self.assertEqual(outdated.status_code, 403)
                self.assertEqual(outdated.json()["code"], "strava_app_update_required")
                me = {"params": self.params, "headers": self.headers}
                dev_start = {"params": self.params | {"purpose": "routeImport"}, "headers": self.headers}

                def confirm(callback):
                    address, returned = return_to_app(callback.text)
                    self.assertEqual(
                        (address.scheme, set(returned)),
                        ("bikecomputer-dev", {"result", "sessionId", "confirmation"}),
                    )
                    return self.confirm_sign_in(development, me, returned)

                other_login = development.post(f"{prefix}/oauth/start", **dev_start)
                rejected = confirm(finish_oauth(production, other_login, 45, "other-account"))
                self.assertEqual(rejected.status_code, 403)
                self.assertEqual(rejected.json()["code"], "strava_oauth_session_invalid")
                self.assertFalse(development.get(
                    f"{prefix}/connection", params=self.params, headers=self.headers
                ).json()["connected"])

                dev_login = development.post(f"{prefix}/oauth/start", **dev_start)
                self.assertEqual(dev_login.json()["callbackScheme"], "bikecomputer-dev")
                held = finish_oauth(production, dev_login, 44, "dev-login", scope="read")
                self.assertIn("bikecomputer-dev://strava/oauth-complete?result=connected", held.text)
                self.assertFalse(development.get(
                    f"{prefix}/connection", params=self.params, headers=self.headers
                ).json()["connected"])
                self.assertTrue(confirm(held).json()["connected"])
                self.assertFalse(production.get(
                    f"{prefix}/connection", params=prod_params, headers=prod_headers
                ).json()["connected"])

                # A released production app still signs in at the callback
                # under the default switch.
                prod_login = production.post(
                    f"{prefix}/oauth/start", params=prod_params, headers=prod_headers
                )
                self.assertEqual(
                    set(return_to_app(finish_oauth(production, prod_login, 44, "prod-login").text)[1]),
                    {"result", "sessionId"},
                )
                self.assertTrue(production.get(
                    f"{prefix}/connection", params=prod_params, headers=prod_headers
                ).json()["connected"])
                dev_status = development.get(
                    f"{prefix}/connection", params=self.params, headers=self.headers
                ).json()
                self.assertEqual(dev_status["grantedScopes"], ["read"])
                self.assertFalse(dev_status["canReadPrivateRoutes"])
                self.assertEqual(development.get(
                    f"{prefix}/routes", params=self.params, headers=self.headers
                ).status_code, 403)
                route = {"id": int(ROUTE_ID), "athlete": {"id": 44}, "type": 1}
                self.transport.queue_json(route | {"private": True})
                denied = development.post(
                    f"{prefix}/routes/{ROUTE_ID}/gpx",
                    params=self.params, headers=self.headers,
                )
                self.assertEqual(denied.status_code, 404)
                self.assertEqual(denied.json()["code"], "strava_route_unavailable")
                self.transport.queue_json(route | {"private": False})
                self.assertEqual(development.post(
                    f"{prefix}/routes/{ROUTE_ID}/validate",
                    params=self.params, headers=self.headers,
                ).status_code, 200)

                reconnect = development.post(f"{prefix}/oauth/start", **dev_start)
                self.assertEqual(
                    confirm(finish_oauth(production, reconnect, 44, "latest-login")).status_code, 200,
                )
                # A send request reaches production with its body; this
                # sign-in granted no upload, so no grant comes back.
                ended = time.time() - 3600
                asked = development.post(
                    f"{prefix}/rides/send-requests", params=self.params, headers=self.headers,
                    content=json.dumps({
                        "workoutId": "0b6f9a3e-5d2c-4c1a-9e7f-111111111111",
                        "startedAt": datetime.fromtimestamp(ended - 600, timezone.utc).isoformat(),
                        "endedAt": datetime.fromtimestamp(ended, timezone.utc).isoformat(),
                        "authorizationId": development.get(
                            f"{prefix}/connection", params=self.params, headers=self.headers,
                        ).json()["authorization"]["id"],
                        "recordId": "record-" + "a" * 16,
                    }),
                )
                self.assertEqual(asked.status_code, 200)
                self.assertEqual(asked.json()["answer"], "needsPermission")
                self.transport.queue_json([])
                listed = development.get(f"{prefix}/routes", params=self.params, headers=self.headers)
                self.assertEqual(listed.status_code, 200)
                self.assertEqual(listed.headers["cache-control"], "private, no-store")
                self.assertEqual(self.transport.requests[-1]["headers"]["Authorization"],
                                 "Bearer latest-login")
                dev_status = development.get(
                    f"{prefix}/connection", params=self.params, headers=self.headers
                ).json()
                known = dev_status["authorization"]["id"]
                # Bicino Dev confirmed its own sign-in; the released app's
                # callback sign-in on production was not held.
                self.assertTrue(dev_status["authorization"]["signInConfirmed"])
                self.assertEqual(dev_status["authorization"]["otherPhones"], 1)
                before = len(self.transport.requests)
                missing = development.delete(
                    f"{prefix}/connection/bound", params=self.params, headers=self.headers
                )
                self.assertGreaterEqual(missing.status_code, 400)
                disconnected = development.delete(
                    f"{prefix}/connection/bound", params=self.params | {"authorizationId": known},
                    headers=self.headers,
                ).json()
                self.assertEqual(
                    {key: disconnected[key] for key in (
                        "disconnected", "revocationPending", "otherPhones", "serverDeleted",
                        "authorizationId",
                    )},
                    {"disconnected": True, "revocationPending": False, "otherPhones": 1,
                     "serverDeleted": False, "authorizationId": known},
                )
                self.assertEqual(len(self.transport.requests), before)
                self.assertTrue(production.get(
                    f"{prefix}/connection", params=prod_params, headers=prod_headers
                ).json()["connected"])
                # The production phone's sign-in was not confirmed by its app.
                refused = production.delete(
                    f"{prefix}/authorization", params=prod_params, headers=prod_headers
                )
                self.assertEqual(refused.status_code, 403)
                self.assertEqual(refused.json()["code"], "strava_sign_in_unconfirmed")
                # The last phone's disconnect withdraws access at Strava at once.
                self.transport.queue_json({}, status=200)
                last_link = production.delete(
                    f"{prefix}/connection", params=prod_params, headers=prod_headers
                ).json()
                self.assertEqual(
                    (last_link["revocationPending"], last_link["serverDeleted"]), (False, True),
                )
                self.assertEqual(len(self.transport.requests), before + 1)
                self.assertTrue(self.transport.requests[-1]["url"].endswith("/oauth/revoke"))
                maint = production_app.state.strava_integration.maintenance()
                self.assertEqual(maint["completedRevocations"], 0)
                # The question about the authorization the phone knew is forwarded.
                ended = development.get(
                    f"{prefix}/connection", params=self.params | {"authorizationId": known},
                    headers=self.headers,
                ).json()["ended"]
                self.assertEqual((ended["authorizationId"], ended["reason"]), (known, "disconnected"))
                self.assertIsNotNone(ended["deletedAt"])
                gone = development.delete(
                    f"{prefix}/authorization", params=self.params, headers=self.headers
                )
                self.assertEqual(gone.status_code, 401)
                self.assertEqual(gone.json()["code"], "strava_not_connected")
                malformed = development.get(
                    f"{prefix}/connection", params=self.params | {"authorizationId": "auth_x"},
                    headers=self.headers,
                )
                self.assertEqual(malformed.status_code, 422)

    def test_open_development_uses_each_authenticated_installations_athlete(self):
        prefix = "/v1/integrations/strava"
        redirect_uri = f"https://maps.8o.vc{prefix}/oauth/callback"
        bridge = {
            "MAP_PLATFORM_STRAVA_DEVELOPMENT_ACCESS": "all",
            "MAP_PLATFORM_STRAVA_DEVELOPMENT_BRIDGE_SECRET": "a" * 43,
            "MAP_PLATFORM_STRAVA_DEVELOPMENT_INSTALLATION": self.params["clientInstallationId"],
        }
        with patch.dict(os.environ, bridge | {
            "MAP_PLATFORM_DATA_ROOT": str(Path(self.temp.name) / "open-production"),
            "MAP_PLATFORM_DEPLOYMENT_CHANNEL": "production",
            "MAP_PLATFORM_STRAVA_REDIRECT_URI": redirect_uri,
            "MAP_PLATFORM_STRAVA_DEVELOPMENT_ATHLETE": "44",
        }):
            production_app = create_app(
                strava_transport=self.transport, app_attest_verifier=self.app_attest.verifier
            )
        with patch.dict(os.environ, bridge | {
            "MAP_PLATFORM_STRAVA_ENABLED": "0",
            "MAP_PLATFORM_STRAVA_CLIENT_ID": "",
            "MAP_PLATFORM_STRAVA_CLIENT_SECRET": "",
            "MAP_PLATFORM_STRAVA_REDIRECT_URI": "",
            "MAP_PLATFORM_STRAVA_TOKEN_KEY_ID": "",
            "MAP_PLATFORM_STRAVA_TOKEN_KEY_BASE64": "",
        }):
            development_app = create_app(app_attest_verifier=self.app_attest.verifier)

        with TestClient(production_app) as production, TestClient(development_app) as development:
            def route_to_production(transport, **request):
                target = urlparse(request["url"])
                self.assertEqual((target.scheme, target.netloc), ("https", "maps.8o.vc"))
                reply = production.request(
                    request["method"], f"{target.path}?{target.query}", headers=request["headers"]
                )
                return StravaHTTPResponse(
                    reply.status_code, dict(reply.headers), reply.content, request["url"]
                )

            def authenticated_installation():
                credential = self.app_attest.issue_installation(development)
                return {
                    "params": {"clientInstallationId": credential["clientInstallationId"]},
                    "headers": {"X-Installation-Token": credential["clientInstallationToken"]},
                }

            first = authenticated_installation()
            second = authenticated_installation()
            third = authenticated_installation()
            with patch("map_platform.strava_development.UrllibStravaTransport.request",
                       autospec=True, side_effect=route_to_production):
                for installation, athlete_id in ((first, 44), (second, 55)):
                    cap = development.get("/v1/capabilities", **installation)
                    self.assertTrue(cap.json()["integrations"]["stravaRouteImport"]["enabled"])
                    start = development.post(
                        f"{prefix}/oauth/start",
                        params=installation["params"] | {"purpose": "routeImport"},
                        headers=installation["headers"],
                    )
                    self.assertEqual(start.status_code, 200)
                    query = parse_qs(urlparse(start.json()["webAuthorizationUrl"]).query)
                    self.assertEqual(query["redirect_uri"], [redirect_uri])
                    callback = production.get(f"{prefix}/oauth/callback", params={
                        "state": query["state"][0], "code": "code", "scope": "read,read_all",
                    })
                    self.assertIn("bikecomputer-dev://strava/oauth-complete?result=connected",
                                  callback.text)
                    # Held until the app confirms: Strava is asked only then.
                    self.assertFalse(
                        development.get(f"{prefix}/connection", **installation).json()["connected"]
                    )
                    self.transport.queue_json({
                        "token_type": "Bearer",
                        "access_token": f"access-{athlete_id}",
                        "refresh_token": f"refresh-{athlete_id}",
                        "expires_at": 2_100_000_000,
                        "athlete": {"id": athlete_id},
                    })
                    confirmed = self.confirm_sign_in(
                        development, installation, return_to_app(callback.text)[1],
                    )
                    self.assertEqual(confirmed.status_code, 200)
                    self.assertTrue(confirmed.json()["connected"])

                for installation, athlete_id in ((first, 44), (second, 55)):
                    self.transport.queue_json([])
                    routes = development.get(f"{prefix}/routes", **installation)
                    self.assertEqual(routes.status_code, 200)
                    self.assertEqual(routes.headers["cache-control"], "private, no-store")
                    provider_request = self.transport.requests[-1]
                    self.assertIn(f"/athletes/{athlete_id}/routes", provider_request["url"])
                    self.assertEqual(provider_request["headers"]["Authorization"],
                                     f"Bearer access-{athlete_id}")

                # Ride upload from Bicino Dev: the permission is asked for and
                # the token issued by production, through the same bridge.
                upload = development.post(
                    f"{prefix}/oauth/start",
                    params=first["params"] | {"purpose": "rideUpload"},
                    headers=first["headers"],
                )
                self.assertEqual(upload.status_code, 200)
                upload_query = parse_qs(urlparse(upload.json()["webAuthorizationUrl"]).query)
                self.assertEqual(upload_query["scope"], ["read,read_all,activity:write"])
                before_upload = len(self.transport.requests)
                callback = production.get(f"{prefix}/oauth/callback", params={
                    "state": upload_query["state"][0], "code": "code",
                    "scope": "read,read_all,activity:write",
                })
                self.transport.queue_json({
                    "token_type": "Bearer", "access_token": "upload-44",
                    "refresh_token": "refresh-44b", "expires_at": 2_100_000_000,
                    "athlete": {"id": 44},
                })
                address, returned = return_to_app(callback.text)
                self.assertEqual(
                    (address.scheme, address.netloc, address.path),
                    ("bikecomputer-dev", "strava", "/oauth-complete"),
                )
                self.assertEqual(
                    set(returned), {"result", "sessionId", "confirmation"},
                )
                # Approved, but nothing changes until the app's own
                # confirmation, which no other installation can give in its place.
                self.assertFalse(
                    development.get(f"{prefix}/connection", **first).json()["canUploadActivities"]
                )
                self.assertEqual(
                    development.post(f"{prefix}/activity-upload-token", **first).status_code, 403,
                )
                stolen = self.confirm_sign_in(development, second, returned)
                self.assertEqual(stolen.status_code, 409)
                self.assertEqual(stolen.json()["code"], "strava_oauth_session_invalid")
                malformed = self.confirm_sign_in(
                    development, first, returned | {"confirmation": "short"},
                )
                self.assertEqual(malformed.status_code, 409)
                self.assertEqual(len(self.transport.requests), before_upload)
                confirmed = self.confirm_sign_in(development, first, returned)
                self.assertEqual(confirmed.status_code, 200)
                self.assertEqual(confirmed.headers["cache-control"], "private, no-store")
                self.assertTrue(confirmed.json()["canUploadActivities"])
                self.assertEqual(self.confirm_sign_in(development, first, returned).status_code, 409)
                self.assertTrue(
                    development.get(f"{prefix}/connection", **first).json()["canUploadActivities"]
                )
                issued = development.post(f"{prefix}/activity-upload-token", **first)
                self.assertEqual(issued.status_code, 200)
                self.assertEqual(issued.headers["cache-control"], "private, no-store")
                self.assertEqual(issued.json()["accessToken"], "upload-44")
                # Another athlete's installation gets no token, and the
                # production app is not offered uploads yet.
                refused = development.post(f"{prefix}/activity-upload-token", **second)
                self.assertEqual(refused.status_code, 403)
                self.assertFalse(
                    development.get(f"{prefix}/connection", **second).json()["canUploadActivities"]
                )
                released = self.app_attest.issue_installation(production)
                released = {
                    "params": {"clientInstallationId": released["clientInstallationId"]},
                    "headers": {"X-Installation-Token": released["clientInstallationToken"]},
                }
                direct = production.post(
                    f"{prefix}/oauth/start",
                    params=released["params"] | {"purpose": "rideUpload"},
                    headers=released["headers"],
                )
                self.assertEqual(direct.status_code, 404)
                self.assertEqual(direct.json()["code"], "strava_activity_upload_unavailable")
                self.assertFalse(
                    production.get(f"{prefix}/connection", **released)
                    .json()["activityUploadAvailable"]
                )
                self.assertEqual(
                    production.post(f"{prefix}/activity-upload-token", **released).json()["code"],
                    "strava_activity_upload_unavailable",
                )
                self.assertEqual(
                    self.confirm_sign_in(production, released, returned).json()["code"],
                    "strava_oauth_session_invalid",
                )
                # The bridge secret, not the caller's word, marks a Dev caller.
                for path in ("activity-upload-token", "oauth/confirm"):
                    forged = production.post(
                        f"{prefix}/{path}", params=first["params"],
                        headers={DEVELOPMENT_HEADER: "forged"},
                    )
                    self.assertEqual(forged.status_code, 404)

                self.assertFalse(development.get(f"{prefix}/connection", **third).json()["connected"])

                # The third installation sends its route sign-in link to the
                # first rider, whose browser approves it. Nothing is asked of
                # Strava, the third gets no access, and the first rider's
                # scopes and uploads are unchanged.
                rider_before = development.get(f"{prefix}/connection", **first).json()
                requests_before = len(self.transport.requests)
                forwarded = development.post(
                    f"{prefix}/oauth/start",
                    params=third["params"] | {"purpose": "routeImport"},
                    headers=third["headers"],
                )
                forwarded_query = parse_qs(urlparse(forwarded.json()["webAuthorizationUrl"]).query)
                self.assertEqual(forwarded_query["scope"], ["read,read_all"])
                approved_elsewhere = production.get(f"{prefix}/oauth/callback", params={
                    "state": forwarded_query["state"][0], "code": "code-of-the-first-rider",
                    "scope": "read,read_all",
                })
                returned = return_to_app(approved_elsewhere.text)[1]
                self.assertEqual(returned["result"], "connected")
                self.assertEqual(len(self.transport.requests), requests_before)
                self.assertFalse(development.get(f"{prefix}/connection", **third).json()["connected"])
                self.assertEqual(development.get(f"{prefix}/routes", **third).status_code, 401)
                self.assertEqual(
                    development.post(f"{prefix}/activity-upload-token", **third).status_code, 401,
                )
                self.assertEqual(self.confirm_sign_in(development, first, returned).status_code, 409)
                self.assertEqual(
                    self.confirm_sign_in(
                        development, third, returned | {"confirmation": "A" * 43},
                    ).status_code,
                    409,
                )
                self.assertEqual(len(self.transport.requests), requests_before)
                rider_after = development.get(f"{prefix}/connection", **first).json()
                self.assertEqual(rider_after, rider_before)
                self.assertTrue(rider_after["canUploadActivities"])
                self.assertTrue(rider_after["canReadPrivateRoutes"])
                self.assertEqual(
                    development.post(f"{prefix}/activity-upload-token", **first).json()["accessToken"],
                    "upload-44",
                )

                mixed = development.get(
                    f"{prefix}/routes", params=second["params"], headers=first["headers"],
                )
                self.assertEqual(mixed.status_code, 401)
                forged = production.get(
                    f"{prefix}/routes", params=second["params"],
                    headers={DEVELOPMENT_HEADER: "forged"},
                )
                self.assertEqual(forged.status_code, 404)

    def test_capability_oauth_status_import_validate_and_disconnect(self):
        capabilities = self.client.get(
            "/v1/capabilities",
            params=self.params,
            headers=self.headers,
        )
        self.assertEqual(capabilities.status_code, 200)
        strava = capabilities.json()["integrations"]["stravaRouteImport"]
        self.assertTrue(strava["enabled"])
        self.assertEqual(strava["maximumCacheSeconds"], 604800)

        start = self.connect()
        self.assertEqual(start["callbackScheme"], "bikecomputer-dev")
        self.assertNotIn("client-secret", json.dumps(start))
        status = self.client.get(
            "/v1/integrations/strava/connection",
            params=self.params,
            headers=self.headers,
        )
        self.assertEqual(status.status_code, 200)
        self.assertEqual(status.headers["Cache-Control"], "private, no-store")
        self.assertTrue(status.json()["connected"])
        self.assertNotIn("athlete", status.text.lower())
        self.assertNotIn("access-token", status.text)

        self.transport.queue_json(
            [
                {
                    "id": int(ROUTE_ID),
                    "name": "Morning Ride",
                    "distance": 42_195.5,
                    "elevation_gain": 612.25,
                    "type": 1,
                    "private": True,
                    "description": "server-only upstream field",
                },
                {
                    "id": 101,
                    "name": "Trail Run",
                    "distance": 10_000,
                    "elevation_gain": 240,
                    "type": 2,
                },
            ]
        )
        routes = self.client.get(
            "/v1/integrations/strava/routes",
            params={**self.params, "page": 1},
            headers=self.headers,
        )
        self.assertEqual(routes.status_code, 200)
        self.assertEqual(routes.headers["Cache-Control"], "private, no-store")
        self.assertEqual(
            routes.json(),
            {
                "page": 1,
                "nextPage": None,
                "routes": [
                    {
                        "routeId": ROUTE_ID,
                        "name": "Morning Ride",
                        "distanceMeters": 42_195.5,
                        "elevationGainMeters": 612.25,
                        "type": "ride",
                    },
                    {
                        "routeId": "101",
                        "name": "Trail Run",
                        "distanceMeters": 10_000.0,
                        "elevationGainMeters": 240.0,
                        "type": "run",
                    },
                ],
            },
        )
        self.assertNotIn("athlete", routes.text.lower())
        self.assertNotIn("token", routes.text.lower())
        list_request = self.transport.requests[-1]
        self.assertIn("/athletes/44/routes?", list_request["url"])
        self.assertIn("page=1", list_request["url"])
        self.assertIn("per_page=200", list_request["url"])

        self.transport.queue_json(
            {"id": int(ROUTE_ID), "athlete": {"id": 44}, "type": 1}
        )
        self.transport.queue_gpx()
        imported = self.client.post(
            f"/v1/integrations/strava/routes/{ROUTE_ID}/gpx",
            params=self.params,
            headers=self.headers,
        )
        self.assertEqual(imported.status_code, 200)
        self.assertEqual(imported.headers["X-Bicino-Route-Provider"], "strava.route")
        self.assertEqual(imported.headers["X-Bicino-External-Route-ID"], ROUTE_ID)
        self.assertEqual(imported.headers["Cache-Control"], "private, no-store")

        self.transport.queue_json(
            {"id": int(ROUTE_ID), "athlete": {"id": 44}, "type": 1}
        )
        validated = self.client.post(
            f"/v1/integrations/strava/routes/{ROUTE_ID}/validate",
            params=self.params,
            headers=self.headers,
        )
        self.assertEqual(validated.status_code, 200)
        self.assertEqual(set(validated.json()), {"available", "checkedAt"})

        self.transport.responses.append((204, "application/json", b""))
        disconnected = self.client.delete(
            "/v1/integrations/strava/connection",
            params=self.params,
            headers=self.headers,
        )
        self.assertEqual(disconnected.status_code, 200)
        self.assertTrue(disconnected.json()["disconnected"])
        status = self.client.get(
            "/v1/integrations/strava/connection",
            params=self.params,
            headers=self.headers,
        )
        self.assertFalse(status.json()["connected"])

    def test_profile_only_names_the_confirmed_current_athlete(self):
        prefix = "/v1/integrations/strava"
        self.connect(purpose="connect")
        status = self.client.get(f"{prefix}/connection", params=self.params, headers=self.headers)
        auth = status.json()["authorization"]["id"]

        def profile(target=auth):
            return self.client.get(
                f"{prefix}/profile", params=self.params | {"authorizationId": target},
                headers=self.headers,
            )

        self.assertEqual(profile("auth_" + "0" * 32).status_code, 409)
        self.transport.queue_json({"id": 45, "firstname": "Wrong"})
        self.assertEqual(profile().status_code, 503)
        self.transport.queue_json({}, status=401)
        self.assertEqual(profile().status_code, 503)
        for username, expected in (("rider", "rider"), (None, "Lee Lane")):
            self.transport.queue_json({
                "id": 44, "username": username, "firstname": " Lee ", "lastname": "Lane",
                "email": "private@example.org",
            })
            result = profile()
            self.assertEqual(result.status_code, 200)
            self.assertEqual(result.headers["Cache-Control"], "private, no-store")
            self.assertEqual(result.json(), {"authorizationId": auth, "displayName": expected})
            self.assertTrue(self.transport.requests[-1]["url"].endswith("/api/v3/athlete"))

    def test_profile_rejects_legacy_route_sign_in(self):
        self.connect()
        reply = self.client.get(
            "/v1/integrations/strava/profile",
            params=self.params | {"authorizationId": "auth_" + "0" * 32}, headers=self.headers,
        )
        self.assertEqual(reply.status_code, 403)

    def test_one_sign_in_reports_its_authorization_and_disconnects_everywhere(self):
        prefix = "/v1/integrations/strava"
        start = self.connect(
            scope="read,read_all,activity:read,activity:read_all,activity:write",
            purpose="connect",
        )
        self.assertEqual(
            parse_qs(urlparse(start["webAuthorizationUrl"]).query)["scope"],
            ["read,read_all,activity:read,activity:read_all,activity:write"],
        )
        status = self.client.get(f"{prefix}/connection", params=self.params, headers=self.headers)
        body = status.json()
        self.assertEqual(body["grantedScopes"], ["read", "read_all"])
        self.assertEqual(
            set(body["authorization"]),
            {"id", "grantedScopes", "signInConfirmed", "otherPhones"},
        )
        self.assertTrue(body["authorization"]["signInConfirmed"])
        self.assertNotIn("athlete", status.text.lower())
        self.assertNotIn("token", status.text.lower())
        known = body["authorization"]["id"]

        self.transport.responses.append((200, "application/json", b"{}"))
        ended = self.client.delete(f"{prefix}/authorization", params=self.params, headers=self.headers)
        self.assertEqual(ended.status_code, 200)
        self.assertEqual(ended.headers["Cache-Control"], "private, no-store")
        self.assertEqual(
            ended.json(),
            {"disconnected": True, "revocationPending": False, "authorizationId": known,
             "otherPhones": 0, "serverDeleted": True},
        )
        self.assertTrue(self.transport.requests[-1]["url"].endswith("/oauth/revoke"))
        after = self.client.get(
            f"{prefix}/connection", params=self.params | {"authorizationId": known},
            headers=self.headers,
        ).json()
        self.assertFalse(after["connected"])
        self.assertEqual(after["ended"]["reason"], "disconnectedEverywhere")
        self.assertEqual(set(after["ended"]), {"authorizationId", "reason", "endedAt", "deletedAt"})

    def test_ride_send_requests_reports_and_states(self):
        prefix = "/v1/integrations/strava/rides"
        self.connect(
            scope="read,read_all,activity:read,activity:read_all,activity:write",
            purpose="connect",
        )
        authorization = self.client.get(
            "/v1/integrations/strava/connection", params=self.params, headers=self.headers,
        ).json()["authorization"]["id"]
        workout = "0b6f9a3e-5d2c-4c1a-9e7f-111111111111"
        ended = time.time() - 3600
        ride = {
            "workoutId": workout,
            "startedAt": datetime.fromtimestamp(ended - 3600, timezone.utc).isoformat(),
            "endedAt": datetime.fromtimestamp(ended, timezone.utc).isoformat(),
        }
        record = "record-" + "a" * 16
        before = len(self.transport.requests)
        granted = self.client.post(
            f"{prefix}/send-requests", params=self.params, headers=self.headers,
            content=json.dumps(ride | {"authorizationId": authorization, "recordId": record}),
        )
        self.assertEqual(granted.status_code, 200)
        self.assertEqual(granted.headers["Cache-Control"], "private, no-store")
        grant = granted.json()
        self.assertEqual(
            set(grant),
            {"answer", "sendId", "attempt", "externalId", "accessToken", "tokenExpiresAt",
             "authorizationId"},
        )
        self.assertEqual(grant["externalId"], "bicino-" + workout)
        # Nothing was asked of Strava to give the grant.
        self.assertEqual(len(self.transport.requests), before)

        reported = self.client.post(
            f"{prefix}/reports", params=self.params, headers=self.headers,
            content=json.dumps({
                "sendId": grant["sendId"], "recordId": record, "outcome": "onStrava",
                "activityId": "9007199254740993",
            }),
        )
        self.assertEqual(reported.json()["answer"], "alreadyOnStrava")
        states = self.client.post(
            f"{prefix}/states", params=self.params, headers=self.headers,
            content=json.dumps({"authorizationId": authorization, "rides": [ride]}),
        ).json()
        self.assertEqual(states["rides"][0]["workoutId"], workout)
        self.assertEqual(states["rides"][0]["claim"]["activityId"], "9007199254740993")

        invalid = self.client.post(
            f"{prefix}/send-requests", params=self.params, headers=self.headers,
            content=json.dumps(ride | {"authorizationId": authorization, "recordId": "short"}),
        )
        self.assertEqual(invalid.status_code, 422)
        self.assertEqual(invalid.json()["code"], "strava_ride_request_invalid")
        unknown = self.client.post(
            f"{prefix}/reports", params=self.params, headers=self.headers,
            content=json.dumps({
                "sendId": "send_" + "x" * 32, "recordId": record, "outcome": "unclear",
            }),
        )
        self.assertEqual(unknown.status_code, 404)

    def test_strava_events_answer_only_at_the_secret_address(self):
        secret = "e" * 40
        token = "v" * 40
        with patch.dict(os.environ, {
            "MAP_PLATFORM_STRAVA_WEBHOOK_PATH_SECRET": secret,
            "MAP_PLATFORM_STRAVA_WEBHOOK_VERIFY_TOKEN": token,
            "MAP_PLATFORM_STRAVA_WEBHOOK_SUBSCRIPTION_ID": "120475",
        }):
            client = TestClient(create_app(
                strava_transport=self.transport, app_attest_verifier=self.app_attest.verifier,
            ))
        with client:
            prefix = "/v1/integrations/strava/events"
            check = client.get(f"{prefix}/{secret}", params={
                "hub.mode": "subscribe", "hub.verify_token": token, "hub.challenge": "abc",
            })
            self.assertEqual((check.status_code, check.json()), (200, {"hub.challenge": "abc"}))
            refused = client.get(f"{prefix}/{secret}", params={
                "hub.mode": "subscribe", "hub.verify_token": "w" * 40, "hub.challenge": "abc",
            })
            self.assertEqual(refused.status_code, 403)
            body = json.dumps({
                "aspect_type": "create", "event_time": 1, "object_id": 1, "object_type": "activity",
                "owner_id": 44, "subscription_id": 120475, "updates": {},
            })
            self.assertEqual(client.post(f"{prefix}/{secret}", content=body).status_code, 200)
            self.assertEqual(client.post(f"{prefix}/{secret}", content=b"\xff").status_code, 200)
            self.assertEqual(client.post(f"{prefix}/{'f' * 40}", content=body).status_code, 404)
            self.assertEqual(client.get(f"{prefix}/{'f' * 40}").status_code, 404)
        # Without the setting the address does not exist.
        self.assertEqual(self.client.post(f"{prefix}/{secret}", content=body).status_code, 404)

    def test_ride_upload_permission_status_and_token(self):
        prefix = "/v1/integrations/strava"

        def upload_token():
            return self.client.post(
                f"{prefix}/activity-upload-token", params=self.params, headers=self.headers,
            )

        def status():
            return self.client.get(
                f"{prefix}/connection", params=self.params, headers=self.headers,
            ).json()

        self.assertEqual(upload_token().json()["code"], "strava_not_connected")

        # Connecting for routes asks Strava for nothing more than before. On a
        # development deployment every sign-in waits for the app to confirm it.
        start = self.connect()
        self.assertEqual(
            parse_qs(urlparse(start["webAuthorizationUrl"]).query)["scope"], ["read,read_all"],
        )
        self.assertEqual(set(self.returned), {"result", "sessionId", "confirmation"})
        route_only = status()
        self.assertTrue(route_only["activityUploadAvailable"])
        self.assertFalse(route_only["canUploadActivities"])
        refused = upload_token()
        self.assertEqual(refused.status_code, 403)
        self.assertEqual(refused.json()["code"], "strava_activity_scope_required")
        self.assertEqual(refused.headers["cache-control"], "private, no-store")

        # The rider who declines the upload box stays connected for routes.
        start = self.connect(scope="read,read_all", purpose="rideUpload")
        for url in (start["webAuthorizationUrl"], start["appAuthorizationUrl"]):
            self.assertEqual(
                parse_qs(urlparse(url).query)["scope"], ["read,read_all,activity:write"],
            )
        self.assertFalse(status()["canUploadActivities"])
        self.assertEqual(upload_token().status_code, 403)

        # Strava granted it, but nothing changes until the app that began the
        # sign-in confirms with what the return to the app carried.
        self.connect(scope="read,read_all,activity:write", purpose="rideUpload", confirm=False)
        self.assertEqual(set(self.returned), {"result", "sessionId", "confirmation"})
        self.assertFalse(status()["canUploadActivities"])
        self.assertEqual(upload_token().json()["code"], "strava_activity_scope_required")
        me = {"params": self.params, "headers": self.headers}
        without = self.client.post(
            f"{prefix}/oauth/confirm",
            params=self.params | {"sessionId": self.returned["sessionId"]}, headers=self.headers,
        )
        self.assertEqual(without.status_code, 409)
        self.assertEqual(without.headers["cache-control"], "private, no-store")
        self.assertEqual(
            self.client.post(
                f"{prefix}/oauth/confirm", params=self.params, headers=self.headers,
            ).status_code,
            409,
        )
        self.transport.queue_json({
            "token_type": "Bearer", "access_token": "access-token",
            "refresh_token": "refresh-token", "expires_at": 2_100_000_000,
            "athlete": {"id": 44},
        })
        confirmed = self.confirm_sign_in(self.client, me, self.returned)
        self.assertEqual(confirmed.status_code, 200)
        self.assertEqual(confirmed.headers["cache-control"], "private, no-store")
        self.assertTrue(confirmed.json()["canUploadActivities"])
        self.assertEqual(self.confirm_sign_in(self.client, me, self.returned).status_code, 409)
        self.assertNotIn(self.returned["confirmation"], confirmed.text)
        granted = status()
        self.assertTrue(granted["canUploadActivities"])
        self.assertTrue(granted["canReadPrivateRoutes"])
        # Released apps accept only these two names in this list.
        self.assertEqual(granted["grantedScopes"], ["read", "read_all"])

        # A current app keeps the permission it was given. An app released
        # before ride upload sends no purpose; it cannot confirm a sign-in and
        # is told to update.
        again = self.client.post(
            f"{prefix}/oauth/start",
            params=self.params | {"purpose": "routeImport"},
            headers=self.headers,
        ).json()
        self.assertEqual(
            parse_qs(urlparse(again["webAuthorizationUrl"]).query)["scope"],
            ["read,read_all,activity:write"],
        )
        released = self.client.post(
            f"{prefix}/oauth/start", params=self.params, headers=self.headers,
        )
        self.assertEqual(released.status_code, 403)
        self.assertEqual(released.json()["code"], "strava_app_update_required")

        requests_before = len(self.transport.requests)
        issued = upload_token()
        self.assertEqual(issued.status_code, 200)
        self.assertEqual(issued.headers["cache-control"], "private, no-store")
        self.assertEqual(
            issued.json(),
            {
                "tokenType": "Bearer",
                "accessToken": "access-token",
                "expiresAt": "2036-07-18T13:20:00.000Z",
            },
        )
        # Nothing of the ride, and no call to Strava, passes through here.
        self.assertEqual(len(self.transport.requests), requests_before)
        self.assertNotIn("refresh-token", issued.text)
        self.assertNotIn("client-secret", issued.text)

        unknown = self.client.post(
            f"{prefix}/oauth/start",
            params=self.params | {"purpose": "everything"},
            headers=self.headers,
        )
        self.assertEqual(unknown.status_code, 422)

        self.transport.responses.append((204, "application/json", b""))
        self.client.delete(f"{prefix}/connection", params=self.params, headers=self.headers)
        self.assertEqual(upload_token().json()["code"], "strava_not_connected")

    def test_ride_upload_can_be_switched_off_by_configuration(self):
        prefix = "/v1/integrations/strava"
        with patch.dict(os.environ, {"MAP_PLATFORM_STRAVA_ACTIVITY_UPLOAD": "off"}):
            app = create_app(
                strava_transport=self.transport, app_attest_verifier=self.app_attest.verifier,
            )
        with TestClient(app) as client:
            refused = client.post(
                f"{prefix}/oauth/start",
                params=self.params | {"purpose": "rideUpload"},
                headers=self.headers,
            )
            self.assertEqual(refused.status_code, 404)
            self.assertEqual(refused.json()["code"], "strava_activity_upload_unavailable")
            token = client.post(
                f"{prefix}/activity-upload-token", params=self.params, headers=self.headers,
            )
            self.assertEqual(token.status_code, 404)
            status = client.get(
                f"{prefix}/connection", params=self.params, headers=self.headers,
            ).json()
            self.assertFalse(status["activityUploadAvailable"])
            self.assertFalse(status["canUploadActivities"])
            routes_only = client.post(
                f"{prefix}/oauth/start",
                params=self.params | {"purpose": "routeImport"},
                headers=self.headers,
            )
            self.assertEqual(routes_only.status_code, 200)

    def test_upload_token_requests_are_rate_limited_per_installation(self):
        with patch.dict(os.environ, {"MAP_PLATFORM_STRAVA_UPLOAD_TOKEN_LIMIT_PER_HOUR": "2"}):
            app = create_app(
                strava_transport=self.transport, app_attest_verifier=self.app_attest.verifier,
            )
        with TestClient(app) as client:
            replies = [
                client.post(
                    "/v1/integrations/strava/activity-upload-token",
                    params=self.params, headers=self.headers,
                ).status_code
                for _ in range(3)
            ]
        self.assertEqual(replies, [401, 401, 429])

    def test_every_non_callback_endpoint_requires_installation_auth(self):
        endpoints = (
            ("post", "/v1/integrations/strava/oauth/start"),
            ("get", "/v1/integrations/strava/connection"),
            ("delete", "/v1/integrations/strava/connection"),
            ("delete", "/v1/integrations/strava/authorization"),
            ("post", "/v1/integrations/strava/oauth/confirm"),
            ("post", "/v1/integrations/strava/activity-upload-token"),
            ("post", "/v1/integrations/strava/rides/send-requests"),
            ("post", "/v1/integrations/strava/rides/reports"),
            ("post", "/v1/integrations/strava/rides/states"),
            ("get", "/v1/integrations/strava/profile"),
            ("get", "/v1/integrations/strava/routes"),
            ("post", f"/v1/integrations/strava/routes/{ROUTE_ID}/gpx"),
            ("post", f"/v1/integrations/strava/routes/{ROUTE_ID}/validate"),
        )
        for method, path in endpoints:
            with self.subTest(path=path):
                response = getattr(self.client, method)(path, params=self.params)
                self.assertEqual(response.status_code, 401)

    def test_callback_rejects_duplicate_or_inconsistent_parameters_without_exchange(self):
        started = self.client.post(
            "/v1/integrations/strava/oauth/start",
            params=self.params | {"purpose": "routeImport"},
            headers=self.headers,
        ).json()
        state = parse_qs(urlparse(started["webAuthorizationUrl"]).query)["state"][0]
        invalid = self.client.get(
            "/v1/integrations/strava/oauth/callback"
            f"?state={state}&state={state}&code=one&scope=read",
        )
        self.assertEqual(invalid.status_code, 200)
        self.assertIn("result=invalid", invalid.text)
        self.assertEqual(self.transport.requests, [])

        inconsistent = self.client.get(
            "/v1/integrations/strava/oauth/callback",
            params={
                "state": state,
                "code": "one",
                "scope": "read",
                "error": "access_denied",
            },
        )
        self.assertIn("result=invalid", inconsistent.text)
        self.assertEqual(self.transport.requests, [])

    def test_typed_upstream_failures_do_not_expose_response_body(self):
        self.connect()
        sentinel = "upstream-private-body"
        self.transport.responses.append(
            (404, "application/json", sentinel.encode("utf-8"))
        )
        unavailable = self.client.post(
            f"/v1/integrations/strava/routes/{ROUTE_ID}/gpx",
            params=self.params,
            headers=self.headers,
        )
        self.assertEqual(unavailable.status_code, 404)
        self.assertEqual(unavailable.json()["code"], "strava_route_unavailable")
        self.assertNotIn(sentinel, unavailable.text)

    def test_route_listing_maps_expired_authorization_and_missing_scope(self):
        self.connect()
        self.transport.queue_json({}, status=401)
        expired = self.client.get(
            "/v1/integrations/strava/routes",
            params=self.params,
            headers=self.headers,
        )
        self.assertEqual(expired.status_code, 401)
        self.assertEqual(expired.json()["code"], "strava_not_connected")
        status = self.client.get(
            "/v1/integrations/strava/connection",
            params=self.params,
            headers=self.headers,
        )
        self.assertFalse(status.json()["connected"])

        self.connect(scope="read")
        request_count = len(self.transport.requests)
        missing_scope = self.client.get(
            "/v1/integrations/strava/routes",
            params=self.params,
            headers=self.headers,
        )
        self.assertEqual(missing_scope.status_code, 403)
        self.assertEqual(missing_scope.json()["code"], "strava_scope_required")
        self.assertEqual(len(self.transport.requests), request_count)

    def test_route_listing_rejects_out_of_range_page_before_upstream(self):
        self.connect()
        request_count = len(self.transport.requests)
        invalid = self.client.get(
            "/v1/integrations/strava/routes",
            params={**self.params, "page": 101},
            headers=self.headers,
        )
        self.assertEqual(invalid.status_code, 422)
        self.assertEqual(len(self.transport.requests), request_count)


if __name__ == "__main__":
    unittest.main()
