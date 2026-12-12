from __future__ import annotations

import json
import logging
import os
import tempfile
import unittest
import uuid
from itertools import chain, repeat
from pathlib import Path
from unittest.mock import patch

from fastapi.testclient import TestClient

from app_attest_support import AppAttestTestClient
from map_platform.api import create_app
from map_platform.bicycle_route_service import (
    MAXIMUM_PUSH_RETRIES,
    MAXIMUM_RIDE_AROUND_SECONDS,
    PROFILES,
    RIDE_AROUND_BUDGET_SECONDS,
    BicycleRouteBusyError,
    BicycleRouteRequestError,
    BicycleRouteService,
    parse_request,
    route_size_limits,
)
from map_platform.valhalla_bicycle import (
    LongPushError,
    RouteSizeLimits,
    matched_length_tolerance_meters,
    profile_climb,
    route_from_trip,
)
from map_platform.installations import InstallationCredentialStore
from map_platform.route_elevation_providers import ElevationProviderError, ProviderHTTPResponse
from map_platform.topography_notices import routing_graph_elevation_credits

INSTALLATION_SECRET = "test-installation-secret-32-bytes-minimum"
UPSTREAM = "http://bicino-valhalla-test:8002"
FIXTURES = Path(__file__).resolve().parent / "fixtures" / "bicycle_detour"
# Recorded with Valhalla 3.9.2 (valhalla-scripted@sha256:b523b803…) from the
# verified GCC States graph; see test_bicycle_detour_api.
DUBAI_ROUTE = (FIXTURES / "valhalla-dubai-bicycle-route.json").read_bytes()
# The stored heights of Lisbon's Cais do Sodre to Graca leg (Everyday, 2.752 km),
# recorded on 2026-12-02 from the planet graph of 2026-12-01 with
# elevation_interval 10. The review in docs/bicycle-routes.md gives it 118 m.
LISBON_PROFILE = json.loads((FIXTURES / "valhalla-lisbon-height-profile.json").read_text())
NO_PATH = (FIXTURES / "valhalla-no-path.json").read_bytes()
NO_EDGES = (FIXTURES / "valhalla-no-edges.json").read_bytes()
EXPECTED_COSTING = {
    "road": {"bicycle_type": "road", "use_roads": 0.5, "use_hills": 0.5, "use_ferry": 0.0,
             "avoid_bad_surfaces": 0.9},
    "gravel": {"bicycle_type": "cross", "use_roads": 0.2, "use_hills": 0.5, "use_ferry": 0.0,
               "avoid_bad_surfaces": 0.0},
    "everyday": {"bicycle_type": "hybrid", "use_roads": 0.25, "use_hills": 0.25, "use_ferry": 0.0,
                 "avoid_bad_surfaces": 0.5},
    "mountain": {"bicycle_type": "mountain", "use_roads": 0.1, "use_hills": 0.5, "use_ferry": 0.0,
                 "avoid_bad_surfaces": 0.0},
}
# A trace_attributes answer for the route's exact edges (lengths in km).
TRACE_EDGES = json.dumps({"edges": [
    {"surface": "paved_smooth", "length": 1.2},
    {"surface": "paved", "length": 0.8},
    {"surface": "compacted", "length": 0.5},
    {"surface": "gravel", "length": 0.25},
    {"surface": "dirt", "length": 0.1},
    {"surface": "path", "length": 0.05},
    {"length": 0.02},
]}).encode()
# A walk_or_snap answer whose edges add up to 3,180 m, 14 m short of the
# 3,194 m DUBAI_ROUTE: as close as Valhalla's map-matched answers come.
SNAP_EDGES = json.dumps({"edges": [
    {"surface": "paved_smooth", "length": 2.0},
    {"surface": "paved", "length": 0.9},
    {"surface": "gravel", "length": 0.2},
    {"length": 0.08},
]}).encode()
SNAP_SURFACES = {"pavedMeters": 2900.0, "gravelMeters": 200.0, "unpavedMeters": 0.0, "unknownMeters": 80.0}


def with_alternates(*trips) -> bytes:
    """DUBAI_ROUTE plus the given trips as Valhalla ``alternates``."""

    answer = json.loads(DUBAI_ROUTE)
    answer["alternates"] = [{"trip": trip} for trip in trips]
    return json.dumps(answer).encode()


def walking(kilometres_by_maneuver: dict[int, float], answer: bytes = DUBAI_ROUTE) -> bytes:
    """A copy of a Valhalla answer whose given maneuvers are walked, each for that many kilometres."""

    decoded = json.loads(answer)
    for index, kilometres in kilometres_by_maneuver.items():
        decoded["trip"]["legs"][0]["maneuvers"][index]["travel_mode"] = "pedestrian"
        decoded["trip"]["legs"][0]["maneuvers"][index]["length"] = kilometres
    return json.dumps(decoded).encode()


def typed(types_by_maneuver: dict[int, int], answer: bytes = DUBAI_ROUTE) -> bytes:
    """A copy of a Valhalla answer whose given maneuvers have those types (28 is a ferry, 40 stairs)."""

    decoded = json.loads(answer)
    for index, maneuver_type in types_by_maneuver.items():
        decoded["trip"]["legs"][0]["maneuvers"][index]["type"] = maneuver_type
        if maneuver_type == 28:
            decoded["trip"]["legs"][0]["maneuvers"][index]["ferry"] = True
    return json.dumps(decoded).encode()


def with_roundabout(exit_count=2) -> dict:
    """DUBAI_ROUTE with maneuvers 5 and 6 made a roundabout, as Valhalla 3.9.2 words one.

    Entering lists the roundabout's own name; the exit maneuver lists the
    street it leads onto, in Arabic and Latin as the graph stores both.
    """

    answer = json.loads(DUBAI_ROUTE)
    enter, leave = answer["trip"]["legs"][0]["maneuvers"][5:7]
    enter.update({
        "type": 26, "street_names": ["Union Roundabout"], "roundabout_exit_count": exit_count,
        "instruction": "Enter Union Roundabout and take the 2nd exit onto شارع الوصل/Al Wasl Road/D92.",
    })
    leave.update({
        "type": 27, "street_names": ["شارع الوصل", "Al Wasl Road", "D92"],
        "instruction": "Exit the roundabout onto شارع الوصل/Al Wasl Road/D92.",
    })
    return answer


def taking(seconds: float, answer: bytes = DUBAI_ROUTE) -> bytes:
    """A copy of a Valhalla answer whose route takes that long."""

    decoded = json.loads(answer)
    decoded["trip"]["summary"]["time"] = seconds
    return json.dumps(decoded).encode()


# Halfway along DUBAI_ROUTE's maneuver 3 (shape points 39 to 40), and halfway
# along its maneuvers 2 and 3 together (shape points 36 to 40).
DUBAI_MANEUVER_3_MIDDLE = {"lat": 25.210362, "lon": 55.267208}
DUBAI_MANEUVERS_2_AND_3_MIDDLE = {"lat": 25.210253, "lon": 55.26717}


def with_heights(trip: dict, heights, interval=10.0) -> dict:
    """A copy of a Valhalla trip with a height profile, as elevation_interval returns it."""

    trip = json.loads(json.dumps(trip))
    trip["legs"][0]["elevation_interval"] = interval
    trip["legs"][0]["elevation"] = heights
    return trip


def ramp(start: float, end: float, samples: int) -> list[float]:
    """``samples`` heights rising or falling evenly from ``start`` to ``end``."""

    return [start + (end - start) * index / (samples - 1) for index in range(samples)]


# DUBAI_ROUTE is 3,194 m, so its profile at 10 m has 321 heights.
DUBAI_SAMPLES = 321
# Up 60 m, then down 40 m.
DUBAI_HILL = ramp(0.0, 60.0, 161) + ramp(60.0, 20.0, 161)[1:]


class RoutingTransport:
    """Fake internal Valhalla service."""

    def __init__(self):
        self.requests: list[dict] = []
        self.status = 200
        self.body = DUBAI_ROUTE
        self.failure: str | None = None
        self.trace_status = 200
        self.trace_body = TRACE_EDGES
        self.trace_failure: str | None = None
        # Answer for trace_attributes requests with shape_match walk_or_snap.
        self.snap_status = 200
        self.snap_body = SNAP_EDGES
        self.snap_failure: str | None = None
        # Answer for route requests that ask for alternates, when set.
        self.body_with_alternates: bytes | None = None
        # Answer for route requests that ask for heights (elevation_interval)
        # and no alternates, when set.
        self.body_with_heights: bytes | None = None
        # (status, body) for route requests that exclude that many locations.
        # A key (count, True) or (count, False) answers only the requests
        # that do or do not ask for alternates.
        self.excluding: dict[int | tuple[int, bool], tuple[int, bytes]] = {}

    def request(self, *, method, url, headers, body, timeout_seconds, maximum_body_bytes):
        decoded = json.loads(body)
        self.requests.append({"method": method, "url": url, "body": decoded, "timeout": timeout_seconds})
        if url.endswith("/trace_attributes") and decoded.get("shape_match") == "walk_or_snap":
            if self.snap_failure:
                raise ElevationProviderError(self.snap_failure)
            return ProviderHTTPResponse(self.snap_status, {"content-type": "application/json"}, self.snap_body, url)
        if url.endswith("/trace_attributes"):
            if self.trace_failure:
                raise ElevationProviderError(self.trace_failure)
            return ProviderHTTPResponse(self.trace_status, {"content-type": "application/json"}, self.trace_body, url)
        if self.failure:
            raise ElevationProviderError(self.failure)
        excluded = len(decoded.get("exclude_locations", ()))
        for key in ((excluded, bool(decoded.get("alternates"))), excluded):
            if key in self.excluding:
                status, answer = self.excluding[key]
                return ProviderHTTPResponse(status, {"content-type": "application/json"}, answer, url)
        if self.body_with_alternates is not None and decoded.get("alternates"):
            return ProviderHTTPResponse(self.status, {"content-type": "application/json"},
                                        self.body_with_alternates, url)
        if self.body_with_heights is not None and "elevation_interval" in decoded:
            return ProviderHTTPResponse(self.status, {"content-type": "application/json"},
                                        self.body_with_heights, url)
        return ProviderHTTPResponse(self.status, {"content-type": "application/json"}, self.body, url)


def route_payload(**overrides):
    payload = {
        "schema": "bicino-bicycle-route-request-v1",
        "requestId": str(uuid.uuid4()),
        "origin": {"latitudeE6": 25_206_600, "longitudeE6": 55_269_200},
        "destination": {"latitudeE6": 25_225_800, "longitudeE6": 55_263_100},
        "profile": "road",
        "locale": "en_AE",
    }
    payload.update(overrides)
    return payload


def detour_payload():
    return {
        "schema": "bicino-bicycle-detour-request-v1",
        "requestId": str(uuid.uuid4()),
        "origin": {"latitudeE6": 25_206_600, "longitudeE6": 55_269_200},
        "rejoin": {"latitudeE6": 25_225_800, "longitudeE6": 55_263_100},
        "routeSource": "mapkit",
    }


def oversized_trip(*, points: int = 2, maneuvers: int = 1) -> bytes:
    """A syntactically valid Valhalla trip with the given shape and maneuver counts."""

    # Precision-6 polyline: the first point, then zero deltas ("??") per point.
    shape = "_izlhA~rlgdF" + "??" * (points - 1)
    steps = [{"type": 8, "instruction": "Continue.", "begin_shape_index": 0, "end_shape_index": 0,
              "length": 0, "time": 0, "travel_mode": "bicycle"} for _ in range(maneuvers - 1)]
    steps.append({"type": 4, "instruction": "Arrive.", "begin_shape_index": 0, "end_shape_index": points - 1,
                  "length": 1, "time": 1, "travel_mode": "bicycle"})
    return json.dumps({"trip": {"status": 0, "summary": {"length": 1, "time": 1},
                                "legs": [{"shape": shape, "maneuvers": steps}]}}).encode()


def valhalla_error(code: int) -> bytes:
    return json.dumps({"error_code": code, "error": "synthetic", "status_code": 400,
                       "status": "Bad Request"}).encode()


