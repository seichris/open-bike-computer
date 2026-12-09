"""General point-to-point bicycle routes with a rider-chosen profile.

Create a Route builds a multi-stop route one leg at a time. For bicycle legs
the app offers four Valhalla bicycle profiles (road, gravel, everyday,
mountain); each leg is one request to this endpoint carrying exactly two
coordinates, the leg's origin and destination. A request may also ask for up
to two alternative routes and a surface breakdown of each route. On a graph
graded with elevation every route also carries its ascent and descent, read
from the heights the graph stores along it. The points
are forwarded to Bicino's internal Valhalla service with the ``bicycle``
costing and the profile's costing options; the response is a bicycle route
whose maneuvers are all ``travel_mode == "bicycle"``, except short pedestrian push stretches of at most
``MAP_PLATFORM_BICYCLE_ROUTE_MAX_PUSH_METERS`` each (100 m by default). When
Valhalla's answer walks further, the service asks again with that stretch
excluded and serves the route that rides around it, unless that takes more
than ``MAXIMUM_RIDE_AROUND_SECONDS`` longer. When nothing rides around it,
the leg is served with the walk if that is at most
``MAP_PLATFORM_BICYCLE_ROUTE_MAX_UNAVOIDABLE_PUSH_METERS`` (500 m by
default) and has no stairs.

The service shares the upstream with saved-route detours but has its own
concurrency slots, timeout and rate limits, so leg planning cannot take the
detour slots a rider needs mid-ride.

Neither coordinates nor routes are stored or logged. Logs carry only outcome
codes and the profile name. The upstream URL is an internal service address
and never leaves the server.
"""

from __future__ import annotations

import logging
import os
import threading
import time
from dataclasses import dataclass
from types import MappingProxyType
from typing import Any, Mapping, Sequence

from .route_elevation_providers import ElevationTransport, UrllibElevationTransport
from .valhalla_bicycle import (
    ATTRIBUTION,
    MINIMUM_SEPARATION_METERS,
    MINIMUM_SURFACE_TIMEOUT_SECONDS,
    PROVIDER_ID,
    DEFAULT_SIZE_LIMITS,
    MapPoint,
    RouteSizeLimits,
    ValhallaBicycleRouter,
    ValhallaOutcome,
    ValhallaUnavailableError,
    bicycle_route_body,
    break_location,
    elevation_credits_from_environment,
    environment_enabled,
    environment_integer,
    haversine_meters,
    parse_locale,
    parse_point,
    parse_request_id,
    upstream_route_url,
)

REQUEST_SCHEMA = "bicino-bicycle-route-request-v1"
RESPONSE_SCHEMA = "bicino-bicycle-route-response-v1"
REQUEST_FIELDS = frozenset({
    "schema", "requestId", "origin", "destination", "profile", "locale", "alternatives", "surfaces",
})
MAXIMUM_ALTERNATIVES = 2
POINT_FIELDS = frozenset({"latitudeE6", "longitudeE6"})