class BicycleRouteAPITests(unittest.TestCase):
    environment_overrides: dict[str, str] = {}

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.repo_root = Path(__file__).resolve().parents[3]
        self.transport = RoutingTransport()
        self.environment = patch.dict(
            os.environ,
            {
                "MAP_PLATFORM_REPO_ROOT": str(self.repo_root),
                "MAP_PLATFORM_DATA_ROOT": self.temp.name,
                "MAP_PLATFORM_SOURCE_INDEX": str(
                    self.repo_root / "map-platform" / "backend" / "config" / "source-regions.json"
                ),
                "MAP_PLATFORM_INSTALLATION_SECRET": INSTALLATION_SECRET,
                "MAP_PLATFORM_DOWNLOAD_SECRET": "test-download-secret-32-bytes-minimum",
                "MAP_PLATFORM_ARTIFACT_STORE": "filesystem",
                "MAP_PLATFORM_ARTIFACT_ROOT": str(Path(self.temp.name) / "artifacts"),
                "MAP_PLATFORM_DEPLOYMENT_CHANNEL": "development",
                "MAP_PLATFORM_MAP_STREAM_ROLLOUT_MODE": "disabled",
                "MAP_PLATFORM_PREPARATION_ESTIMATES_MODE": "off",
                "MAP_PLATFORM_PUBLIC_REQUEST_LIMIT_PER_MINUTE": "10000",
                "MAP_PLATFORM_INSTALLATION_ISSUE_LIMIT_PER_DAY": "10000",
                "MAP_PLATFORM_BICYCLE_ROUTING_UPSTREAM_URL": UPSTREAM,
                **self.environment_overrides,
            },
            clear=True,
        )
        self.environment.start()
        self.app_attest = AppAttestTestClient()
        self.client = self.make_client()
        self.credential = self.app_attest.issue_installation(self.client)

    def make_client(self) -> TestClient:
        return TestClient(create_app(
            app_attest_verifier=self.app_attest.verifier,
            bicycle_routing_transport=self.transport,
        ))

    def tearDown(self):
        self.client.close()
        self.environment.stop()
        self.temp.cleanup()

    def route_requests(self) -> list[dict]:
        """The bodies of the ``/route`` requests Valhalla received, in order."""

        return [request["body"] for request in self.transport.requests if request["url"].endswith("/route")]

    def post(self, payload, credential=None, client=None, path="/v1/bicycle-routes"):
        credential = credential or self.credential
        return (client or self.client).post(
            path,
            params={"clientInstallationId": credential["clientInstallationId"]},
            headers={"X-Installation-Token": credential["clientInstallationToken"]},
            json=payload,
        )


class BicycleRouteEndpointTests(BicycleRouteAPITests):
    def test_ready_route_is_private_bicycle_only_attributed_and_echoes_the_profile(self):
        with self.assertLogs("map_platform", level="DEBUG") as logs:
            logging.getLogger("map_platform").debug("capture")
            response = self.post(route_payload(profile="gravel"))
        self.assertEqual(response.status_code, 200, response.text)
        self.assertEqual(response.headers["cache-control"], "private, no-store")
        body = response.json()
        self.assertEqual(set(body), {"schema", "status", "route", "reason"})
        self.assertEqual(body["schema"], "bicino-bicycle-route-response-v1")
        self.assertEqual(body["status"], "ready")
        self.assertIsNone(body["reason"])
        route = body["route"]
        self.assertEqual(set(route), {"provider", "travelMode", "distanceMeters", "durationSeconds",
                                      "pointsE6", "maneuvers", "profile"})
        self.assertEqual(route["provider"], {"id": "bicino.valhalla", "attribution": "© OpenStreetMap contributors"})
        self.assertEqual(route["travelMode"], "bicycle")
        self.assertEqual(route["profile"], "gravel")
        self.assertEqual(route["distanceMeters"], 3194.0)
        self.assertEqual(route["durationSeconds"], 680.8)
        self.assertEqual(len(route["pointsE6"]), 137)
        self.assertEqual(route["pointsE6"][0], [25_206_617, 55_269_262])
        self.assertEqual(len(route["maneuvers"]), 13)
        self.assertEqual(route["maneuvers"][0]["beginShapeIndex"], 0)
        self.assertEqual(route["maneuvers"][-1]["endShapeIndex"], 136)
        for previous, current in zip(route["maneuvers"], route["maneuvers"][1:]):
            self.assertEqual(previous["endShapeIndex"], current["beginShapeIndex"])
        # The upstream receives exactly two break locations, no heading, and
        # the bicycle costing with the profile's options.
        self.assertEqual(len(self.transport.requests), 1)
        upstream = self.transport.requests[0]
        self.assertEqual(upstream["url"], UPSTREAM + "/route")
        self.assertEqual(upstream["timeout"], 15)
        self.assertEqual(upstream["body"]["costing"], "bicycle")
        self.assertEqual(upstream["body"]["costing_options"], {"bicycle": EXPECTED_COSTING["gravel"]})
        self.assertEqual(upstream["body"]["locations"], [
            {"lat": 25.2066, "lon": 55.2692, "type": "break"},
            {"lat": 25.2258, "lon": 55.2631, "type": "break"},
        ])
        self.assertEqual(upstream["body"]["language"], "en-AE")
        self.assertEqual(upstream["body"]["directions_type"], "instructions")
        # A graph without elevation is not asked for heights.
        self.assertNotIn("elevation_interval", upstream["body"])
        # Only outcome codes and the profile reach the logs.
        joined = "\n".join(logs.output)
        self.assertIn("bicycle route outcome=ready profile=gravel", joined)
        self.assertNotIn("25.2", joined)
        self.assertNotIn("55.26", joined)
        self.assertNotIn("25206", joined)
        self.assertNotIn("bicino-valhalla-test", joined)
        self.assertNotIn("bicino-valhalla-test", response.text)

    def test_each_profile_maps_to_its_valhalla_bicycle_costing(self):
        self.assertEqual({name: dict(options) for name, options in PROFILES.items()}, EXPECTED_COSTING)
        for profile in ("road", "gravel", "everyday", "mountain"):
            with self.subTest(profile=profile):
                response = self.post(route_payload(profile=profile))
                self.assertEqual(response.status_code, 200, response.text)
                self.assertEqual(response.json()["route"]["profile"], profile)
                sent = self.transport.requests[-1]["body"]["costing_options"]
                self.assertEqual(sent, {"bicycle": EXPECTED_COSTING[profile]})
        # Valhalla 3.9.2 only recognises these lowercase types; anything else
        # silently becomes hybrid.
        self.assertEqual(
            {options["bicycle_type"] for options in PROFILES.values()}, {"road", "cross", "hybrid", "mountain"}
        )

    def test_alternatives_are_asked_for_converted_and_unusable_ones_skipped(self):
        trip = json.loads(DUBAI_ROUTE)["trip"]
        walking = json.loads(DUBAI_ROUTE)["trip"]
        walking["legs"][0]["maneuvers"][1]["travel_mode"] = "pedestrian"
        pushing = json.loads(DUBAI_ROUTE)["trip"]
        pushing["legs"][0]["maneuvers"][3]["travel_mode"] = "pedestrian"
        pushing["legs"][0]["maneuvers"][3]["length"] = 0.1
        # Alternatives get the main route's short push allowance.
        self.transport.body = with_alternates(trip, walking, pushing)
        with self.assertLogs("map_platform", level="INFO") as logs:
            response = self.post(route_payload(profile="mountain", alternatives=2))
        self.assertEqual(response.status_code, 200, response.text)
        body = response.json()
        self.assertEqual(set(body), {"schema", "status", "route", "alternatives", "reason"})
        self.assertEqual(self.transport.requests[0]["body"]["alternates"], 2)
        self.assertEqual(len(body["alternatives"]), 2)
        for alternative in body["alternatives"]:
            self.assertEqual(alternative["profile"], "mountain")
            self.assertEqual(alternative["travelMode"], "bicycle")
            self.assertEqual(alternative["provider"]["id"], "bicino.valhalla")
            self.assertNotIn("surfaces", alternative)
        self.assertEqual(body["alternatives"][1]["maneuvers"][3]["lengthMeters"], 100.0)
        self.assertIn("alternative skipped reason=non-bicycle-maneuver", "\n".join(logs.output))
        self.assertIn("alternatives=2 surfaces=0", "\n".join(logs.output))

        self.transport.body = with_alternates(trip, trip)
        one = self.post(route_payload(alternatives=1)).json()
        self.assertEqual(len(one["alternatives"]), 1)
        self.assertEqual(self.transport.requests[-1]["body"]["alternates"], 1)

        plain = self.post(route_payload()).json()
        self.assertNotIn("alternatives", plain)
        self.assertNotIn("alternates", self.transport.requests[-1]["body"])

    def test_surfaces_summarise_each_routes_exact_edges(self):
        trip = json.loads(DUBAI_ROUTE)["trip"]
        self.transport.body = with_alternates(trip)
        response = self.post(route_payload(alternatives=1, surfaces=True))
        self.assertEqual(response.status_code, 200, response.text)
        body = response.json()
        expected = {"pavedMeters": 2000.0, "gravelMeters": 750.0, "unpavedMeters": 150.0, "unknownMeters": 20.0}
        self.assertEqual(body["route"]["surfaces"], expected)
        self.assertEqual(body["alternatives"][0]["surfaces"], expected)
        traces = [request for request in self.transport.requests if request["url"].endswith("/trace_attributes")]
        self.assertEqual(len(traces), 2)
        self.assertEqual(traces[0]["url"], UPSTREAM + "/trace_attributes")
        self.assertEqual(traces[0]["body"]["shape_match"], "edge_walk")
        self.assertEqual(traces[0]["body"]["costing"], "bicycle")
        self.assertEqual(traces[0]["body"]["encoded_polyline"], trip["legs"][0]["shape"])
        self.assertEqual(traces[0]["body"]["filters"],
                         {"attributes": ["edge.surface", "edge.length", "edge.use"], "action": "include"})

    def test_a_ferry_is_left_out_of_the_surfaces(self):
        # Valhalla stores a crossing as paved. It is no surface a rider meets.
        edges = json.loads(TRACE_EDGES)["edges"] + [{"surface": "paved_smooth", "length": 1.842, "use": "ferry"}]
        self.transport.trace_body = json.dumps({"edges": edges}).encode()
        body = self.post(route_payload(surfaces=True)).json()
        self.assertEqual(body["route"]["surfaces"],
                         {"pavedMeters": 2000.0, "gravelMeters": 750.0, "unpavedMeters": 150.0, "unknownMeters": 20.0})
        # A route that is all crossing has no surfaces, not groups of zero.
        self.transport.trace_body = json.dumps({"edges": [
            {"surface": "paved_smooth", "length": 3.194, "use": "ferry"},
        ]}).encode()
        with self.assertLogs("map_platform", level="INFO") as logs:
            body = self.post(route_payload(surfaces=True)).json()
        self.assertEqual(body["status"], "ready")
        self.assertNotIn("surfaces", body["route"])
        self.assertIn("surfaces unavailable reason=ferry-only", "\n".join(logs.output))

    def test_each_maneuver_not_ridden_says_how_it_is_covered(self):
        # A walk onto the boat, the crossing as Valhalla reports it on a ferry
        # tagged bicycle=dismount, and one on a ferry it reports as ridden.
        answer = json.loads(typed({4: 28, 8: 28}, walking({3: 0.037, 4: 1.688})))
        self.transport.body = json.dumps(answer).encode()
        maneuvers = self.post(route_payload()).json()["route"]["maneuvers"]
        self.assertEqual([maneuver.get("mode") for maneuver in maneuvers],
                         [None, None, None, "walk", "ferry", None, None, None, "ferry", None, None, None, None])
        self.assertNotIn("mode", maneuvers[0])
        # A leg that starts out on the water: a start maneuver Valhalla marks as on a ferry.
        aboard = json.loads(DUBAI_ROUTE)
        aboard["trip"]["legs"][0]["maneuvers"][0]["ferry"] = True
        self.transport.body = json.dumps(aboard).encode()
        self.assertEqual(self.post(route_payload()).json()["route"]["maneuvers"][0]["mode"], "ferry")

    def test_a_failed_surface_lookup_still_serves_the_route(self):
        for status, body, failure in ((500, b"{}", None), (200, b'{"edges": []}', None),
                                      (200, b"not json", None), (200, TRACE_EDGES, "provider-timeout")):
            with self.subTest(status=status, failure=failure):
                self.transport.trace_status = status
                self.transport.trace_body = body
                self.transport.trace_failure = failure
                response = self.post(route_payload(surfaces=True))
                self.assertEqual(response.status_code, 200, response.text)
                self.assertEqual(response.json()["status"], "ready")
                self.assertNotIn("surfaces", response.json()["route"])

    def test_a_failing_surface_lookup_is_not_repeated_for_the_alternatives(self):
        trip = json.loads(DUBAI_ROUTE)["trip"]
        self.transport.body = with_alternates(trip, trip)
        for status, failure in ((200, "provider-timeout"), (503, None)):
            with self.subTest(status=status, failure=failure):
                self.transport.requests.clear()
                self.transport.trace_status = status
                self.transport.trace_failure = failure
                body = self.post(route_payload(alternatives=2, surfaces=True)).json()
                self.assertEqual(body["status"], "ready")
                self.assertEqual(len(body["alternatives"]), 2)
                self.assertFalse(any("surfaces" in item for item in [body["route"], *body["alternatives"]]))
                traces = [r for r in self.transport.requests if r["url"].endswith("/trace_attributes")]
                self.assertEqual(len(traces), 1)

    def test_surface_lookups_share_one_time_budget(self):
        trip = json.loads(DUBAI_ROUTE)["trip"]
        self.transport.body = with_alternates(trip, trip)
        # The deadline is set at 100 s; the first lookup starts at 100 s and
        # the second would start at 104.5 s, with under a second left.
        with patch("map_platform.bicycle_route_service.time") as clock:
            clock.monotonic.side_effect = [100.0, 100.0, 104.5, 104.6]
            body = self.post(route_payload(alternatives=2, surfaces=True)).json()
        self.assertIn("surfaces", body["route"])
        self.assertFalse(any("surfaces" in item for item in body["alternatives"]))
        traces = [r for r in self.transport.requests if r["url"].endswith("/trace_attributes")]
        self.assertEqual(len(traces), 1)
        self.assertEqual(traces[0]["timeout"], 5.0)

    def test_alternatives_too_big_to_send_fall_back_to_the_route_alone(self):
        self.transport.body_with_alternates = b" " * (3 * 1024 * 1024)
        body = self.post(route_payload(alternatives=2)).json()
        self.assertEqual(body["status"], "ready", body)
        self.assertEqual(body["alternatives"], [])
        routes = [r for r in self.transport.requests if r["url"].endswith("/route")]
        self.assertEqual([r["body"].get("alternates") for r in routes], [2, None])

        self.transport.requests.clear()
        self.transport.body = b" " * (3 * 1024 * 1024)
        body = self.post(route_payload()).json()
        self.assertEqual((body["status"], body["reason"]), ("unavailable", "request_too_long"))
        self.assertEqual(len(self.transport.requests), 1)

    def test_alternatives_and_surfaces_fields_are_validated(self):
        for field, value in (("alternatives", 3), ("alternatives", -1), ("alternatives", True),
                             ("alternatives", "2"), ("alternatives", 1.0), ("surfaces", "yes"),
                             ("surfaces", 1)):
            with self.subTest(field=field, value=value):
                response = self.post(route_payload(**{field: value}))
                self.assertEqual(response.status_code, 400, response.text)
                self.assertEqual(response.json()["detail"]["code"], "bicycle_route_invalid_request")

    def test_locale_defaults_and_is_normalised(self):
        payload = route_payload()
        del payload["locale"]
        self.assertEqual(self.post(payload).status_code, 200)
        self.assertEqual(self.transport.requests[-1]["body"]["language"], "en-US")

    def test_instructions_keep_the_street_names_the_rider_reads(self):
        # DUBAI_ROUTE names its second maneuver's street in two scripts. Here
        # another one gets an English name beside its Arabic one, as the
        # graph stores them where OpenStreetMap has both.
        answer = json.loads(DUBAI_ROUTE)
        named = answer["trip"]["legs"][0]["maneuvers"][8]
        self.assertEqual(named["instruction"], "Turn right onto شارع السطوة/D90.")
        named["instruction"] = "Turn right onto شارع السطوة/Al Satwa Road/D90."
        named["street_names"] = ["شارع السطوة", "Al Satwa Road", "D90"]
        self.transport.body = json.dumps({**answer, "alternates": [{"trip": answer["trip"]}]}).encode()

        def instructions(locale: str) -> tuple[list[str], list[str]]:
            body = self.post(route_payload(locale=locale, alternatives=1)).json()
            return tuple(  # type: ignore[return-value]
                [route["maneuvers"][index]["instruction"] for index in (0, 1, 8, 10)]
                for route in (body["route"], body["alternatives"][0])
            )

        english = [
            # No English name in the graph: the only name stays.
            "Bike south on 91b شارع.",
            "Bear right toward Al Safa Street.",
            "Turn right onto Al Satwa Road/D90.",
            # A road number never takes a name's place.
            "Turn right onto شارع الوصل/D92.",
        ]
        self.assertEqual(instructions("en_AE"), (english, english))
        self.assertEqual(instructions("de-DE"), (english, english))
        arabic = [
            "Bike south on 91b شارع.",
            # Not a listed street name, and the wording is English: left alone.
            "Bear right toward Al Safa Street/شارع الصفا.",
            "Turn right onto شارع السطوة/D90.",
            "Turn right onto شارع الوصل/D92.",
        ]
        self.assertEqual(instructions("ar-AE"), (arabic, arabic))
        # A route is refused for an empty instruction as before, never for its names.
        self.assertEqual(route_from_trip(answer["trip"])["maneuvers"][8]["instruction"],
                         "Turn right onto Al Satwa Road/D90.")
        self.assertEqual(route_from_trip(answer["trip"], reader_language="ar")["maneuvers"][8]["instruction"],
                         "Turn right onto شارع السطوة/D90.")

    def test_each_route_gives_the_street_and_the_roundabout_exit_as_data(self):
        answer = with_roundabout()
        self.transport.body = json.dumps({**answer, "alternates": [{"trip": answer["trip"]}]}).encode()
        for locale, street in (("en_AE", "Al Wasl Road/D92"), ("ar-AE", "شارع الوصل/D92")):
            with self.subTest(locale=locale):
                body = self.post(route_payload(locale=locale, alternatives=1)).json()
                for route in (body["route"], body["alternatives"][0]):
                    enter, leave = route["maneuvers"][5:7]
                    self.assertEqual((enter["street"], enter["exit"]), (street, 2))
                    self.assertEqual(leave["street"], street)
                    self.assertNotIn("exit", leave)
                    # The sentence stays, for apps that read it.
                    self.assertIn(street, enter["instruction"])
                    self.assertEqual(route["maneuvers"][0]["street"], "91b شارع")
                    # A sign, not a street, names the second maneuver's way, and
                    # the arrival names none.
                    self.assertNotIn("street", route["maneuvers"][1])
                    self.assertNotIn("street", route["maneuvers"][-1])
                    self.assertEqual(
                        [index for index, maneuver in enumerate(route["maneuvers"]) if "exit" in maneuver], [5],
                    )

    def test_no_route_too_long_and_non_bicycle_answers_are_unavailable_outcomes(self):
        cases = [
            (400, NO_PATH, "no_bicycle_route"),
            (400, NO_EDGES, "no_bicycle_route"),
            (400, valhalla_error(170), "no_bicycle_route"),
            (400, valhalla_error(443), "no_bicycle_route"),
            (400, valhalla_error(154), "request_too_long"),
        ]
        # A walk too long to ask of a rider is not a bike route; neither is
        # a car stretch.
        for mode, kilometres in (("pedestrian", 0.501), ("auto", 0.02)):
            trip = json.loads(DUBAI_ROUTE)
            trip["trip"]["legs"][0]["maneuvers"][3]["travel_mode"] = mode
            trip["trip"]["legs"][0]["maneuvers"][3]["length"] = kilometres
            cases.append((200, json.dumps(trip).encode(), "no_bicycle_route"))
        walk_only = json.loads(DUBAI_ROUTE)
        for maneuver in walk_only["trip"]["legs"][0]["maneuvers"]:
            maneuver["travel_mode"] = "pedestrian"
            maneuver["length"] = 0.05
        cases.append((200, json.dumps(walk_only).encode(), "no_bicycle_route"))
        for status, body, reason in cases:
            with self.subTest(reason=reason, body=body[:40]):
                self.transport.status = status
                self.transport.body = body
                with self.assertLogs("map_platform", level="INFO") as logs:
                    response = self.post(route_payload())
                self.assertEqual(response.status_code, 200, response.text)
                self.assertEqual(response.headers["cache-control"], "private, no-store")
                self.assertEqual(response.json(), {
                    "schema": "bicino-bicycle-route-response-v1",
                    "status": "unavailable",
                    "route": None,
                    "reason": reason,
                })
                self.assertNotIn("25.2", "\n".join(logs.output))

    def test_short_push_stretches_stay_in_the_bike_route(self):
        trip = json.loads(DUBAI_ROUTE)
        # Valhalla reports short push-the-bike stretches as pedestrian maneuvers.
        trip["trip"]["legs"][0]["maneuvers"][3]["travel_mode"] = "pedestrian"
        trip["trip"]["legs"][0]["maneuvers"][3]["length"] = 0.1
        self.transport.body = json.dumps(trip).encode()
        response = self.post(route_payload(profile="gravel"))
        self.assertEqual(response.status_code, 200, response.text)
        body = response.json()
        self.assertEqual(body["status"], "ready", body)
        self.assertEqual(body["route"]["travelMode"], "bicycle")
        self.assertEqual(body["route"]["maneuvers"][3]["lengthMeters"], 100.0)
        self.assertEqual(body["route"]["profile"], "gravel")

    def test_back_to_back_push_maneuvers_count_as_one_stretch(self):
        def route_with_walks(*indexes):
            trip = json.loads(DUBAI_ROUTE)
            for index in indexes:
                trip["trip"]["legs"][0]["maneuvers"][index]["travel_mode"] = "pedestrian"
                trip["trip"]["legs"][0]["maneuvers"][index]["length"] = 0.06
            return json.dumps(trip).encode()

        # 60 m + 60 m with a turn between them is one 120 m walk, over the
        # limit: the service asks around it.
        self.transport.body = route_with_walks(2, 3)
        self.assertEqual(self.post(route_payload()).json()["status"], "ready")
        self.assertEqual(len(self.route_requests()), 2)
        # Two 60 m walks with riding between them are two short pushes.
        self.transport.requests.clear()
        self.transport.body = route_with_walks(2, 4)
        self.assertEqual(self.post(route_payload()).json()["status"], "ready")
        self.assertEqual(len(self.route_requests()), 1)

    def test_a_long_walk_is_asked_around(self):
        # Valhalla walks 102 m where riding around costs it more; the route
        # that rides around is within the limit.
        self.transport.body = walking({3: 0.102})
        self.transport.excluding = {1: (200, DUBAI_ROUTE)}
        with self.assertLogs("map_platform", level="INFO") as logs:
            response = self.post(route_payload(profile="everyday"))
        body = response.json()
        self.assertEqual(body["status"], "ready", body)
        self.assertEqual(body["route"]["distanceMeters"], 3194.0)
        self.assertEqual(body["route"]["profile"], "everyday")
        first, second = self.route_requests()
        self.assertNotIn("exclude_locations", first)
        self.assertEqual(second, {**first, "exclude_locations": [DUBAI_MANEUVER_3_MIDDLE]})
        logged = "\n".join(logs.output)
        self.assertIn("reason=non-bicycle-maneuver long_pushes=1", logged)
        self.assertIn("bicycle route retry around long pushes excluded=1", logged)
        # Neither the rider's points nor the excluded one are logged.
        self.assertNotIn("25.2", logged)

    def test_back_to_back_walks_are_asked_around_as_one_stretch(self):
        self.transport.body = walking({2: 0.06, 3: 0.06})
        self.transport.excluding = {1: (200, DUBAI_ROUTE)}
        self.assertEqual(self.post(route_payload()).json()["status"], "ready")
        self.assertEqual(self.route_requests()[1]["exclude_locations"], [DUBAI_MANEUVERS_2_AND_3_MIDDLE])

    def test_a_walk_from_the_start_or_to_the_end_is_asked_around_too(self):
        # The other end of a pedestrian street can be within the limit.
        # Maneuver 12 is the arrival.
        for name, walks in (("from the start", {0: 0.15}), ("to the end", {11: 0.15, 12: 0.0})):
            with self.subTest(name):
                self.transport.requests.clear()
                self.transport.body = walking(walks)
                self.transport.excluding = {1: (200, walking({11: 0.04, 12: 0.0}))}
                self.assertEqual(self.post(route_payload()).json()["status"], "ready")
                self.assertEqual(len(self.route_requests()[1]["exclude_locations"]), 1)

    def test_a_retry_asks_for_the_same_alternatives(self):
        self.transport.body = walking({3: 0.102})
        self.transport.excluding = {1: (200, with_alternates(json.loads(DUBAI_ROUTE)["trip"]))}
        body = self.post(route_payload(alternatives=2, surfaces=True)).json()
        self.assertEqual(body["status"], "ready", body)
        self.assertEqual(len(body["alternatives"]), 1)
        self.assertIn("surfaces", body["route"])
        first, second = self.route_requests()
        self.assertEqual(first["alternates"], 2)
        self.assertEqual(second, {**first, "exclude_locations": [DUBAI_MANEUVER_3_MIDDLE]})

    def test_every_long_walk_is_asked_around_and_the_exclusions_add_up(self):
        # Two long walks at first, another one on the route around them.
        self.transport.body = walking({3: 0.15, 9: 0.2})
        self.transport.excluding = {2: (200, walking({6: 0.3})), 3: (200, DUBAI_ROUTE)}
        self.assertEqual(self.post(route_payload()).json()["status"], "ready")
        requests = self.route_requests()
        self.assertEqual([len(request.get("exclude_locations", ())) for request in requests], [0, 2, 3])
        self.assertEqual(requests[1]["exclude_locations"][0], DUBAI_MANEUVER_3_MIDDLE)
        self.assertEqual(requests[2]["exclude_locations"][:2], requests[1]["exclude_locations"])

    def test_a_route_around_is_served_only_when_it_takes_little_longer(self):
        # The route with the walk takes 600 s. One that rides around in up to
        # five minutes more is the better bike route. A longer way round is
        # not, the pier onto a ferry being the only sensible way for
        # example: the leg keeps the route with the walk.
        self.transport.body = taking(600, walking({3: 0.193}))
        for seconds, served in ((600 + MAXIMUM_RIDE_AROUND_SECONDS, "around"),
                                (600 + MAXIMUM_RIDE_AROUND_SECONDS + 1, "walk"),
                                (540, "around")):
            with self.subTest(seconds=seconds):
                self.transport.requests.clear()
                self.transport.excluding = {1: (200, taking(seconds))}
                with self.assertLogs("map_platform", level="INFO") as logs:
                    body = self.post(route_payload()).json()
                self.assertEqual(body["status"], "ready", body)
                self.assertEqual(body["route"]["durationSeconds"], seconds if served == "around" else 600)
                self.assertEqual(body["route"]["maneuvers"][3]["lengthMeters"], 17.0 if served == "around" else 193.0)
                self.assertEqual(len(self.route_requests()), 2)
                logged = "\n".join(logs.output)
                self.assertEqual("reason=too-slow" in logged, served == "walk")
                self.assertEqual("bicycle route served with unavoidable pushes=1" in logged, served == "walk")

    def test_a_walk_nothing_rides_around_is_served_with_the_leg(self):
        # The rider's stop is 150 m into a pedestrian street: Valhalla has no
        # route without that walk. Maneuver 12 is the arrival.
        self.transport.body = walking({11: 0.15, 12: 0.0})
        self.transport.excluding = {1: (400, NO_PATH)}
        with self.assertLogs("map_platform", level="INFO") as logs:
            body = self.post(route_payload(profile="everyday", surfaces=True)).json()
        self.assertEqual(body["status"], "ready", body)
        self.assertEqual(body["route"]["distanceMeters"], 3194.0)
        self.assertEqual(body["route"]["maneuvers"][11]["lengthMeters"], 150.0)
        self.assertEqual(body["route"]["profile"], "everyday")
        self.assertIn("surfaces", body["route"])
        self.assertEqual(len(self.route_requests()), 2)
        logged = "\n".join(logs.output)
        self.assertIn("long_pushes=1 servable=1", logged)
        self.assertIn("bicycle route served with unavoidable pushes=1", logged)
        self.assertNotIn("25.2", logged)

        # Every route around walks too far somewhere else: after its
        # retries the service serves the first answer, Valhalla's own choice.
        self.transport.requests.clear()
        self.transport.body = walking({3: 0.102})
        self.transport.excluding = {1: (200, walking({6: 0.3})), 2: (200, walking({9: 0.2}))}
        body = self.post(route_payload()).json()
        self.assertEqual(body["status"], "ready", body)
        self.assertEqual(body["route"]["maneuvers"][3]["lengthMeters"], 102.0)
        self.assertEqual(
            [len(request.get("exclude_locations", ())) for request in self.route_requests()],
            list(range(MAXIMUM_PUSH_RETRIES + 1)),
        )
        # Valhalla answers with the same walk again (a point on stairs
        # excludes another way): asking once more would change nothing.
        self.transport.requests.clear()
        self.transport.excluding = {}
        with self.assertLogs("map_platform", level="INFO") as logs:
            self.assertEqual(self.post(route_payload()).json()["status"], "ready")
        self.assertEqual(len(self.route_requests()), 2)
        self.assertIn("retry around long pushes stopped reason=same-walk", "\n".join(logs.output))
        # A route around that walks too far and already takes too long ends the asking.
        self.transport.requests.clear()
        self.transport.body = taking(600, walking({3: 0.102}))
        self.transport.excluding = {1: (200, taking(901, walking({6: 0.3})))}
        self.assertEqual(self.post(route_payload()).json()["route"]["durationSeconds"], 600)
        self.assertEqual(len(self.route_requests()), 2)
        # A route around too big to answer is no route around.
        self.transport.requests.clear()
        self.transport.excluding = {1: (400, valhalla_error(154))}
        self.assertEqual(self.post(route_payload()).json()["route"]["durationSeconds"], 600)
        self.assertEqual(len(self.route_requests()), 2)

    def test_a_walk_too_long_or_with_stairs_is_never_served(self):
        cases = {
            "over 500 m": walking({3: 0.501}),
            "stairs": typed({3: 40}, walking({3: 0.166})),
            "stairs within a longer walk": typed({3: 40}, walking({2: 0.12, 3: 0.01})),
            "a lift": typed({3: 39}, walking({3: 0.15})),
            "an escalator": typed({3: 41}, walking({3: 0.15})),
            "one walk a rider can make and one too long": walking({3: 0.15, 9: 0.6}),
        }
        for name, answer in cases.items():
            with self.subTest(name):
                self.transport.requests.clear()
                self.transport.body = answer
                self.transport.excluding = {1: (400, NO_PATH), 2: (400, NO_PATH)}
                with self.assertLogs("map_platform", level="INFO") as logs:
                    body = self.post(route_payload()).json()
                self.assertEqual((body["status"], body["reason"]), ("unavailable", "no_bicycle_route"))
                self.assertEqual(len(self.route_requests()), 2)
                self.assertIn("servable=0", "\n".join(logs.output))
        # Exactly 500 m is still a walk a rider can make.
        self.transport.body = walking({3: 0.5})
        self.assertEqual(self.post(route_payload()).json()["status"], "ready")
        # Stairs in a walk within the ordinary limit stay in the route, as before.
        self.transport.requests.clear()
        self.transport.body = typed({3: 40}, walking({3: 0.02}))
        self.assertEqual(self.post(route_payload()).json()["status"], "ready")
        self.assertEqual(len(self.route_requests()), 1)

    def test_a_ferry_reported_as_walking_is_not_a_walk(self):
        # New York's East River ferries are tagged bicycle=dismount, and
        # Valhalla reports the whole crossing, a type 28 maneuver, as
        # pedestrian. The 37 m onto the boat and the 40 m off it are two
        # short pushes.
        self.transport.body = typed({4: 28}, walking({3: 0.037, 4: 1.688, 5: 0.04}))
        body = self.post(route_payload()).json()
        self.assertEqual(body["status"], "ready", body)
        self.assertEqual(body["route"]["maneuvers"][4]["lengthMeters"], 1688.0)
        self.assertEqual(len(self.route_requests()), 1)
        # A leg that starts out on the water has no ferry maneuver of its
        # own: Valhalla starts it with a "Walk north on" the ferry line, and
        # marks it as on a ferry.
        self.transport.requests.clear()
        aboard = json.loads(walking({0: 0.933}))
        aboard["trip"]["legs"][0]["maneuvers"][0]["ferry"] = True
        self.transport.body = json.dumps(aboard).encode()
        self.assertEqual(self.post(route_payload()).json()["status"], "ready")
        self.assertEqual(len(self.route_requests()), 1)
        # A long walk onto the boat is still one: the service asks around
        # it, and excludes the walk, not the crossing.
        self.transport.requests.clear()
        self.transport.body = typed({4: 28}, walking({3: 0.15, 4: 1.688}))
        self.transport.excluding = {1: (400, NO_PATH)}
        self.assertEqual(self.post(route_payload()).json()["status"], "ready")
        self.assertEqual(self.route_requests()[1]["exclude_locations"], [DUBAI_MANEUVER_3_MIDDLE])
        # A ferry is not riding either: a route of walks and a boat is no bike route.
        self.transport.requests.clear()
        boat_only = json.loads(typed({4: 28}))
        for maneuver in boat_only["trip"]["legs"][0]["maneuvers"]:
            maneuver["travel_mode"] = "pedestrian"
            maneuver["length"] = 0.03
        self.transport.body = json.dumps(boat_only).encode()
        self.assertEqual(self.post(route_payload()).json()["reason"], "no_bicycle_route")
        self.assertEqual(len(self.route_requests()), 1)
        # Detours accept no pedestrian maneuver at all.
        self.transport.body = typed({4: 28}, walking({4: 1.688}))
        response = self.post(detour_payload(), path="/v1/bicycle-detours")
        self.assertEqual(response.json()["reason"], "no_bicycle_route")

    def test_alternatives_may_share_the_walk_the_leg_is_served_with(self):
        main = walking({11: 0.15, 12: 0.0})
        answer = json.loads(main)
        answer["alternates"] = [
            # The same walk at its end: kept.
            {"trip": json.loads(taking(700, main))["trip"]},
            # Another long walk on the way, which nothing was asked around: left out.
            {"trip": json.loads(walking({3: 0.2, 11: 0.15, 12: 0.0}))["trip"]},
            # No long walk at all: kept.
            {"trip": json.loads(taking(800))["trip"]},
        ]
        self.transport.body = json.dumps(answer).encode()
        self.transport.excluding = {1: (400, NO_PATH)}
        with self.assertLogs("map_platform", level="INFO") as logs:
            body = self.post(route_payload(alternatives=2)).json()
        self.assertEqual(body["status"], "ready", body)
        self.assertEqual([route["durationSeconds"] for route in body["alternatives"]], [700, 800])
        self.assertIn("alternative skipped reason=non-bicycle-maneuver", "\n".join(logs.output))

    def test_a_failed_retry_serves_the_leg_with_its_walk(self):
        # A retry that fails says nothing about a way round; the leg is as
        # if there were none.
        self.transport.body = walking({3: 0.102})
        self.transport.excluding = {1: (500, b"{}")}
        with self.assertLogs("map_platform", level="INFO") as logs:
            response = self.post(route_payload())
        self.assertEqual(response.status_code, 200, response.text)
        self.assertEqual(response.json()["status"], "ready")
        self.assertEqual(response.json()["route"]["maneuvers"][3]["lengthMeters"], 102.0)
        self.assertIn("retry around long pushes failed reason=routing-unavailable", "\n".join(logs.output))
        # A walk no rider is asked to make stays the end of the leg, not a service failure.
        self.transport.body = walking({3: 0.501})
        response = self.post(route_payload())
        self.assertEqual(response.status_code, 200, response.text)
        self.assertEqual(response.json()["reason"], "no_bicycle_route")

    def test_retries_share_one_time_budget(self):
        # Every answer walks too far somewhere else, so the service would ask
        # around twice. The first walk is too long to serve, so the leg ends
        # without a route and the clock is read for the retries only.
        self.transport.body = walking({3: 0.501})
        self.transport.excluding = {1: (200, walking({6: 0.3})), 2: (200, walking({9: 0.2}))}

        def timeouts():
            return [request["timeout"] for request in self.transport.requests if request["url"].endswith("/route")]

        # The deadline is set at 100 s. The first retry starts then, with the
        # whole budget; the second starts at 103 s with what is left.
        with patch("map_platform.bicycle_route_service.time") as clock:
            clock.monotonic.side_effect = [100.0, 100.0, 103.0]
            self.assertEqual(self.post(route_payload()).json()["reason"], "no_bicycle_route")
        self.assertEqual(timeouts(), [15.0, RIDE_AROUND_BUDGET_SECONDS, RIDE_AROUND_BUDGET_SECONDS - 3.0])
        # With under a second left, the service stops asking.
        self.transport.requests.clear()
        with patch("map_platform.bicycle_route_service.time") as clock:
            clock.monotonic.side_effect = [100.0, 100.0, 107.5]
            with self.assertLogs("map_platform", level="INFO") as logs:
                self.assertEqual(self.post(route_payload()).json()["reason"], "no_bicycle_route")
        self.assertEqual(timeouts(), [15.0, RIDE_AROUND_BUDGET_SECONDS])
        self.assertIn("retry around long pushes stopped reason=budget", "\n".join(logs.output))

    def test_a_retry_starts_from_the_form_that_fit(self):
        # With alternatives the first answer is too big to read; without
        # them it walks too far. The retry does not ask for them again.
        self.transport.body_with_alternates = b" " * (3 * 1024 * 1024)
        self.transport.body = walking({3: 0.102})
        self.transport.excluding = {1: (200, DUBAI_ROUTE)}
        body = self.post(route_payload(alternatives=2)).json()
        self.assertEqual((body["status"], body["alternatives"]), ("ready", []))
        self.assertEqual(
            [(request.get("alternates"), len(request.get("exclude_locations", ()))) for request in self.route_requests()],
            [(2, 0), (None, 0), (None, 1)],
        )

    def test_every_request_of_a_retry_counts_against_the_budget(self):
        # The route around is too big to read with its alternatives, so the
        # retry asks a second time without them. The walk is too long to
        # serve, so without a route around the leg has none.
        self.transport.body = walking({3: 0.501})
        self.transport.excluding = {(1, True): (200, b" " * (3 * 1024 * 1024)), (1, False): (200, DUBAI_ROUTE)}

        def timeouts():
            return [request["timeout"] for request in self.transport.requests if request["url"].endswith("/route")]

        # The deadline is set at 100 s. The first request of the retry
        # starts then; the second starts at 103 s and gets what is left.
        with patch("map_platform.bicycle_route_service.time") as clock:
            clock.monotonic.side_effect = chain([100.0, 100.0, 103.0], repeat(103.0))
            body = self.post(route_payload(alternatives=2)).json()
        self.assertEqual((body["status"], body["alternatives"]), ("ready", []))
        self.assertEqual(timeouts(), [15.0, RIDE_AROUND_BUDGET_SECONDS, RIDE_AROUND_BUDGET_SECONDS - 3.0])
        # With under a second left for the second request, the leg stays
        # as it was.
        self.transport.requests.clear()
        with patch("map_platform.bicycle_route_service.time") as clock:
            clock.monotonic.side_effect = [100.0, 100.0, 107.5]
            body = self.post(route_payload(alternatives=2)).json()
        self.assertEqual((body["status"], body["reason"]), ("unavailable", "no_bicycle_route"))
        self.assertEqual(timeouts(), [15.0, RIDE_AROUND_BUDGET_SECONDS])

    def test_a_route_around_has_to_keep_its_ends(self):
        # With the rider's own way excluded, Valhalla could match the point
        # to another way and answer for somewhere else. This answer is a
        # fine bicycle route between two other points.
        self.transport.body = walking({11: 0.15, 12: 0.0})
        self.transport.excluding = {1: (200, oversized_trip())}
        with self.assertLogs("map_platform", level="INFO") as logs:
            body = self.post(route_payload()).json()
        # The leg keeps its own route, with the walk to the rider's point.
        self.assertEqual((body["status"], body["route"]["distanceMeters"]), ("ready", 3194.0))
        self.assertEqual(len(self.route_requests()), 2)
        self.assertIn("retry around long pushes refused reason=other-ends", "\n".join(logs.output))

    def test_another_mode_is_not_asked_around(self):
        trip = json.loads(walking({3: 0.102}))
        trip["trip"]["legs"][0]["maneuvers"][6]["travel_mode"] = "auto"
        self.transport.body = json.dumps(trip).encode()
        self.transport.excluding = {1: (200, DUBAI_ROUTE)}
        self.assertEqual(self.post(route_payload()).json()["reason"], "no_bicycle_route")
        self.assertEqual(len(self.route_requests()), 1)

    def test_a_long_walk_says_where_to_ask_around_it(self):
        trip = json.loads(taking(600, walking({0: 0.15, 3: 0.15, 9: 0.2})))["trip"]
        with self.assertRaises(LongPushError) as raised:
            route_from_trip(trip, maximum_push_meters=100)
        self.assertEqual(str(raised.exception), "non-bicycle-maneuver")
        self.assertEqual(raised.exception.seconds, 600)
        # The first and the last point of DUBAI_ROUTE's shape.
        self.assertEqual(raised.exception.ends, ((25206617, 55269262), (25225649, 55262983)))
        # The route travels with the refusal only when a caller may serve it.
        self.assertIsNone(raised.exception.route)
        with self.assertRaises(LongPushError) as raised:
            route_from_trip(trip, maximum_push_meters=100, maximum_unavoidable_push_meters=500)
        self.assertEqual(raised.exception.route["distanceMeters"], 3194.0)
        self.assertEqual(len(raised.exception.around), 3)
        with self.assertRaises(LongPushError) as raised:
            route_from_trip(trip, maximum_push_meters=100, maximum_unavoidable_push_meters=199)
        self.assertIsNone(raised.exception.route)
        with self.assertRaises(LongPushError) as raised:
            route_from_trip(json.loads(typed({9: 40}, json.dumps({"trip": trip}).encode()))["trip"],
                            maximum_push_meters=100, maximum_unavoidable_push_meters=500)
        self.assertIsNone(raised.exception.route)
        around = raised.exception.around
        self.assertEqual(len(around), 3)
        # Maneuver 0 runs from the first shape point to the fourth.
        self.assertTrue(25.2065 < around[0][0] < 25.2067 and 55.2692 < around[0][1] < 55.2693, around)
        self.assertEqual(around[1], (DUBAI_MANEUVER_3_MIDDLE["lat"], DUBAI_MANEUVER_3_MIDDLE["lon"]))
        # Maneuver 9 runs along شارع الإبداع between shape points 81 and 117.
        self.assertTrue(25.2180 < around[2][0] < 25.2235 and 55.2640 < around[2][1] < 55.2690, around)

    def test_detours_never_accept_push_stretches(self):
        trip = json.loads(DUBAI_ROUTE)
        trip["trip"]["legs"][0]["maneuvers"][3]["travel_mode"] = "pedestrian"
        trip["trip"]["legs"][0]["maneuvers"][3]["length"] = 0.02
        self.transport.body = json.dumps(trip).encode()
        self.transport.excluding = {1: (200, DUBAI_ROUTE)}
        response = self.post(detour_payload(), path="/v1/bicycle-detours")
        self.assertEqual(response.json()["reason"], "no_bicycle_route")
        self.assertEqual(len(self.route_requests()), 1)

    def test_answers_beyond_the_size_caps_are_terminal_request_too_long(self):
        limits = route_size_limits(150_000)
        self.assertEqual(limits, RouteSizeLimits(upstream_bytes=2 * 1024 * 1024, shape_points=45_000,
                                                 maneuvers=3_000))
        within = oversized_trip(points=limits.shape_points, maneuvers=limits.maneuvers)
        self.transport.body = within
        response = self.post(route_payload())
        self.assertEqual(response.json()["status"], "ready", response.text)
        self.assertEqual(len(response.json()["route"]["pointsE6"]), 45_000)
        cases = {
            "too-many-points": oversized_trip(points=limits.shape_points + 1),
            "too-many-maneuvers": oversized_trip(points=10, maneuvers=limits.maneuvers + 1),
            "response-too-large": within + b" " * (limits.upstream_bytes - len(within) + 1),
        }
        for reason, body in cases.items():
            with self.subTest(reason=reason):
                self.transport.body = body
                with self.assertLogs("map_platform", level="INFO") as logs:
                    response = self.post(route_payload())
                self.assertEqual(response.status_code, 200, response.text)
                self.assertEqual(response.json()["status"], "unavailable")
                self.assertEqual(response.json()["reason"], "request_too_long")
                self.assertIn(f"outcome=request_too_long reason={reason}", "\n".join(logs.output))
        self.assertEqual(self.transport.requests[-1]["body"]["costing"], "bicycle")

    def test_size_caps_scale_with_the_configured_separation_and_keep_the_detour_floor(self):
        self.assertEqual(route_size_limits(1_000), RouteSizeLimits())
        self.assertEqual(route_size_limits(500_000), RouteSizeLimits(upstream_bytes=5_120_000,
                                                                     shape_points=150_000, maneuvers=10_000))
        # Detours keep their own caps; their overflow is terminal too.
        self.transport.body = oversized_trip(points=20_001)
        detour = self.post(detour_payload(), path="/v1/bicycle-detours")
        self.assertEqual(detour.status_code, 200, detour.text)
        self.assertEqual(detour.json()["reason"], "request_too_long")

    def test_upstream_failures_are_retryable_service_errors(self):
        self.transport.failure = "provider-timeout"
        response = self.post(route_payload())
        self.assertEqual(response.status_code, 503)
        self.assertEqual(response.json()["detail"]["code"], "bicycle_route_unavailable")
        self.assertEqual(response.headers["retry-after"], "30")
        self.assertEqual(response.headers["cache-control"], "private, no-store")
        self.assertNotIn("bicino-valhalla-test", response.text)
        self.transport.failure = None
        for status, body in ((500, b"{}"), (200, b"not json"), (400, valhalla_error(100)),
                             (200, json.dumps({"trip": {"legs": []}}).encode())):
            with self.subTest(status=status, body=body[:20]):
                self.transport.status = status
                self.transport.body = body
                response = self.post(route_payload())
                self.assertEqual(response.status_code, 503)
                self.assertEqual(response.json()["detail"]["code"], "bicycle_route_unavailable")

    def test_busy_route_slots_return_503_and_leave_detours_available(self):
        service = self.client.app.state.bicycle_route_service
        self.assertTrue(service._slots.acquire(blocking=False))
        self.assertTrue(service._slots.acquire(blocking=False))
        try:
            response = self.post(route_payload())
            self.assertEqual(response.status_code, 503)
            self.assertEqual(response.json()["detail"]["code"], "bicycle_route_busy")
            self.assertEqual(response.headers["retry-after"], "5")
            self.assertEqual(response.headers["cache-control"], "private, no-store")
            detour = self.post(detour_payload(), path="/v1/bicycle-detours")
            self.assertEqual(detour.status_code, 200, detour.text)
            self.assertEqual(detour.json()["status"], "ready")
        finally:
            service._slots.release()
            service._slots.release()
        self.assertEqual(self.post(route_payload()).status_code, 200)

    def test_credentials_attestation_and_validation_are_checked_before_routing(self):
        unauthenticated = self.client.post(
            "/v1/bicycle-routes",
            params={"clientInstallationId": self.credential["clientInstallationId"]},
            json=route_payload(),
        )
        self.assertEqual(unauthenticated.status_code, 401)
        wrong_token = self.post(route_payload(), {
            "clientInstallationId": self.credential["clientInstallationId"],
            "clientInstallationToken": self.credential["clientInstallationToken"][:-2] + "xx",
        })
        self.assertEqual(wrong_token.status_code, 401)
        installation_id, token = InstallationCredentialStore(INSTALLATION_SECRET).issue()
        unenrolled = self.post(route_payload(), {"clientInstallationId": installation_id,
                                                 "clientInstallationToken": token})
        self.assertEqual(unenrolled.status_code, 401)
        self.assertEqual(unenrolled.json()["detail"]["code"], "installation_attestation_required")
        payload_without_profile = route_payload()
        del payload_without_profile["profile"]
        invalid = [
            route_payload(schema="bicino-bicycle-detour-request-v1"),
            route_payload(requestId="not-a-uuid"),
            route_payload(requestId=str(uuid.uuid4()).upper()),
            route_payload(profile="mtb"),
            route_payload(profile="Road"),
            route_payload(profile=None),
            payload_without_profile,
            route_payload(locale="not a locale"),
            dict(route_payload(), routeSource="gpx"),
            dict(route_payload(), waypoints=[[1, 2]]),
            route_payload(origin={"latitudeE6": 25_206_600, "longitudeE6": 55_269_200, "courseDegrees": 1}),
            route_payload(origin={"latitudeE6": 25.2066, "longitudeE6": 55.2692}),
            route_payload(origin={"latitudeE6": True, "longitudeE6": 55_269_200}),
            route_payload(destination=None),
            route_payload(destination={"latitudeE6": 91_000_000, "longitudeE6": 0}),
            route_payload(destination={"latitudeE6": 25_206_650, "longitudeE6": 55_269_200}),
            route_payload(destination={"latitudeE6": 26_606_600, "longitudeE6": 55_269_200}),
        ]
        for payload in invalid:
            with self.subTest(payload=str(payload)[:100]):
                response = self.post(payload)
                self.assertEqual(response.status_code, 400, response.text)
                self.assertEqual(response.headers["cache-control"], "private, no-store")
                self.assertEqual(response.json()["detail"]["code"], "bicycle_route_invalid_request")
        self.assertEqual(self.transport.requests, [])

    def test_oversized_body_is_rejected_by_the_request_limit(self):
        payload = route_payload(locale="en-AE")
        payload["padding"] = "x" * (17 * 1024)
        response = self.post(payload)
        self.assertEqual(response.status_code, 413)
        self.assertEqual(self.transport.requests, [])

    def test_installation_and_ip_limits_apply_separately_from_detours(self):
        for variable, limit in (("MAP_PLATFORM_BICYCLE_ROUTE_LIMIT_PER_HOUR", "2"),
                                ("MAP_PLATFORM_BICYCLE_ROUTE_LIMIT_PER_DAY", "2"),
                                ("MAP_PLATFORM_BICYCLE_ROUTE_IP_LIMIT_PER_HOUR", "2")):
            # Counters persist in the data root, so each case gets its own.
            with self.subTest(variable=variable), tempfile.TemporaryDirectory() as data_root, \
                    patch.dict(os.environ, {variable: limit, "MAP_PLATFORM_DATA_ROOT": data_root,
                                            "MAP_PLATFORM_ARTIFACT_ROOT": str(Path(data_root) / "artifacts")}):
                client = self.make_client()
                credential = self.app_attest.issue_installation(client)
                statuses = [self.post(route_payload(), credential, client).status_code for _ in range(3)]
                detour = self.post(detour_payload(), credential, client, path="/v1/bicycle-detours")
                client.close()
                self.assertEqual(statuses, [200, 200, 429])
                self.assertEqual(detour.status_code, 200, detour.text)

    def test_capability_advertises_profiles_and_limits(self):
        response = self.client.get(
            "/v1/capabilities",
            params={"clientInstallationId": self.credential["clientInstallationId"]},
            headers={"X-Installation-Token": self.credential["clientInstallationToken"]},
        )
        self.assertEqual(response.status_code, 200, response.text)
        integrations = response.json()["integrations"]
        self.assertEqual(integrations["bicycleRoute"], {
            "available": True,
            "schema": "bicino-bicycle-route-request-v1",
            "provider": "bicino.valhalla",
            "attribution": "© OpenStreetMap contributors",
            "profiles": ["road", "gravel", "everyday", "mountain"],
            "maximumAlternatives": 2,
            "surfaces": True,
            "maximumSeparationMeters": 150000,
        })
        self.assertEqual(integrations["bicycleDetour"]["maximumSeparationMeters"], 15000)
        health = self.client.get("/healthz").json()
        self.assertEqual(health["bicycleRoute"], {"enabled": True, "provider": "bicino.valhalla"})
        self.assertNotIn("bicino-valhalla-test", json.dumps(health))