# Rider-facing profile -> Valhalla bicycle costing options. Valhalla 3.9.2
# lowercases bicycle_type and treats anything other than road, cross or
# mountain as hybrid, so only these exact values are sent. The type also sets
# the default speed (road 25, cross 20, hybrid 18 km/h), the per-surface speed
# factors and the worst surface the bike tolerates before avoid_bad_surfaces
# applies (road: compacted, cross: gravel, hybrid: dirt).
# - road: smooth surfaces first. avoid_bad_surfaces 0.9 penalises unpaved
#   surfaces heavily without making them impassable (1.0 would), so a leg that
#   starts or ends on a short unpaved stretch still routes.
# - gravel: a cyclocross/gravel bike that tolerates unpaved surfaces and
#   prefers quieter ways over roads.
# - everyday: a city/hybrid bike, low-stress streets, mild hill avoidance,
#   moderate dislike of rough surfaces.
# - mountain: a mountain bike (default 16 km/h) that accepts any surface the
#   graph allows bicycles on and prefers paths and tracks over roads.
# Ferries are never used. use_hills acts only on a graph graded with
# elevation; development and production serve one
# (MAP_PLATFORM_BICYCLE_ROUTING_ELEVATION_SOURCES names its grading sources).
# Everyday's use_hills 0.25 was chosen before any graph was graded and was
# reviewed on the graded planet graph of 2026-12-01: kept. Over 320 random
# 2-8 km legs in eight hilly cities graded from lidar it rides 2.6% further
# than use_hills 1.0 and has 34% fewer metres at 10% or steeper; 0.5 has 31%
# fewer for 2.0%, 0 has 42% fewer for 3.6%, and flat-city routes do not get
# longer. See "Everyday's hill setting" in docs/bicycle-routes.md.
PROFILES: Mapping[str, Mapping[str, Any]] = MappingProxyType({
    "road": MappingProxyType({
        "bicycle_type": "road",
        "use_roads": 0.5,
        "use_hills": 0.5,
        "use_ferry": 0.0,
        "avoid_bad_surfaces": 0.9,
    }),
    "gravel": MappingProxyType({
        "bicycle_type": "cross",
        "use_roads": 0.2,
        "use_hills": 0.5,
        "use_ferry": 0.0,
        "avoid_bad_surfaces": 0.0,
    }),
    "everyday": MappingProxyType({
        "bicycle_type": "hybrid",
        "use_roads": 0.25,
        "use_hills": 0.25,
        "use_ferry": 0.0,
        "avoid_bad_surfaces": 0.5,
    }),
    "mountain": MappingProxyType({
        "bicycle_type": "mountain",
        "use_roads": 0.1,
        "use_hills": 0.5,
        "use_ferry": 0.0,
        "avoid_bad_surfaces": 0.0,
    }),
})
PROFILE_NAMES = ("road", "gravel", "everyday", "mountain")
DEFAULT_MAXIMUM_SEPARATION_METERS = 150_000
DEFAULT_TIMEOUT_SECONDS = 15
# All surface lookups of one request share this budget, so a slow
# /trace_attributes adds seconds, not one full timeout per route.
SURFACE_BUDGET_SECONDS = 5.0
DEFAULT_MAXIMUM_CONCURRENT = 2
# A pedestrian maneuver up to this length is pushing the bike (walkways and
# path connectors). A longer one is asked around, and without a route around
# it either served with the leg or the end of it (see below). Detours keep 0.
DEFAULT_MAXIMUM_PUSH_METERS = 100
# A walk nothing rides around is served with the leg up to this length: the
# rider's point inside a pedestrian area, the pier onto a ferry, a footbridge
# with no sensible way round. A longer one, and any with stairs, a lift or an
# escalator, makes the leg no_bicycle_route. 0, or a value not above the limit
# above, never serves such a walk. Chris approved this on 2026-12-03.
DEFAULT_MAXIMUM_UNAVOIDABLE_PUSH_METERS = 500
# Valhalla takes a longer walk where that costs it less than riding around: a
# bridge or a shopping street closed to riding, for example. Such a leg is
# asked again, up to this many times, with every too-long walk so far
# excluded. See "Push-the-bike stretches" in docs/bicycle-routes.md for what
# the retries found in 36 city centres.
MAXIMUM_PUSH_RETRIES = 2
# The route around is served when Valhalla's own time for it is at most this
# much longer than for the route with the walk. Where the walk is the only
# sensible way, the pier onto a ferry for example, the route around can be
# several times the leg, and the walk counts as one nothing rides around.
MAXIMUM_RIDE_AROUND_SECONDS = 300
# All retries of one request share this much time, so that the first answer,
# the retries and the surface lookups together stay inside the app's 30 s.
# Every request Valhalla gets for a retry counts, the ones that drop
# alternatives or heights from an answer too big as well.
RIDE_AROUND_BUDGET_SECONDS = 8.0
MINIMUM_RIDE_AROUND_TIMEOUT_SECONDS = 1.0
# A route around has to start and end within this distance of where the
# route with the walk does. With a rider's way excluded, Valhalla could
# match the point to another way and answer for somewhere else.
RIDE_AROUND_SAME_END_METERS = 10.0
# Extra Valhalla JSON allowed per straight-line kilometre of the longest leg
# when answers carry height profiles (see route_size_limits).
HEIGHT_PROFILE_BYTES_PER_KILOMETRE = 6 * 1024
_LOGGER = logging.getLogger(__name__)