class SurfaceFallbackTests(BicycleRouteAPITests):
    """edge_walk answers 443 on some exact route shapes; walk_or_snap stands in."""

    def setUp(self):
        super().setUp()
        self.transport.trace_status = 400
        self.transport.trace_body = valhalla_error(443)

    def traces(self) -> list[dict]:
        return [r for r in self.transport.requests if r["url"].endswith("/trace_attributes")]

    def test_an_edge_walk_miss_is_retried_once_with_walk_or_snap(self):
        with self.assertLogs("map_platform", level="INFO") as logs:
            response = self.post(route_payload(surfaces=True))
        self.assertEqual(response.status_code, 200, response.text)
        body = response.json()
        self.assertEqual(set(body), {"schema", "status", "route", "reason"})
        self.assertEqual(body["route"]["surfaces"], SNAP_SURFACES)
        traces = self.traces()
        self.assertEqual([t["body"]["shape_match"] for t in traces], ["edge_walk", "walk_or_snap"])
        shape = json.loads(DUBAI_ROUTE)["trip"]["legs"][0]["shape"]
        for trace in traces:
            self.assertEqual(trace["url"], UPSTREAM + "/trace_attributes")
            self.assertEqual(trace["body"]["encoded_polyline"], shape)
            self.assertEqual(trace["body"]["costing"], "bicycle")
            self.assertEqual(trace["body"]["filters"],
                             {"attributes": ["edge.surface", "edge.length", "edge.use"], "action": "include"})
        # The retry gets what is left of the lookup's share of the 5 s budget.
        self.assertLessEqual(traces[1]["timeout"], traces[0]["timeout"])
        self.assertLessEqual(traces[0]["timeout"], 5.0)
        joined = "\n".join(logs.output)
        self.assertIn("surfaces edge_walk no match; retrying walk_or_snap", joined)
        self.assertIn("surfaces matched with walk_or_snap", joined)
        self.assertIn("surfaces=1", joined)
        self.assertNotIn("25.2", joined)
        self.assertNotIn("bicino-valhalla-test", joined)

    def test_only_a_walk_or_snap_match_close_to_the_route_length_counts(self):
        # DUBAI_ROUTE is 3,194 m long, so the tolerance is the 30 m floor.
        self.assertEqual(matched_length_tolerance_meters(3194.0), 30.0)
        for total_km, accepted in ((3.164, True), (3.224, True), (3.1639, False), (3.2241, False),
                                   (2.92, False), (6.4, False)):
            with self.subTest(total_km=total_km):
                self.transport.requests.clear()
                self.transport.snap_body = json.dumps({"edges": [
                    {"surface": "paved", "length": total_km},
                ]}).encode()
                with self.assertLogs("map_platform", level="INFO") as logs:
                    body = self.post(route_payload(surfaces=True)).json()
                self.assertEqual(body["status"], "ready")
                if accepted:
                    self.assertEqual(body["route"]["surfaces"]["pavedMeters"], round(total_km * 1000, 1))
                else:
                    self.assertNotIn("surfaces", body["route"])
                    self.assertIn("reason=walk-or-snap-length-mismatch", "\n".join(logs.output))
                self.assertEqual(len(self.traces()), 2)
        # A crossing counts toward the matched length and stays out of the surfaces.
        self.transport.snap_body = json.dumps({"edges": [
            {"surface": "paved", "length": 1.3},
            {"surface": "paved_smooth", "length": 1.89, "use": "ferry"},
        ]}).encode()
        body = self.post(route_payload(surfaces=True)).json()
        self.assertEqual(body["route"]["surfaces"],
                         {"pavedMeters": 1300.0, "gravelMeters": 0.0, "unpavedMeters": 0.0, "unknownMeters": 0.0})

    def test_a_refused_walk_or_snap_match_does_not_stop_the_alternatives_lookups(self):
        trip = json.loads(DUBAI_ROUTE)["trip"]
        self.transport.body = with_alternates(trip)
        # 154: walk_or_snap refuses routes over Valhalla's 200 km trace limit.
        for snap_status, snap_body in ((200, TRACE_EDGES), (400, valhalla_error(444)), (400, valhalla_error(154)),
                                       (200, b'{"edges": []}')):
            with self.subTest(snap_status=snap_status, snap_body=snap_body[:20]):
                self.transport.requests.clear()
                self.transport.snap_status = snap_status
                self.transport.snap_body = snap_body
                body = self.post(route_payload(alternatives=1, surfaces=True)).json()
                self.assertEqual(body["status"], "ready")
                self.assertEqual(len(body["alternatives"]), 1)
                self.assertFalse(any("surfaces" in item for item in [body["route"], *body["alternatives"]]))
                self.assertEqual([t["body"]["shape_match"] for t in self.traces()],
                                 ["edge_walk", "walk_or_snap", "edge_walk", "walk_or_snap"])

    def test_a_failing_walk_or_snap_service_stops_the_lookups(self):
        trip = json.loads(DUBAI_ROUTE)["trip"]
        self.transport.body = with_alternates(trip)
        for snap_status, snap_failure in ((200, "provider-timeout"), (503, None)):
            with self.subTest(snap_status=snap_status, snap_failure=snap_failure):
                self.transport.requests.clear()
                self.transport.snap_status = snap_status
                self.transport.snap_failure = snap_failure
                body = self.post(route_payload(alternatives=1, surfaces=True)).json()
                self.assertEqual(body["status"], "ready")
                self.assertFalse(any("surfaces" in item for item in [body["route"], *body["alternatives"]]))
                self.assertEqual([t["body"]["shape_match"] for t in self.traces()], ["edge_walk", "walk_or_snap"])

    def test_other_edge_walk_errors_are_not_retried(self):
        trip = json.loads(DUBAI_ROUTE)["trip"]
        self.transport.body = with_alternates(trip)
        for status, body in ((400, valhalla_error(442)), (400, valhalla_error(171)), (400, b"not json"),
                             (400, b'{"error_code": "443"}'), (500, valhalla_error(443))):
            with self.subTest(status=status, body=body[:24]):
                self.transport.requests.clear()
                self.transport.trace_status = status
                self.transport.trace_body = body
                with self.assertLogs("map_platform", level="INFO") as logs:
                    answer = self.post(route_payload(alternatives=1, surfaces=True)).json()
                self.assertEqual(answer["status"], "ready")
                self.assertEqual(len(answer["alternatives"]), 1)
                self.assertFalse(any("surfaces" in item for item in [answer["route"], *answer["alternatives"]]))
                # As before: one failed lookup, and none for the alternative.
                self.assertEqual([t["body"]["shape_match"] for t in self.traces()], ["edge_walk"])
                self.assertIn(f"surfaces unavailable status={status}", "\n".join(logs.output))

    def test_the_retry_stays_inside_the_lookups_time_budget(self):
        # The caller gives the lookup at most 5 s. The edge_walk miss comes
        # back after 1.5 s, so walk_or_snap gets about 3.5 s.
        with patch("map_platform.valhalla_bicycle.time") as clock:
            clock.monotonic.side_effect = [100.0, 101.5]
            body = self.post(route_payload(surfaces=True)).json()
        self.assertEqual(body["route"]["surfaces"], SNAP_SURFACES)
        traces = self.traces()
        self.assertAlmostEqual(traces[0]["timeout"], 5.0, places=1)
        self.assertAlmostEqual(traces[1]["timeout"], traces[0]["timeout"] - 1.5, places=6)

        # With under a second left, the route is served without asking again.
        self.transport.requests.clear()
        with patch("map_platform.valhalla_bicycle.time") as clock:
            clock.monotonic.side_effect = [100.0, 104.2]
            with self.assertLogs("map_platform", level="INFO") as logs:
                body = self.post(route_payload(surfaces=True)).json()
        self.assertEqual(body["status"], "ready")
        self.assertNotIn("surfaces", body["route"])
        self.assertEqual([t["body"]["shape_match"] for t in self.traces()], ["edge_walk"])
        self.assertIn("reason=edge-walk-no-match-budget", "\n".join(logs.output))

    def test_tolerance_grows_with_long_routes(self):
        self.assertEqual(matched_length_tolerance_meters(200.0), 30.0)
        self.assertEqual(matched_length_tolerance_meters(30_000.0), 30.0)
        self.assertAlmostEqual(matched_length_tolerance_meters(48_500.0), 48.5)
        self.assertAlmostEqual(matched_length_tolerance_meters(150_000.0), 150.0)


class ConfiguredLimitsTests(BicycleRouteAPITests):
    environment_overrides = {
        "MAP_PLATFORM_BICYCLE_ROUTE_MAX_SEPARATION_METERS": "200000",
        "MAP_PLATFORM_BICYCLE_ROUTE_TIMEOUT_SECONDS": "20",
    }

    def test_separation_and_timeout_follow_the_environment(self):
        response = self.post(route_payload(destination={"latitudeE6": 26_606_600, "longitudeE6": 55_269_200}))
        self.assertEqual(response.status_code, 200, response.text)
        self.assertEqual(self.transport.requests[-1]["timeout"], 20)
        capability = self.client.app.state.bicycle_route_service.capability()
        self.assertEqual(capability["maximumSeparationMeters"], 200000)


class TokenOnlyDevelopmentTests(BicycleRouteAPITests):
    environment_overrides = {"MAP_PLATFORM_BICYCLE_ROUTE_REQUIRE_APP_ATTEST": "0"}

    def test_token_only_installation_is_accepted_when_attestation_is_not_required(self):
        installation_id, token = InstallationCredentialStore(INSTALLATION_SECRET).issue()
        response = self.post(route_payload(), {"clientInstallationId": installation_id,
                                               "clientInstallationToken": token})
        self.assertEqual(response.status_code, 200, response.text)
        self.assertEqual(response.json()["status"], "ready")
        # The detour endpoint keeps its own App Attest requirement.
        detour = self.post(detour_payload(), {"clientInstallationId": installation_id,
                                              "clientInstallationToken": token}, path="/v1/bicycle-detours")
        self.assertEqual(detour.status_code, 401)