def route_size_limits(maximum_separation_meters: float, *, height_profile: bool = False) -> RouteSizeLimits:
    """Answer-size caps that grow with the longest leg the service accepts.

    Measured 2026-11-24 on UAE, Oman, Saudi and Argentina legs of 60-218 km:
    at most 30 shape points, 1.8 maneuvers and 1 KiB of Valhalla JSON per
    route kilometre, with routes up to about 1.5 times the straight-line
    separation. The per-straight-line-kilometre budgets below leave roughly a
    five- to tenfold margin and never fall below the detour caps. A route that
    still exceeds them is ``request_too_long``.

    ``height_profile`` adds room for the heights a graded graph's answers
    carry, so asking for them never turns away an answer that fitted without
    them. Measured 2026-12-02 on the planet graph of 2026-12-01, on legs of
    3-160 km with alternatives: 0.5-0.6 KiB of JSON per route kilometre. Three
    routes of 1.5 times the separation make that 2.7 KiB per straight-line
    kilometre; ``HEIGHT_PROFILE_BYTES_PER_KILOMETRE`` allows about twice as
    much.
    """

    kilometres = maximum_separation_meters / 1000
    upstream_bytes = max(DEFAULT_SIZE_LIMITS.upstream_bytes, int(kilometres * 10 * 1024))
    if height_profile:
        upstream_bytes += int(kilometres * HEIGHT_PROFILE_BYTES_PER_KILOMETRE)
    return RouteSizeLimits(
        upstream_bytes=upstream_bytes,
        shape_points=max(DEFAULT_SIZE_LIMITS.shape_points, int(kilometres * 300)),
        maneuvers=max(DEFAULT_SIZE_LIMITS.maneuvers, int(kilometres * 20)),
    )


class BicycleRouteRequestError(ValueError):
    def __init__(self, message: str):
        super().__init__(message)
        self.code = "bicycle_route_invalid_request"


class BicycleRouteBusyError(RuntimeError):
    retry_after_seconds = 5


class BicycleRouteUnavailableError(RuntimeError):
    """The internal routing service is unreachable or misbehaving."""

    retry_after_seconds = 30

    def __init__(self, reason: str):
        super().__init__(reason)
        self.reason = reason


@dataclass(frozen=True)
class BicycleRouteRequest:
    request_id: str
    origin: MapPoint
    destination: MapPoint
    profile: str
    locale: str
    alternatives: int = 0
    surfaces: bool = False


def parse_request(payload: Any, *, maximum_separation_meters: float) -> BicycleRouteRequest:
    error = BicycleRouteRequestError
    if not isinstance(payload, dict):
        raise error("request body must be a JSON object")
    unknown = set(payload) - REQUEST_FIELDS
    if unknown:
        raise error("request has invalid fields: " + ", ".join(sorted(unknown)))
    if payload.get("schema") != REQUEST_SCHEMA:
        raise error("unsupported request schema")
    request_id = parse_request_id(payload, error)
    origin, _ = parse_point(payload.get("origin"), POINT_FIELDS, "origin", error)
    destination, _ = parse_point(payload.get("destination"), POINT_FIELDS, "destination", error)
    profile = payload.get("profile")
    if not isinstance(profile, str) or profile not in PROFILES:
        raise error("profile must be one of " + ", ".join(PROFILE_NAMES))
    locale = parse_locale(payload, error)
    alternatives = payload.get("alternatives", 0)
    if type(alternatives) is not int or not 0 <= alternatives <= MAXIMUM_ALTERNATIVES:
        raise error(f"alternatives must be an integer from 0 to {MAXIMUM_ALTERNATIVES}")
    surfaces = payload.get("surfaces", False)
    if type(surfaces) is not bool:
        raise error("surfaces must be true or false")
    separation = haversine_meters(origin, destination)
    if separation < MINIMUM_SEPARATION_METERS:
        raise error("origin and destination are too close for a route")
    if separation > maximum_separation_meters:
        raise error("origin and destination are too far apart for a route")
    return BicycleRouteRequest(
        request_id=request_id,
        origin=origin,
        destination=destination,
        profile=profile,
        locale=locale,
        alternatives=alternatives,
        surfaces=surfaces,
    )