class DisabledRouteServiceTests(BicycleRouteAPITests):
    environment_overrides = {"MAP_PLATFORM_BICYCLE_ROUTE_ENABLED": "0"}

    def test_disabled_routes_report_unavailable_while_detours_stay_on(self):
        response = self.post(route_payload())
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["reason"], "service_disabled")
        self.assertEqual(self.transport.requests, [])
        capability = self.client.app.state.bicycle_route_service.capability()
        self.assertFalse(capability["available"])
        self.assertIsNone(capability["provider"])
        self.assertEqual(self.post(detour_payload(), path="/v1/bicycle-detours").json()["status"], "ready")


class UnconfiguredUpstreamTests(BicycleRouteAPITests):
    environment_overrides = {"MAP_PLATFORM_BICYCLE_ROUTING_UPSTREAM_URL": ""}

    def test_unconfigured_service_reports_unavailable_without_routing(self):
        response = self.post(route_payload())
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["reason"], "service_disabled")
        self.assertEqual(self.transport.requests, [])


class GradedGraphTests(BicycleRouteAPITests):
    """A graph graded with elevation credits its sources beside the OSM attribution."""

    environment_overrides = {
        "MAP_PLATFORM_BICYCLE_ROUTING_ELEVATION_SOURCES":
            "usgs-3dep-13, nrcan-mrdem-30,copernicus-glo30-public-2021,copernicus-glo90-2021",
    }

    def test_routes_detours_and_capabilities_carry_the_elevation_credits(self):
        expected = list(routing_graph_elevation_credits(
            ["usgs-3dep-13", "nrcan-mrdem-30", "copernicus-glo30-public-2021", "copernicus-glo90-2021"]))
        self.assertEqual(len(expected), 7)
        route = self.post(route_payload(alternatives=1)).json()
        self.assertEqual(route["status"], "ready")
        self.assertEqual(route["elevationAttribution"], expected)
        # Installed apps accept only this exact provider, so it never changes.
        for item in (route["route"], *route["alternatives"]):
            self.assertEqual(item["provider"], {"id": "bicino.valhalla",
                                                "attribution": "© OpenStreetMap contributors"})
        detour = self.post(detour_payload(), path="/v1/bicycle-detours").json()
        self.assertEqual(detour["status"], "ready")
        self.assertEqual(detour["elevationAttribution"], expected)
        self.assertEqual(detour["route"]["provider"]["attribution"], "© OpenStreetMap contributors")
        integrations = self.client.get(
            "/v1/capabilities",
            params={"clientInstallationId": self.credential["clientInstallationId"]},
            headers={"X-Installation-Token": self.credential["clientInstallationToken"]},
        ).json()["integrations"]
        for name in ("bicycleRoute", "bicycleDetour"):
            self.assertEqual(integrations[name]["elevationAttribution"], expected, name)
            self.assertEqual(integrations[name]["attribution"], "© OpenStreetMap contributors", name)

    def test_unavailable_answers_carry_no_credits(self):
        self.transport.status = 400
        self.transport.body = NO_PATH
        body = self.post(route_payload()).json()
        self.assertEqual(body["status"], "unavailable")
        self.assertNotIn("elevationAttribution", body)


class ClimbTests(BicycleRouteAPITests):
    """On a graded graph every route carries the climb of its stored height profile."""

    environment_overrides = GradedGraphTests.environment_overrides

    def route_requests(self):
        return [(r["body"].get("alternates"), r["body"].get("elevation_interval"))
                for r in self.transport.requests if r["url"].endswith("/route")]

    def test_each_route_carries_the_climb_of_its_own_height_profile(self):
        trip = json.loads(DUBAI_ROUTE)["trip"]
        answer = {"trip": with_heights(trip, DUBAI_HILL), "alternates": [
            {"trip": with_heights(trip, [5.0] * DUBAI_SAMPLES)},
            {"trip": with_heights(trip, ramp(40.0, 10.0, DUBAI_SAMPLES))},
        ]}
        self.transport.body = json.dumps(answer).encode()
        with self.assertLogs("map_platform", level="INFO") as logs:
            response = self.post(route_payload(alternatives=2, surfaces=True))
        self.assertEqual(response.status_code, 200, response.text)
        body = response.json()
        route = body["route"]
        self.assertEqual(set(route), {"provider", "travelMode", "distanceMeters", "durationSeconds", "pointsE6",
                                      "maneuvers", "profile", "ascentMeters", "descentMeters", "surfaces"})
        # 40 m down in steps of 0.25 m: 13 drops of 3 m count, the last metre does not.
        self.assertEqual((route["ascentMeters"], route["descentMeters"]), (60.0, 39.0))
        flat, downhill = body["alternatives"]
        self.assertEqual((flat["ascentMeters"], flat["descentMeters"]), (0.0, 0.0))
        self.assertEqual((downhill["ascentMeters"], downhill["descentMeters"]), (0.0, 30.0))
        # The heights come with the route: one /route request, then the surface lookups.
        self.assertEqual(self.route_requests(), [(2, 10)])
        self.assertEqual(len(self.transport.requests), 4)
        self.assertEqual(self.transport.requests[0]["timeout"], 15)
        joined = "\n".join(logs.output)
        self.assertIn("alternatives=2 surfaces=3 climbs=3", joined)
        # The heights themselves stay on the server.
        for item in (route, flat, downhill):
            self.assertNotIn("elevation", item)
        self.assertLess(len(response.content), 40_000)

    def test_a_route_without_a_usable_height_profile_is_served_without_its_climb(self):
        trip = json.loads(DUBAI_ROUTE)["trip"]
        level = [5.0] * DUBAI_SAMPLES
        cases = {
            "no profile": (trip, None),
            "not a list": (with_heights(trip, "5.0"), "invalid-profile"),
            "one height": (with_heights(trip, [5.0]), "invalid-profile"),
            "half the route": (with_heights(trip, level[:160]), "profile-length-mismatch"),
            "twice the route": (with_heights(trip, level * 2), "profile-length-mismatch"),
            "another interval": (with_heights(trip, level, interval=30.0), "profile-length-mismatch"),
            "no interval": (with_heights(trip, level, interval=None), "invalid-profile-interval"),
            "zero interval": (with_heights(trip, level, interval=0), "invalid-profile-interval"),
            "no-data height": (with_heights(trip, level[:-1] + [-32768.0]), "invalid-profile-height"),
            "too high": (with_heights(trip, [9000.5] + level[1:]), "invalid-profile-height"),
            "null height": (with_heights(trip, level[:100] + [None] + level[101:]), "invalid-profile-height"),
            "true height": (with_heights(trip, level[:100] + [True] + level[101:]), "invalid-profile-height"),
            "text height": (with_heights(trip, level[:100] + ["5"] + level[101:]), "invalid-profile-height"),
        }
        for name, (main, reason) in cases.items():
            with self.subTest(name=name):
                # The alternative's own profile is fine and still counts.
                self.transport.body = json.dumps({
                    "trip": main, "alternates": [{"trip": with_heights(trip, DUBAI_HILL)}],
                }).encode()
                with self.assertLogs("map_platform", level="INFO") as logs:
                    body = self.post(route_payload(alternatives=1)).json()
                self.assertEqual(body["status"], "ready", body)
                self.assertNotIn("ascentMeters", body["route"])
                self.assertNotIn("descentMeters", body["route"])
                self.assertEqual(body["route"]["distanceMeters"], 3194.0)
                self.assertEqual(body["alternatives"][0]["ascentMeters"], 60.0)
                joined = "\n".join(logs.output)
                self.assertIn("climbs=1", joined)
                if reason:
                    self.assertIn(f"bicycle route climb unavailable reason={reason}", joined)
                else:
                    self.assertNotIn("climb unavailable", joined)
        # NaN is not JSON, but Python reads it; it is no height either.
        self.transport.body = json.dumps({"trip": with_heights(trip, level[:-1] + [float("nan")])}).encode()
        self.assertNotIn("ascentMeters", self.post(route_payload()).json()["route"])

    def test_heights_too_big_to_read_never_cost_the_route(self):
        trip = json.loads(DUBAI_ROUTE)["trip"]
        with_profile = json.dumps({"trip": with_heights(trip, DUBAI_HILL)}).encode()
        too_big = b" " * (4 * 1024 * 1024)

        # Alternatives go first, as before; the route alone keeps its climb.
        self.transport.body_with_alternates = too_big
        self.transport.body_with_heights = with_profile
        body = self.post(route_payload(alternatives=2)).json()
        self.assertEqual((body["status"], body["alternatives"]), ("ready", []))
        self.assertEqual(body["route"]["ascentMeters"], 60.0)
        self.assertEqual(self.route_requests(), [(2, 10), (None, 10)])

        # A route that only fits without its heights is served without its climb.
        self.transport.requests.clear()
        self.transport.body_with_heights = too_big
        with self.assertLogs("map_platform", level="INFO") as logs:
            body = self.post(route_payload(alternatives=2)).json()
        self.assertEqual((body["status"], body["alternatives"]), ("ready", []))
        self.assertNotIn("ascentMeters", body["route"])
        self.assertEqual(self.route_requests(), [(2, 10), (None, 10), (None, None)])
        joined = "\n".join(logs.output)
        self.assertIn("retry without alternatives reason=response-too-large", joined)
        self.assertIn("retry without height profile reason=response-too-large", joined)

        self.transport.requests.clear()
        body = self.post(route_payload()).json()
        self.assertEqual(body["status"], "ready")
        self.assertNotIn("ascentMeters", body["route"])
        self.assertEqual(self.route_requests(), [(None, 10), (None, None)])

        # A route too big even without them is still terminal.
        self.transport.requests.clear()
        self.transport.body = too_big
        body = self.post(route_payload(alternatives=2)).json()
        self.assertEqual((body["status"], body["reason"]), ("unavailable", "request_too_long"))
        self.assertEqual(self.route_requests(), [(2, 10), (None, 10), (None, None)])

    def test_other_failures_are_not_asked_again_without_heights(self):
        self.transport.status = 400
        self.transport.body = NO_PATH
        body = self.post(route_payload(alternatives=2)).json()
        self.assertEqual((body["status"], body["reason"]), ("unavailable", "no_bicycle_route"))
        self.assertEqual(self.route_requests(), [(2, 10)])
        self.transport.requests.clear()
        self.transport.failure = "provider-timeout"
        self.assertEqual(self.post(route_payload()).status_code, 503)
        self.assertEqual(self.route_requests(), [(None, 10)])

    def test_the_size_cap_leaves_room_for_the_heights(self):
        plain = route_size_limits(150_000)
        graded = route_size_limits(150_000, height_profile=True)
        self.assertEqual(graded.upstream_bytes, plain.upstream_bytes + 150 * 6 * 1024)
        self.assertEqual((graded.shape_points, graded.maneuvers), (plain.shape_points, plain.maneuvers))
        # An answer over the plain cap and within the graded one is read.
        trip = json.loads(DUBAI_ROUTE)["trip"]
        answer = json.dumps({"trip": with_heights(trip, DUBAI_HILL)}).encode()
        self.transport.body = answer + b" " * (plain.upstream_bytes + 1 - len(answer))
        body = self.post(route_payload()).json()
        self.assertEqual(body["route"]["ascentMeters"], 60.0)
        self.assertEqual(self.route_requests(), [(None, 10)])

    def test_detours_are_not_asked_for_heights(self):
        detour = self.post(detour_payload(), path="/v1/bicycle-detours").json()
        self.assertEqual(detour["status"], "ready")
        self.assertNotIn("ascentMeters", detour["route"])
        self.assertNotIn("elevation_interval", self.transport.requests[-1]["body"])