def upstream_body(
    request: BicycleRouteRequest,
    *,
    alternates: int | None = None,
    height_profile: bool = False,
    exclude: Sequence[tuple[float, float]] = (),
) -> bytes:
    return bicycle_route_body(
        break_location(request.origin),
        request.destination,
        PROFILES[request.profile],
        request.locale,
        alternates=request.alternatives if alternates is None else alternates,
        height_profile=height_profile,
        exclude=exclude,
    )


class BicycleRouteService:
    def __init__(
        self,
        upstream_url: str | None,
        *,
        transport: ElevationTransport | None = None,
        timeout_seconds: float = DEFAULT_TIMEOUT_SECONDS,
        maximum_concurrent: int = DEFAULT_MAXIMUM_CONCURRENT,
        maximum_separation_meters: float = DEFAULT_MAXIMUM_SEPARATION_METERS,
        maximum_push_meters: float = DEFAULT_MAXIMUM_PUSH_METERS,
        maximum_unavoidable_push_meters: float = DEFAULT_MAXIMUM_UNAVOIDABLE_PUSH_METERS,
        elevation_credits: Sequence[str] = (),
    ):
        route_url = upstream_route_url(upstream_url) if upstream_url else None
        # Only a graph graded with elevation stores heights worth reading, and
        # a deployment says it serves one by naming the graph's sources.
        self._reads_climb = bool(elevation_credits)
        self._router = (
            ValhallaBicycleRouter(
                route_url,
                transport=transport or UrllibElevationTransport(),
                timeout_seconds=timeout_seconds,
                logger=_LOGGER,
                log_label="bicycle route",
                size_limits=route_size_limits(maximum_separation_meters, height_profile=self._reads_climb),
                maximum_push_meters=maximum_push_meters,
                maximum_unavoidable_push_meters=maximum_unavoidable_push_meters,
            )
            if route_url is not None
            else None
        )
        self._slots = threading.BoundedSemaphore(maximum_concurrent)
        self._maximum_separation_meters = maximum_separation_meters
        self._elevation_credits = tuple(elevation_credits)

    @classmethod
    def from_environment(cls, *, transport: ElevationTransport | None = None) -> "BicycleRouteService":
        upstream = os.environ.get("MAP_PLATFORM_BICYCLE_ROUTING_UPSTREAM_URL") or None
        if not environment_enabled("MAP_PLATFORM_BICYCLE_ROUTE_ENABLED"):
            upstream = None
        return cls(
            upstream,
            transport=transport,
            timeout_seconds=float(environment_integer(
                "MAP_PLATFORM_BICYCLE_ROUTE_TIMEOUT_SECONDS", DEFAULT_TIMEOUT_SECONDS, 2, 60,
            )),
            maximum_concurrent=environment_integer(
                "MAP_PLATFORM_BICYCLE_ROUTE_MAX_CONCURRENT", DEFAULT_MAXIMUM_CONCURRENT, 1, 32,
            ),
            maximum_separation_meters=float(environment_integer(
                "MAP_PLATFORM_BICYCLE_ROUTE_MAX_SEPARATION_METERS",
                DEFAULT_MAXIMUM_SEPARATION_METERS, 1_000, 500_000,
            )),
            maximum_push_meters=float(environment_integer(
                "MAP_PLATFORM_BICYCLE_ROUTE_MAX_PUSH_METERS", DEFAULT_MAXIMUM_PUSH_METERS, 0, 500,
            )),
            maximum_unavoidable_push_meters=float(environment_integer(
                "MAP_PLATFORM_BICYCLE_ROUTE_MAX_UNAVOIDABLE_PUSH_METERS",
                DEFAULT_MAXIMUM_UNAVOIDABLE_PUSH_METERS, 0, 2_000,
            )),
            elevation_credits=elevation_credits_from_environment(),
        )

    @property
    def enabled(self) -> bool:
        return self._router is not None

    def capability(self) -> dict[str, Any]:
        capability = {
            "available": self.enabled,
            "schema": REQUEST_SCHEMA,
            "provider": PROVIDER_ID if self.enabled else None,
            "attribution": ATTRIBUTION if self.enabled else None,
            "profiles": list(PROFILE_NAMES),
            "maximumAlternatives": MAXIMUM_ALTERNATIVES,
            "surfaces": True,
            "maximumSeparationMeters": int(self._maximum_separation_meters),
        }
        if self.enabled and self._elevation_credits:
            capability["elevationAttribution"] = list(self._elevation_credits)
        return capability

    def public_summary(self) -> dict[str, Any]:
        return {"enabled": self.enabled, "provider": PROVIDER_ID}

    def create_route(self, payload: Any) -> dict[str, Any]:
        request = parse_request(payload, maximum_separation_meters=self._maximum_separation_meters)
        if self._router is None:
            return _unavailable("service_disabled")
        if not self._slots.acquire(blocking=False):
            raise BicycleRouteBusyError()
        try:
            return self._route(request)
        finally:
            self._slots.release()

    def _ask(
        self,
        request: BicycleRouteRequest,
        exclude: Sequence[tuple[float, float]] = (),
        *,
        first_form: int = 0,
        deadline: float | None = None,
    ) -> tuple[ValhallaOutcome | None, int]:
        """Valhalla's answer for the leg with the ways at ``exclude`` left out.

        The leg is asked in up to three forms: as the rider asked, without
        alternatives, and without alternatives and heights. A later form is
        asked only when the one before was too big to answer. Returns the
        answer and the index of the form that gave it, so that asking again
        can start at ``first_form`` instead of repeating forms known to be
        too big.

        With a ``deadline`` (``time.monotonic()``), each request gets only
        the time left until then. The answer is None when that is too little
        for the first request, and the last too-big answer when it runs out
        between forms.
        """

        assert self._router is not None
        forms = [(request.alternatives, self._reads_climb, None)]
        if request.alternatives:
            forms.append((0, self._reads_climb, "alternatives"))
        if self._reads_climb:
            # The heights never cost the rider the route: it is served
            # without its climb when it only fits without them.
            forms.append((0, False, "height profile"))
        outcome: ValhallaOutcome | None = None
        index = min(first_form, len(forms) - 1)
        while True:
            alternates, height_profile, dropped = forms[index]
            timeout_seconds = None
            if deadline is not None:
                remaining = deadline - time.monotonic()
                if remaining < MINIMUM_RIDE_AROUND_TIMEOUT_SECONDS:
                    return outcome, index
                timeout_seconds = min(remaining, self._router.timeout_seconds)
            if outcome is not None:
                _LOGGER.info("bicycle route retry without %s reason=response-too-large", dropped)
            outcome = self._router.route(
                upstream_body(request, alternates=alternates, height_profile=height_profile, exclude=exclude),
                timeout_seconds,
                reader_language=request.locale,
            )
            if outcome.route is not None or not outcome.response_too_large or index == len(forms) - 1:
                return outcome, index
            index += 1

    def _ride_around(self, request: BicycleRouteRequest, walked: ValhallaOutcome, form: int) -> ValhallaOutcome:
        """The route that rides around the too-long walks of ``walked``, or ``walked`` itself.

        ``walked`` is an answer refused only for walking too far, given by
        form ``form`` of the leg (see ``_ask``). A route around counts when
        every walk on it is within the limit, it takes at most
        ``MAXIMUM_RIDE_AROUND_SECONDS`` longer than the refused one, and it
        starts and ends where the refused one does. Asking again never costs
        the rider the answer they have: after a retry that fails or runs out
        of time the leg is as if nothing rode around the walk.
        """

        slowest = walked.long_push_seconds + MAXIMUM_RIDE_AROUND_SECONDS
        deadline = time.monotonic() + RIDE_AROUND_BUDGET_SECONDS
        excluded: tuple[tuple[float, float], ...] = ()
        answer = walked
        for _ in range(MAXIMUM_PUSH_RETRIES):
            excluded += answer.long_pushes
            try:
                asked, form = self._ask(request, excluded, first_form=form, deadline=deadline)
            except ValhallaUnavailableError as exc:
                _LOGGER.info("bicycle route retry around long pushes failed reason=%s", exc.reason)
                return walked
            if asked is None:
                _LOGGER.info("bicycle route retry around long pushes stopped reason=budget")
                return walked
            _LOGGER.info("bicycle route retry around long pushes excluded=%d", len(excluded))
            answer = asked
            if answer.route is not None:
                points = answer.route["pointsE6"]
                if answer.route["durationSeconds"] > slowest:
                    reason = "too-slow"
                elif not _same_ends((points[0], points[-1]), walked.long_push_ends):
                    # With its way excluded, Valhalla matched the rider's
                    # point to another one.
                    reason = "other-ends"
                else:
                    return answer
                _LOGGER.info("bicycle route retry around long pushes refused reason=%s", reason)
                return walked
            if not answer.long_pushes or answer.long_push_seconds > slowest:
                # No route without the walk, or one that already takes too
                # long and still walks too far.
                return walked
            if set(answer.long_pushes) <= set(excluded):
                # The same walk again: the exclusion missed it. A point on
                # stairs does: for a bicycle Valhalla matches it to the
                # nearest other way, 53 m off on the Hong Kong Trail.
                _LOGGER.info("bicycle route retry around long pushes stopped reason=same-walk")
                return walked
        return walked

    def _route(self, request: BicycleRouteRequest) -> dict[str, Any]:
        try:
            outcome, form = self._ask(request)
        except ValhallaUnavailableError as exc:
            raise BicycleRouteUnavailableError(exc.reason) from None
        assert outcome is not None
        if outcome.route is None and outcome.long_pushes:
            walked = outcome
            outcome = self._ride_around(request, walked, form)
            if outcome.route is None and walked.walked is not None:
                # Nothing rides around the walk in time, and it is one a
                # rider can be asked to make: the leg keeps Valhalla's route.
                _LOGGER.info("bicycle route served with unavoidable pushes=%d", len(walked.long_pushes))
                outcome = walked.walked
        if outcome.route is None:
            return _unavailable(outcome.reason or "no_bicycle_route")
        routes = [outcome.route, *outcome.alternatives[: request.alternatives]]
        answered = []
        deadline = time.monotonic() + SURFACE_BUDGET_SECONDS
        looking_up_surfaces = request.surfaces
        for route, shape, climb in zip(routes, outcome.shapes, outcome.climbs):
            item = {**route, "profile": request.profile}
            if climb is not None:
                item["ascentMeters"], item["descentMeters"] = climb
            remaining = deadline - time.monotonic()
            if looking_up_surfaces and remaining < MINIMUM_SURFACE_TIMEOUT_SECONDS:
                _LOGGER.info("bicycle route surfaces skipped reason=budget")
                looking_up_surfaces = False
            if looking_up_surfaces:
                try:
                    # An edge_walk miss is retried inside this same timeout,
                    # so the retry never stretches the shared budget.
                    breakdown = self._router.surface_breakdown(
                        shape,
                        route["distanceMeters"],
                        timeout_seconds=min(remaining, self._router.timeout_seconds),
                    )
                except ValhallaUnavailableError:
                    # One failed lookup means the others would fail too.
                    looking_up_surfaces = False
                    breakdown = None
                if breakdown is not None:
                    item["surfaces"] = breakdown
            answered.append(item)
        _LOGGER.info(
            "bicycle route outcome=ready profile=%s maneuvers=%d alternatives=%d surfaces=%d climbs=%d",
            request.profile,
            len(answered[0]["maneuvers"]),
            len(answered) - 1,
            sum(1 for item in answered if "surfaces" in item),
            sum(1 for item in answered if "ascentMeters" in item),
        )
        body: dict[str, Any] = {"schema": RESPONSE_SCHEMA, "status": "ready", "route": answered[0], "reason": None}
        if request.alternatives:
            body["alternatives"] = answered[1:]
        if self._elevation_credits:
            # Only for a graded graph, so an ungraded deployment's answer is unchanged.
            body["elevationAttribution"] = list(self._elevation_credits)
        return body


def _same_ends(ends: tuple[Sequence[int], Sequence[int]], others: tuple[Sequence[int], Sequence[int]] | None) -> bool:
    """Whether two routes, given as their first and last ``[latitudeE6, longitudeE6]``, share both ends."""

    if others is None:
        return False
    return all(
        haversine_meters(MapPoint(a[0], a[1]), MapPoint(b[0], b[1])) <= RIDE_AROUND_SAME_END_METERS
        for a, b in zip(ends, others)
    )


def _unavailable(reason: str) -> dict[str, Any]:
    return {"schema": RESPONSE_SCHEMA, "status": "unavailable", "route": None, "reason": reason}