class ClimbRuleTests(unittest.TestCase):
    """A rise counts once it is 3 m above the lowest point since (docs/bicycle-routes.md)."""

    @staticmethod
    def climb(heights):
        return profile_climb(heights, 10.0, (len(heights) - 1) * 10.0)

    def test_the_recorded_lisbon_profile_gives_the_reviews_climb(self):
        climb = profile_climb(
            LISBON_PROFILE["elevation"],
            LISBON_PROFILE["elevation_interval"],
            LISBON_PROFILE["lengthKilometres"] * 1000,
        )
        self.assertEqual(climb, (117.8, 38.1))
        # Every rise between neighbouring heights adds up to 125 m, and
        # 79 m separate the two ends.
        heights = LISBON_PROFILE["elevation"]
        self.assertEqual(round(sum(max(b - a, 0) for a, b in zip(heights, heights[1:]))), 125)
        self.assertEqual(round(heights[-1] - heights[0]), 79)

    def test_ripple_under_three_metres_is_not_climb(self):
        self.assertEqual(self.climb([10.0, 12.0, 10.0, 12.9, 10.0, 12.0]), (0.0, 0.0))
        self.assertEqual(self.climb([10.0, 10.0]), (0.0, 0.0))

    def test_a_rise_counts_from_the_lowest_point_once_it_is_three_metres(self):
        # 10 -> 13 counts 3 m; the next 2 m back up from 12 does not.
        self.assertEqual(self.climb([10.0, 12.0, 13.0, 12.0, 14.0]), (3.0, 0.0))
        # A dip below the start counts once it is climbed out of.
        self.assertEqual(self.climb([10.0, 8.0, 11.5]), (3.5, 0.0))
        # Up and over a hill.
        self.assertEqual(self.climb([0.0, 5.0, 10.0, 5.0, 0.0]), (10.0, 10.0))
        # Whole numbers are heights too.
        self.assertEqual(self.climb([0, 4, 1, 6]), (9.0, 3.0))

    def test_a_steady_slope_counts_in_three_metre_steps(self):
        # 1 m per sample: 10 m up counts 9 m, the last metre is below the step.
        self.assertEqual(self.climb(ramp(0.0, 10.0, 11)), (9.0, 0.0))
        self.assertEqual(self.climb(ramp(10.0, 0.0, 11)), (0.0, 9.0))

    def test_the_last_sample_may_close_a_shorter_step(self):
        level = [5.0] * 11
        for length in (91.0, 100.0, 130.0, 61.0):
            self.assertEqual(profile_climb(level, 10.0, length), (0.0, 0.0), length)
        for length in (59.0, 131.0):
            with self.subTest(length=length), self.assertRaisesRegex(ValueError, "profile-length-mismatch"):
                profile_climb(level, 10.0, length)
        # One percent of a long route is more than 30 m.
        long = [5.0] * 10_001
        self.assertEqual(profile_climb(long, 10.0, 100_900.0), (0.0, 0.0))
        with self.assertRaisesRegex(ValueError, "profile-length-mismatch"):
            profile_climb(long, 10.0, 101_100.0)


class ManeuverStreetTests(unittest.TestCase):
    """``street`` and ``exit``: the turn as data, beside Valhalla's sentence."""

    def maneuvers(self, answer: dict, reader_language: str | None = "en-AE") -> list[dict]:
        return route_from_trip(answer["trip"], reader_language=reader_language)["maneuvers"]

    def test_entering_a_roundabout_leads_onto_the_exit_maneuvers_street(self):
        enter, leave = self.maneuvers(with_roundabout())[5:7]
        # Not "Union Roundabout": the roundabout is not where the rider goes.
        self.assertEqual(enter["street"], "Al Wasl Road/D92")
        self.assertEqual(enter["exit"], 2)
        self.assertEqual(enter["instruction"], "Enter Union Roundabout and take the 2nd exit onto Al Wasl Road/D92.")
        self.assertEqual(leave["street"], "Al Wasl Road/D92")
        self.assertNotIn("exit", leave)

    def test_the_exit_street_named_otherwise_at_the_exit(self):
        answer = with_roundabout()
        leave = answer["trip"]["legs"][0]["maneuvers"][6]
        leave["begin_street_names"] = ["طريق الوصل", "Al Wasl Link"]
        enter, leave = self.maneuvers(answer)[5:7]
        # Valhalla's "onto" prints the names at the exit, then "Continue on" the others.
        self.assertEqual((enter["street"], leave["street"]), ("Al Wasl Link", "Al Wasl Link"))

    def test_a_roundabout_without_an_exit_maneuver_has_no_street(self):
        answer = with_roundabout()
        answer["trip"]["legs"][0]["maneuvers"][6]["type"] = 15
        enter = self.maneuvers(answer)[5]
        self.assertNotIn("street", enter)
        self.assertEqual(enter["exit"], 2)

    def test_the_exit_number_is_one_valhalla_would_state(self):
        for count, expected in ((1, 1), (10, 10), (0, None), (11, None), (-2, None), (True, None),
                                ("2", None), (2.0, None), (None, None)):
            with self.subTest(count=count):
                enter = self.maneuvers(with_roundabout(count))[5]
                self.assertEqual(enter.get("exit"), expected)
                # A count the route cannot use never costs the street.
                self.assertEqual(enter["street"], "Al Wasl Road/D92")
        # Only entering a roundabout states which exit.
        answer = json.loads(DUBAI_ROUTE)
        answer["trip"]["legs"][0]["maneuvers"][5]["roundabout_exit_count"] = 2
        self.assertNotIn("exit", self.maneuvers(answer)[5])

    def test_a_street_is_bounded_and_never_costs_the_route(self):
        for length, kept in ((256, True), (257, False)):
            with self.subTest(length=length):
                answer = json.loads(DUBAI_ROUTE)
                maneuver = answer["trip"]["legs"][0]["maneuvers"][7]
                maneuver["street_names"] = ["A" * (length - 4), "D92"]
                served = self.maneuvers(answer)[7]
                self.assertEqual("street" in served, kept)
                self.assertEqual(served["instruction"], "Turn left onto 71a شارع.")

    def test_street_names_in_three_scripts(self):
        answer = json.loads(DUBAI_ROUTE)
        maneuvers = answer["trip"]["legs"][0]["maneuvers"]
        maneuvers[6].update({"street_names": ["外堀通り", "Sotobori Street", "405"],
                             "instruction": "Turn right onto 外堀通り/Sotobori Street/405."})
        maneuvers[7].update({"street_names": ["Sheares Link", "薛尔思连路"],
                             "instruction": "Turn left onto Sheares Link/薛尔思连路."})
        maneuvers[8].update({"street_names": ["شارع السطوة", "Al Satwa Road", "D90"],
                             "instruction": "Turn right onto شارع السطوة/Al Satwa Road/D90."})
        for reader, expected in (
            ("en-US", ["Sotobori Street/405", "Sheares Link", "Al Satwa Road/D90"]),
            (None, ["Sotobori Street/405", "Sheares Link", "Al Satwa Road/D90"]),
            # Japanese and Chinese are both written in Han: a reader of
            # either keeps the Han name of a street in Tokyo or Singapore.
            ("ja-JP", ["外堀通り/405", "薛尔思连路", "Al Satwa Road/D90"]),
            ("zh-Hans-SG", ["外堀通り/405", "薛尔思连路", "Al Satwa Road/D90"]),
            ("ar-AE", ["Sotobori Street/405", "Sheares Link", "شارع السطوة/D90"]),
        ):
            with self.subTest(reader=reader):
                served = self.maneuvers(answer, reader)[6:9]
                self.assertEqual([maneuver["street"] for maneuver in served], expected)
                # The same names as the sentence.
                for maneuver in served:
                    self.assertIn(maneuver["street"], maneuver["instruction"])


class ServiceTests(unittest.TestCase):
    def test_elevation_sources_must_have_reviewed_credits(self):
        for value in ("other-dem", "usgs-3dep-13,,nrcan-mrdem-30", "usgs-3dep-13,usgs-3dep-13"):
            with self.subTest(value=value), \
                    patch.dict(os.environ, {"MAP_PLATFORM_BICYCLE_ROUTING_ELEVATION_SOURCES": value}), \
                    self.assertRaises(ValueError):
                BicycleRouteService.from_environment()
        with patch.dict(os.environ, {"MAP_PLATFORM_BICYCLE_ROUTING_ELEVATION_SOURCES": " "}):
            self.assertNotIn("elevationAttribution", BicycleRouteService.from_environment().capability())

    def test_concurrency_cap_is_enforced_inside_the_service(self):
        nested: list[BaseException] = []

        class ReentrantTransport(RoutingTransport):
            def request(self, **kwargs):
                try:
                    service.create_route(route_payload())
                except BicycleRouteBusyError as exc:
                    nested.append(exc)
                return super().request(**kwargs)

        service = BicycleRouteService(UPSTREAM, transport=ReentrantTransport(), maximum_concurrent=1)
        self.assertEqual(service.create_route(route_payload())["status"], "ready")
        self.assertEqual(len(nested), 1)

    def test_environment_bounds_are_validated(self):
        for variable, value in (("MAP_PLATFORM_BICYCLE_ROUTE_MAX_SEPARATION_METERS", "600000"),
                                ("MAP_PLATFORM_BICYCLE_ROUTE_MAX_CONCURRENT", "0"),
                                ("MAP_PLATFORM_BICYCLE_ROUTE_TIMEOUT_SECONDS", "1"),
                                ("MAP_PLATFORM_BICYCLE_ROUTE_MAX_PUSH_METERS", "501"),
                                ("MAP_PLATFORM_BICYCLE_ROUTE_MAX_UNAVOIDABLE_PUSH_METERS", "2001"),
                                ("MAP_PLATFORM_BICYCLE_ROUTE_ENABLED", "maybe")):
            with self.subTest(variable=variable), patch.dict(os.environ, {variable: value}), \
                    self.assertRaises(ValueError):
                BicycleRouteService.from_environment()

    def test_separation_limits(self):
        with self.assertRaises(BicycleRouteRequestError):
            parse_request(route_payload(destination={"latitudeE6": 25_206_650, "longitudeE6": 55_269_200}),
                          maximum_separation_meters=150_000)
        parsed = parse_request(route_payload(profile="everyday"), maximum_separation_meters=150_000)
        self.assertEqual(parsed.profile, "everyday")
        self.assertEqual(parsed.locale, "en-AE")


class NoUnavoidablePushTests(BicycleRouteAPITests):
    environment_overrides = {"MAP_PLATFORM_BICYCLE_ROUTE_MAX_UNAVOIDABLE_PUSH_METERS": "0"}

    def test_serving_a_walk_nothing_rides_around_can_be_turned_off(self):
        self.transport.body = walking({11: 0.15, 12: 0.0})
        self.transport.excluding = {1: (400, NO_PATH)}
        self.assertEqual(self.post(route_payload()).json()["reason"], "no_bicycle_route")
        self.assertEqual(len(self.route_requests()), 2)
        # A route around is still asked for and served.
        self.transport.excluding = {1: (200, DUBAI_ROUTE)}
        self.assertEqual(self.post(route_payload()).json()["status"], "ready")


class StrictPushRouteTests(BicycleRouteAPITests):
    environment_overrides = {"MAP_PLATFORM_BICYCLE_ROUTE_MAX_PUSH_METERS": "0"}

    def test_push_allowance_can_be_turned_off(self):
        trip = json.loads(DUBAI_ROUTE)
        trip["trip"]["legs"][0]["maneuvers"][3]["travel_mode"] = "pedestrian"
        trip["trip"]["legs"][0]["maneuvers"][3]["length"] = 0.02
        self.transport.body = json.dumps(trip).encode()
        self.transport.excluding = {1: (200, DUBAI_ROUTE)}
        response = self.post(route_payload())
        self.assertEqual(response.json()["reason"], "no_bicycle_route")
        # With no walk allowed there is none to ask around.
        self.assertEqual(len(self.route_requests()), 1)


if __name__ == "__main__":
    unittest.main()

