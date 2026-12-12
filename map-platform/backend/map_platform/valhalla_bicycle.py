"""Shared plumbing for Bicino's internal Valhalla bicycle routing.

Both the saved-route detour endpoint and the general bicycle route endpoint
send two coordinates to the same internal Valhalla service with the
``bicycle`` costing only, and convert its answer into one route shape. This
module holds the pieces they share: request-field parsing, the upstream
transport call, Valhalla error-code mapping, the precision-6 polyline decoder
and the trip-to-route conversion that refuses non-bicycle maneuvers (a router
may allow short pedestrian push segments; detours allow none).

An answer larger than the caller's size limits is a deterministic outcome
(``request_too_long``), never a retryable service error.

Neither coordinates nor routes are stored or logged here. Log lines carry
outcome and upstream codes only, and the upstream URL never leaves the server.

Valhalla 3.9.2 lowercases ``bicycle_type`` before matching ``road``,
``cross``, ``hybrid`` or ``mountain`` and silently treats any other value as
``hybrid`` (``ParseBicycleCostOptions`` in ``src/sif/bicyclecost.cc``). Every
maneuver reports the type actually applied as ``travel_type``.
"""

from __future__ import annotations

import json
import logging
import math
import os
import re
import time
from dataclasses import dataclass
from typing import Any, Callable, Mapping, Sequence
from urllib.parse import urlsplit

from .instruction_names import InstructionNames
from .route_elevation_providers import ElevationProviderError, ElevationTransport
from .topography_notices import routing_graph_elevation_credits

PROVIDER_ID = "bicino.valhalla"
ATTRIBUTION = "© OpenStreetMap contributors"
# The source IDs of the terrain models the served graph was graded with, comma
# separated, from its elevation manifest. Unset or empty for a graph built
# without elevation. Set beside the graph in each deployment lock.
ELEVATION_SOURCES_VARIABLE = "MAP_PLATFORM_BICYCLE_ROUTING_ELEVATION_SOURCES"
MINIMUM_SEPARATION_METERS = 10.0
MAXIMUM_UPSTREAM_BYTES = 2 * 1024 * 1024
MAXIMUM_SHAPE_POINTS = 20_000
MAXIMUM_MANEUVERS = 1_000
NO_ROUTE_ERROR_CODES = frozenset({170, 171, 442, 443})
# Valhalla 3.9.2 maneuver types (DirectionsLeg.Maneuver.Type): kFerryEnter,
# whose maneuver is the crossing itself, and kElevatorEnter, kStepsEnter and
# kEscalatorEnter, where a bike is carried and not pushed. Valhalla also
# marks a maneuver on a ferry with "ferry": true; a route that starts on the
# water has no kFerryEnter, only that mark. On 240 survey routes of the
# planet graph of 2026-12-01 the mark covered every ferry edge and no other
# edge. kStepsEnter covered 29 of 32 stairs edges: three flights of 1-7 m
# sat inside another maneuver, which no maneuver field shows.
FERRY_MANEUVER_TYPE = 28
CARRY_MANEUVER_TYPES = frozenset({39, 40, 41})
# kRoundaboutEnter and kRoundaboutExit. Valhalla's sentence for entering a
# roundabout names the street of the exit maneuver after it, and states the
# exit's number only from 1 to 10 (kRoundaboutExitCountLowerBound and
# kRoundaboutExitCountUpperBound in src/odin/narrativebuilder.cc).
ROUNDABOUT_ENTER_MANEUVER_TYPE = 26
ROUNDABOUT_EXIT_MANEUVER_TYPE = 27
MAXIMUM_ROUNDABOUT_EXIT = 10
# The longest "street" a maneuver carries, in characters. A longer one is left
# out, and the app reads the street out of the instruction instead.
MAXIMUM_STREET_LENGTH = 256
TOO_LONG_ERROR_CODES = frozenset({154})
_UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
_LOCALE = re.compile(r"[A-Za-z]{2,3}(?:[-_][A-Za-z0-9]{2,8}){0,3}")

RequestErrorFactory = Callable[[str], Exception]


@dataclass(frozen=True)
class RouteSizeLimits:
    """Largest Valhalla answer a caller accepts."""

    upstream_bytes: int = MAXIMUM_UPSTREAM_BYTES
    shape_points: int = MAXIMUM_SHAPE_POINTS
    maneuvers: int = MAXIMUM_MANEUVERS


DEFAULT_SIZE_LIMITS = RouteSizeLimits()


class RouteTooLargeError(ValueError):
    """The route exceeds the caller's size limits; asking again cannot help."""


class LongPushError(ValueError):
    """An otherwise usable route walks further in one stretch than the caller accepts.

    ``around`` holds one ``(latitude, longitude)`` on each such stretch, its
    midpoint: asking again with those points excluded gives the route that
    rides around them, if there is one. ``seconds`` is how long Valhalla says
    the refused route takes, walks included, and ``ends`` holds its first
    and last ``(latitudeE6, longitudeE6)``. ``route`` is the converted route
    when it may be served should nothing ride around those stretches (each is
    within the caller's limit for such a walk and has no stairs, lift or
    escalator), and None otherwise.
    """

    def __init__(
        self,
        around: tuple[tuple[float, float], ...],
        seconds: float,
        ends: tuple[tuple[int, int], tuple[int, int]],
        route: dict[str, Any] | None = None,
    ):
        super().__init__("non-bicycle-maneuver")
        self.around = around
        self.seconds = seconds
        self.ends = ends
        self.route = route


@dataclass(frozen=True)
class MapPoint:
    latitude_e6: int
    longitude_e6: int

    @property
    def latitude(self) -> float:
        return self.latitude_e6 / 1_000_000

    @property
    def longitude(self) -> float:
        return self.longitude_e6 / 1_000_000


def parse_point(
    value: Any,
    allowed: frozenset[str],
    name: str,
    error: RequestErrorFactory,
) -> tuple[MapPoint, Mapping[str, Any]]:
    if not isinstance(value, dict) or set(value) - allowed:
        raise error(f"{name} has invalid fields")
    latitude = value.get("latitudeE6")
    longitude = value.get("longitudeE6")
    if (
        type(latitude) is not int or type(longitude) is not int
        or not -90_000_000 <= latitude <= 90_000_000
        or not -180_000_000 <= longitude <= 180_000_000
    ):
        raise error(f"{name} must hold integer microdegrees")
    return MapPoint(latitude, longitude), value


def parse_request_id(payload: Mapping[str, Any], error: RequestErrorFactory) -> str:
    request_id = payload.get("requestId")
    if not isinstance(request_id, str) or _UUID.fullmatch(request_id) is None:
        raise error("requestId must be a lowercase UUID")
    return request_id


def parse_locale(payload: Mapping[str, Any], error: RequestErrorFactory) -> str:
    locale = payload.get("locale", "en-US")
    if not isinstance(locale, str) or len(locale) > 35 or _LOCALE.fullmatch(locale) is None:
        raise error("locale must be a BCP 47 language tag")
    return locale.replace("_", "-")


def haversine_meters(a: MapPoint, b: MapPoint) -> float:
    radius = 6_371_008.8
    lat1, lat2 = math.radians(a.latitude), math.radians(b.latitude)
    d_lat = lat2 - lat1
    d_lon = math.radians(b.longitude - a.longitude)
    h = math.sin(d_lat / 2) ** 2 + math.cos(lat1) * math.cos(lat2) * math.sin(d_lon / 2) ** 2
    return 2 * radius * math.asin(min(1.0, math.sqrt(h)))


def decode_polyline6(encoded: str, maximum_points: int = MAXIMUM_SHAPE_POINTS) -> list[tuple[int, int]]:
    """Decodes a Valhalla precision-6 polyline into (latE6, lonE6) pairs."""

    points: list[tuple[int, int]] = []
    index = latitude = longitude = 0
    length = len(encoded)
    while index < length:
        deltas = []
        for _ in range(2):
            shift = result = 0
            while True:
                if index >= length:
                    raise ValueError("truncated polyline")
                byte = ord(encoded[index]) - 63
                index += 1
                if byte < 0 or byte > 63:
                    raise ValueError("invalid polyline byte")
                result |= (byte & 0x1F) << shift
                shift += 5
                if byte < 0x20:
                    break
                if shift > 35:
                    raise ValueError("polyline value overflow")
            deltas.append(~(result >> 1) if result & 1 else result >> 1)
        latitude += deltas[0]
        longitude += deltas[1]
        if not -90_000_000 <= latitude <= 90_000_000 or not -180_000_000 <= longitude <= 180_000_000:
            raise ValueError("polyline coordinate out of range")
        points.append((latitude, longitude))
        if len(points) > maximum_points:
            raise RouteTooLargeError("too-many-points")
    return points


def upstream_route_url(raw: str) -> str:
    parts = urlsplit(raw.strip())
    if (
        parts.scheme not in {"http", "https"} or not parts.hostname or parts.username
        or parts.password or parts.query or parts.fragment or parts.path not in {"", "/"}
    ):
        raise ValueError(
            "MAP_PLATFORM_BICYCLE_ROUTING_UPSTREAM_URL must be an internal http(s) origin without a path"
        )
    return f"{parts.scheme}://{parts.netloc}/route"


def elevation_credits_from_environment() -> tuple[str, ...]:
    """Credits for the elevation data the served graph's grades come from.

    The OpenStreetMap ``ATTRIBUTION`` stays as it is: installed apps accept a
    route only with exactly that provider attribution, so these credits travel
    beside it as ``elevationAttribution``.
    """
    raw = os.environ.get(ELEVATION_SOURCES_VARIABLE, "").strip()
    if not raw:
        return ()
    source_ids = [part.strip() for part in raw.split(",")]
    if any(not source_id for source_id in source_ids):
        raise ValueError(f"{ELEVATION_SOURCES_VARIABLE} must list source IDs separated by commas")
    try:
        return routing_graph_elevation_credits(source_ids)
    except ValueError as exc:
        raise ValueError(f"{ELEVATION_SOURCES_VARIABLE}: {exc}") from None


def environment_integer(name: str, default: int, minimum: int, maximum: int) -> int:
    raw = os.environ.get(name)
    if raw is None or raw.strip() == "":
        return default
    value = int(raw)
    if not minimum <= value <= maximum:
        raise ValueError(f"{name} must be between {minimum} and {maximum}")
    return value


def environment_enabled(name: str) -> bool:
    value = os.environ.get(name, "1").strip().lower()
    if value in {"0", "false", "no"}:
        return False
    if value in {"1", "true", "yes", ""}:
        return True
    raise ValueError(f"{name} must be true or false")


def bicycle_route_body(
    origin: Mapping[str, Any],
    destination: MapPoint,
    costing_options: Mapping[str, Any],
    locale: str,
    alternates: int = 0,
    height_profile: bool = False,
    exclude: Sequence[tuple[float, float]] = (),
) -> bytes:
    """The Valhalla ``/route`` body for one two-point bicycle request.

    ``origin`` is a Valhalla location (``lat``/``lon`` plus optional heading).
    ``alternates`` asks for up to that many alternative routes as well.
    ``height_profile`` asks for the graph's stored heights along each route,
    every ``HEIGHT_PROFILE_INTERVAL_METERS``, for ``profile_climb``.
    ``exclude`` holds ``(latitude, longitude)`` points; Valhalla leaves the
    way nearest to each out of the route.
    """

    body = {
        "locations": [
            dict(origin),
            {"lat": destination.latitude, "lon": destination.longitude, "type": "break"},
        ],
        "costing": "bicycle",
        "costing_options": {"bicycle": dict(costing_options)},
        "units": "kilometers",
        "language": locale,
        "directions_type": "instructions",
    }
    if alternates > 0:
        body["alternates"] = alternates
    if height_profile:
        body["elevation_interval"] = HEIGHT_PROFILE_INTERVAL_METERS
    if exclude:
        body["exclude_locations"] = [{"lat": latitude, "lon": longitude} for latitude, longitude in exclude]
    return json.dumps(body, separators=(",", ":")).encode()


def break_location(point: MapPoint) -> dict[str, Any]:
    return {"lat": point.latitude, "lon": point.longitude, "type": "break"}


class ValhallaUnavailableError(RuntimeError):
    """The internal routing service is unreachable or misbehaving."""

    def __init__(self, reason: str):
        super().__init__(reason)
        self.reason = reason


@dataclass(frozen=True)
class ValhallaOutcome:
    """Either ``route`` (ready) or ``reason`` (an unavailable outcome).

    ``alternatives`` holds the usable alternative routes Valhalla also
    returned. ``shapes`` holds the encoded shapes of ``route`` and then of
    each alternative, in the same order, for a surface lookup. ``climbs``
    holds, in that order too, each route's ``(ascent, descent)`` in metres,
    or None where the answer carried no usable height profile.
    ``response_too_large`` marks a ``request_too_long`` caused only by the
    answer's size, which asking for fewer alternatives or no height profile
    may avoid. A ``no_bicycle_route`` answer refused only for walking too
    far has ``long_pushes``, a point on each such walk, ``long_push_seconds``,
    how long that route takes, and ``long_push_ends``, where it starts and
    ends (see ``LongPushError``). Its ``walked`` is the ready outcome of that
    same answer, for a caller that finds nothing rides around those walks, or
    None when the route may not be served with them.
    """

    route: dict[str, Any] | None
    reason: str | None
    alternatives: tuple[dict[str, Any], ...] = ()
    shapes: tuple[str, ...] = ()
    response_too_large: bool = False
    climbs: tuple[tuple[float, float] | None, ...] = ()
    long_pushes: tuple[tuple[float, float], ...] = ()
    long_push_seconds: float = 0.0
    long_push_ends: tuple[tuple[int, int], tuple[int, int]] | None = None
    walked: ValhallaOutcome | None = None


# A route's climb is read from the heights the graph itself stores, which
# Valhalla returns along a route when ``elevation_interval`` is set on the
# ``/route`` request. No elevation tiles are needed on the server, and the
# request finds the same route. Measured on the planet graph of 2026-12-01
# (2026-12-02; Lisbon, San Francisco, Dubai, Amsterdam, Munich-Salzburg and
# Dubai-Ras Al Khaimah, Road and Everyday, with alternatives): all 30 routes
# kept their shape, each route and each alternative carried its own profile
# of one height per 10 m (at most one sample more than length / 10 m + 1),
# answers took as long as without it, and the profile added 0.5-0.6 KiB of
# JSON per route kilometre.
HEIGHT_PROFILE_INTERVAL_METERS = 10
# A rise counts once it is this far above the lowest point since the last
# counted rise, and a drop once it is this far below the highest point since
# the last counted drop. This is the climb of "Everyday's hill setting" in
# docs/bicycle-routes.md; it keeps the ripple of a flat road out of the sum.
CLIMB_THRESHOLD_METERS = 3.0
# Heights outside this range are not ground a bicycle rides on; a profile
# holding one (a no-data value, for example) gives no climb.
MINIMUM_PROFILE_HEIGHT_METERS = -500.0
MAXIMUM_PROFILE_HEIGHT_METERS = 9000.0
# The profile has to span the route. It may differ from the route length by
# this much, or by 1 % if that is more.
PROFILE_LENGTH_TOLERANCE_METERS = 30.0
PROFILE_LENGTH_TOLERANCE_FRACTION = 0.01

# Valhalla edge surfaces (``baldr::Surface``) by rider-facing group.
SURFACE_GROUPS = {
    "paved_smooth": "pavedMeters",
    "paved": "pavedMeters",
    "paved_rough": "pavedMeters",
    "compacted": "gravelMeters",
    "gravel": "gravelMeters",
    "dirt": "unpavedMeters",
    "path": "unpavedMeters",
    "impassable": "unpavedMeters",
}
# trace_attributes with shape_match edge_walk answers 400 / 443 ("edge_walk
# algorithm failed to find exact route match") on some of Valhalla's own
# route shapes. On the 2026-11-24 planet graph that was 13 of 206 routes
# (24 legs x 4 profiles, with alternatives), and walk_or_snap matched all 13.
EDGE_WALK_NO_MATCH_ERROR_CODE = 443
# A surface lookup with less time than this left is not started.
MINIMUM_SURFACE_TIMEOUT_SECONDS = 1.0
# A walk_or_snap match counts only if its edges add up to the route length
# within max(30 m, 0.1 %). Measured on the dev planet graph (2026-11-25):
# - the 206 routes above (3-48 km): exact edge_walk edges fall at most 13 m
#   short of the route length, map_snap answers at most 17 m (0.5 % of a
#   3 km leg), including all 13 walk_or_snap fallbacks (5-15 m short);
# - 16 routes of 127-213 km: edge_walk 17-37 m short, map_snap 27-46 m
#   (at most 0.033 %), including walk_or_snap after a 443 on Berlin-Leipzig
#   (182 km, 33-34 m short, 1.2-1.4 s);
# - where map_snap's edges differ from edge_walk's, it cuts a junction
#   corner over 4-54 m of other ways or drops a final 13 m edge; once
#   (Dubai-Abu Dhabi, 199 km) it dropped 13.6 km.
# The 30 m floor is twice the worst short-leg shortfall, and 0.1 % is three
# times the worst long-leg one. A match that skips part of the shape, ends
# early, or leaves the route along other ways and comes back differs by more
# and is refused. A parallel way of the same length cannot be told apart by
# length alone; such a stretch has been at most tens of metres in the samples.
MATCHED_LENGTH_TOLERANCE_METERS = 30.0
MATCHED_LENGTH_TOLERANCE_FRACTION = 0.001


class ValhallaBicycleRouter:
    """Posts one bicycle request to the internal Valhalla ``/route`` URL."""

    def __init__(
        self,
        route_url: str,
        *,
        transport: ElevationTransport,
        timeout_seconds: float,
        logger: logging.Logger,
        log_label: str,
        size_limits: RouteSizeLimits = DEFAULT_SIZE_LIMITS,
        maximum_push_meters: float = 0.0,
        maximum_unavoidable_push_meters: float = 0.0,
    ):
        self._route_url = route_url
        self._trace_url = route_url[: -len("/route")] + "/trace_attributes"
        self._limits = size_limits
        self._maximum_push_meters = maximum_push_meters
        self._maximum_unavoidable_push_meters = maximum_unavoidable_push_meters
        self._transport = transport
        self._timeout_seconds = timeout_seconds
        self._logger = logger
        self._label = log_label

    @property
    def timeout_seconds(self) -> float:
        return self._timeout_seconds

    def route(
        self, body: bytes, timeout_seconds: float | None = None, *, reader_language: str | None = None,
    ) -> ValhallaOutcome:
        """The outcome of one request. ``reader_language`` is the rider's
        language: each instruction keeps the street names written in its
        script (see ``instruction_names``)."""

        try:
            response = self._transport.request(
                method="POST",
                url=self._route_url,
                headers={"Content-Type": "application/json", "Accept": "application/json"},
                body=body,
                timeout_seconds=self._timeout_seconds if timeout_seconds is None else timeout_seconds,
                maximum_body_bytes=self._limits.upstream_bytes,
            )
        except ElevationProviderError as exc:
            self._logger.info("%s upstream failed code=%s", self._label, exc.code)
            raise ValhallaUnavailableError("routing-unavailable") from None
        if response.status_code == 200 and len(response.body) > self._limits.upstream_bytes:
            self._logger.info("%s outcome=request_too_long reason=response-too-large", self._label)
            return ValhallaOutcome(None, "request_too_long", response_too_large=True)
        try:
            decoded = json.loads(response.body)
        except (ValueError, UnicodeDecodeError):
            decoded = None
        if response.status_code == 400 and isinstance(decoded, dict):
            code = decoded.get("error_code")
            if code in NO_ROUTE_ERROR_CODES:
                self._logger.info("%s outcome=no_bicycle_route upstream_code=%s", self._label, code)
                return ValhallaOutcome(None, "no_bicycle_route")
            if code in TOO_LONG_ERROR_CODES:
                self._logger.info("%s outcome=request_too_long upstream_code=%s", self._label, code)
                return ValhallaOutcome(None, "request_too_long")
            self._logger.info("%s upstream rejected code=%s", self._label, code)
            raise ValhallaUnavailableError("routing-rejected")
        if response.status_code != 200 or not isinstance(decoded, dict):
            self._logger.info("%s upstream status=%s", self._label, response.status_code)
            raise ValhallaUnavailableError("routing-unavailable")
        try:
            route = self._route_from_trip(decoded.get("trip"), reader_language)
        except RouteTooLargeError as exc:
            self._logger.info("%s outcome=request_too_long reason=%s", self._label, exc)
            return ValhallaOutcome(None, "request_too_long")
        except LongPushError as exc:
            self._logger.info(
                "%s upstream answer rejected reason=%s long_pushes=%d servable=%d",
                self._label, exc, len(exc.around), exc.route is not None,
            )
            return ValhallaOutcome(
                None,
                "no_bicycle_route",
                long_pushes=exc.around,
                long_push_seconds=exc.seconds,
                long_push_ends=exc.ends,
                walked=None if exc.route is None else self._ready(
                    decoded, exc.route, reader_language, frozenset(exc.around),
                ),
            )
        except ValueError as exc:
            self._logger.info("%s upstream answer rejected reason=%s", self._label, exc)
            if str(exc) == "non-bicycle-maneuver":
                return ValhallaOutcome(None, "no_bicycle_route")
            raise ValhallaUnavailableError("routing-invalid-response") from None
        return self._ready(decoded, route, reader_language)

    def _route_from_trip(self, trip: Any, reader_language: str | None) -> dict[str, Any]:
        return route_from_trip(
            trip, self._limits, self._maximum_push_meters, self._maximum_unavoidable_push_meters,
            reader_language=reader_language,
        )

    def _ready(
        self,
        decoded: Mapping[str, Any],
        route: dict[str, Any],
        reader_language: str | None,
        shared_walks: frozenset[tuple[float, float]] = frozenset(),
    ) -> ValhallaOutcome:
        """The ready outcome of an answer whose main route converted to ``route``.

        An alternative has to pass the same checks as a main route.
        ``shared_walks`` holds the midpoints of the too-long walks that
        ``route`` is served with: an alternative may have those walks too,
        and no other walk over the limit.
        """

        alternatives: list[dict[str, Any]] = []
        shapes = [_trip_shape(decoded.get("trip"))]
        climbs = [self._trip_climb(decoded.get("trip"), route)]
        raw_alternates = decoded.get("alternates")
        for raw in raw_alternates if isinstance(raw_alternates, list) else []:
            trip = raw.get("trip") if isinstance(raw, dict) else None
            try:
                alternative = self._route_from_trip(trip, reader_language)
            except LongPushError as exc:
                if exc.route is None or not set(exc.around) <= shared_walks:
                    self._logger.info("%s alternative skipped reason=%s", self._label, exc)
                    continue
                alternative = exc.route
            except ValueError as exc:
                # An unusable alternative never costs the rider the main route.
                self._logger.info("%s alternative skipped reason=%s", self._label, exc)
                continue
            alternatives.append(alternative)
            shapes.append(_trip_shape(trip))
            climbs.append(self._trip_climb(trip, alternative))
        return ValhallaOutcome(route, None, tuple(alternatives), tuple(shapes), climbs=tuple(climbs))

    def _trip_climb(self, trip: Any, route: Mapping[str, Any]) -> tuple[float, float] | None:
        """``(ascent, descent)`` of a trip that ``route_from_trip`` made ``route`` from, or None.

        None when the answer has no height profile (it was not asked for, or
        the graph stores no heights) and when the profile is unusable. The
        route is served either way.
        """

        leg = trip["legs"][0]
        if "elevation" not in leg:
            return None
        try:
            return profile_climb(leg["elevation"], leg.get("elevation_interval"), route["distanceMeters"])
        except ValueError as exc:
            self._logger.info("%s climb unavailable reason=%s", self._label, exc)
            return None

    def surface_breakdown(
        self,
        shape: str,
        route_length_meters: float,
        timeout_seconds: float | None = None,
    ) -> dict[str, float] | None:
        """Metres per surface group along one route's exact edges, or None.

        The lookup walks the route's own shape along the graph (``edge_walk``).
        When Valhalla cannot walk it (HTTP 400, error 443), the lookup is
        asked once more with ``walk_or_snap``, within what is left of
        ``timeout_seconds``. That map-matched answer counts only when its
        edges add up to ``route_length_meters`` within
        ``matched_length_tolerance_meters``, so a match that strays onto other
        ways or skips part of the shape never becomes a breakdown.

        An answer without usable edges, a fallback that fails or strays, and a
        443 with too little time left for the fallback return None. A
        transport failure or any other error status raises
        ``ValhallaUnavailableError``, so the caller can stop asking for the
        other routes' surfaces. Either way the route is still served, without
        a breakdown.
        """

        timeout = self._timeout_seconds if timeout_seconds is None else timeout_seconds
        started = time.monotonic()
        status, decoded = self._trace_attributes(shape, "edge_walk", timeout)
        if status == 400 and _error_code(decoded) == EDGE_WALK_NO_MATCH_ERROR_CODE:
            remaining = timeout - (time.monotonic() - started)
            if remaining < MINIMUM_SURFACE_TIMEOUT_SECONDS:
                self._logger.info("%s surfaces unavailable reason=edge-walk-no-match-budget", self._label)
                return None
            self._logger.info("%s surfaces edge_walk no match; retrying walk_or_snap", self._label)
            status, decoded = self._trace_attributes(shape, "walk_or_snap", remaining)
            if status == 400:
                # The shape cannot be matched, for example 154 on a route
                # longer than Valhalla's 200 km trace limit (edge_walk has no
                # such limit). The other routes still can be.
                self._logger.info(
                    "%s surfaces unavailable reason=walk-or-snap-rejected upstream_code=%s",
                    self._label, _error_code(decoded),
                )
                return None
            snapped = True
        else:
            snapped = False
        if status != 200:
            self._logger.info("%s surfaces unavailable status=%s", self._label, status)
            raise ValhallaUnavailableError("surfaces-unavailable")
        measured = _surface_totals(decoded)
        if measured is None:
            self._logger.info("%s surfaces unavailable reason=no-edges", self._label)
            return None
        totals, ferry_meters = measured
        if snapped:
            matched = sum(totals.values()) + ferry_meters
            if abs(matched - route_length_meters) > matched_length_tolerance_meters(route_length_meters):
                self._logger.info("%s surfaces unavailable reason=walk-or-snap-length-mismatch", self._label)
                return None
            self._logger.info("%s surfaces matched with walk_or_snap", self._label)
        if not any(totals.values()):
            # Nothing but a crossing: there is no surface to report, and
            # groups of zero would leave a client nothing to take shares of.
            self._logger.info("%s surfaces unavailable reason=ferry-only", self._label)
            return None
        return totals

    def _trace_attributes(self, shape: str, shape_match: str, timeout_seconds: float) -> tuple[int, Any]:
        """Status and decoded JSON (or None) of one ``trace_attributes`` call."""

        body = json.dumps({
            "encoded_polyline": shape,
            "shape_match": shape_match,
            "costing": "bicycle",
            "filters": {"attributes": ["edge.surface", "edge.length", "edge.use"], "action": "include"},
        }, separators=(",", ":")).encode()
        try:
            response = self._transport.request(
                method="POST",
                url=self._trace_url,
                headers={"Content-Type": "application/json", "Accept": "application/json"},
                body=body,
                timeout_seconds=timeout_seconds,
                maximum_body_bytes=self._limits.upstream_bytes,
            )
        except ElevationProviderError as exc:
            self._logger.info("%s surfaces failed code=%s", self._label, exc.code)
            raise ValhallaUnavailableError("surfaces-unavailable") from None
        try:
            decoded = json.loads(response.body)
        except (ValueError, UnicodeDecodeError):
            decoded = None
        return response.status_code, decoded


def profile_climb(heights: Any, interval_meters: Any, route_length_meters: float) -> tuple[float, float]:
    """Ascent and descent in metres along one route's height profile.

    ``heights`` are the stored heights Valhalla returned along the route, one
    every ``interval_meters``. A rise is added once a height is
    ``CLIMB_THRESHOLD_METERS`` above the lowest point since the last counted
    rise, measured from that lowest point, and counting goes on from the
    height that was reached. Descent is counted the same way downwards.

    Raises ``ValueError`` when the profile cannot stand for the route: it is
    not a list of at least two heights, a height is not a finite number
    within ``MINIMUM_PROFILE_HEIGHT_METERS``..``MAXIMUM_PROFILE_HEIGHT_METERS``,
    or it does not span the route length within
    ``PROFILE_LENGTH_TOLERANCE_METERS`` or ``PROFILE_LENGTH_TOLERANCE_FRACTION``.
    """

    if not isinstance(heights, list) or len(heights) < 2:
        raise ValueError("invalid-profile")
    interval = _number(interval_meters, "profile-interval")
    if interval <= 0:
        raise ValueError("invalid-profile-interval")
    tolerance = max(PROFILE_LENGTH_TOLERANCE_METERS, PROFILE_LENGTH_TOLERANCE_FRACTION * route_length_meters)
    # The last sample closes the route, so the final step may be shorter than
    # the interval.
    shortest = (len(heights) - 2) * interval - tolerance
    longest = (len(heights) - 1) * interval + tolerance
    if not shortest <= route_length_meters <= longest:
        raise ValueError("profile-length-mismatch")
    ascent = descent = 0.0
    low = high = None
    for raw in heights:
        height = _number(raw, "profile-height")
        if not MINIMUM_PROFILE_HEIGHT_METERS <= height <= MAXIMUM_PROFILE_HEIGHT_METERS:
            raise ValueError("invalid-profile-height")
        if low is None or height < low:
            low = height
        elif height - low >= CLIMB_THRESHOLD_METERS:
            ascent += height - low
            low = height
        if high is None or height > high:
            high = height
        elif high - height >= CLIMB_THRESHOLD_METERS:
            descent += high - height
            high = height
    return round(ascent, 1), round(descent, 1)


def matched_length_tolerance_meters(route_length_meters: float) -> float:
    """How far a ``walk_or_snap`` match's edge length may stray from the route's.

    The comment above ``MATCHED_LENGTH_TOLERANCE_METERS`` gives the measurements.
    """

    return max(MATCHED_LENGTH_TOLERANCE_METERS, MATCHED_LENGTH_TOLERANCE_FRACTION * route_length_meters)


def _error_code(decoded: Any) -> Any:
    return decoded.get("error_code") if isinstance(decoded, dict) else None


def _surface_totals(decoded: Any) -> tuple[dict[str, float], float] | None:
    """Metres per surface group, and metres on ferries, from a ``trace_attributes`` answer, or None.

    A ferry crossing is no surface a rider meets (Valhalla stores it as
    paved), so its metres are kept out of the groups and returned apart.
    """

    edges = decoded.get("edges") if isinstance(decoded, dict) else None
    if not isinstance(edges, list) or not edges:
        return None
    totals = {"pavedMeters": 0.0, "gravelMeters": 0.0, "unpavedMeters": 0.0, "unknownMeters": 0.0}
    ferry_meters = 0.0
    for edge in edges:
        if not isinstance(edge, dict):
            return None
        try:
            length = _number(edge.get("length", 0), "length")
        except ValueError:
            return None
        if edge.get("use") == "ferry":
            ferry_meters += max(length, 0) * 1000
            continue
        group = SURFACE_GROUPS.get(edge.get("surface"), "unknownMeters")
        totals[group] += max(length, 0) * 1000
    return {key: round(value, 1) for key, value in totals.items()}, ferry_meters


def _number(value: Any, name: str) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        raise ValueError(f"invalid-{name}")
    return float(value)


def _trip_shape(trip: Any) -> str:
    """The encoded shape of a trip ``route_from_trip`` already accepted."""

    return trip["legs"][0]["shape"]


def _stretch_midpoint(points: Sequence[tuple[int, int]], begin: int, end: int) -> tuple[float, float]:
    """The ``(latitude, longitude)`` halfway along ``points[begin:end + 1]``."""

    def metres(a: tuple[int, int], b: tuple[int, int]) -> float:
        scale = math.cos(math.radians((a[0] + b[0]) / 2_000_000))
        return math.hypot(a[0] - b[0], (a[1] - b[1]) * scale) * 0.11132

    lengths = [metres(points[index], points[index + 1]) for index in range(begin, end)]
    half = sum(lengths) / 2
    walked = 0.0
    for offset, length in enumerate(lengths):
        if length > 0 and walked + length >= half:
            a, b = points[begin + offset], points[begin + offset + 1]
            share = (half - walked) / length
            return (
                round((a[0] + (b[0] - a[0]) * share) / 1_000_000, 6),
                round((a[1] + (b[1] - a[1]) * share) / 1_000_000, 6),
            )
        walked += length
    return (points[begin][0] / 1_000_000, points[begin][1] / 1_000_000)


def _onto_index(maneuvers: Sequence[Any], index: int, maneuver_type: int) -> int | None:
    """Which maneuver names the street maneuver ``index`` turns onto; None when none does.

    A maneuver names its own, except that entering a roundabout leads onto
    the street of the exit maneuver after it. Its own names are the
    roundabout's.
    """

    if maneuver_type != ROUNDABOUT_ENTER_MANEUVER_TYPE:
        return index
    following = maneuvers[index + 1] if index + 1 < len(maneuvers) else None
    if isinstance(following, dict) and type(following.get("type")) is int \
            and following["type"] == ROUNDABOUT_EXIT_MANEUVER_TYPE:
        return index + 1
    return None


@dataclass
class _Push:
    """One stretch on foot: its ``[begin, end]`` shape indexes, its length, and
    whether it has stairs, a lift or an escalator."""

    begin: int
    end: int
    meters: float = 0.0
    carries: bool = False


def route_from_trip(
    trip: Any,
    limits: RouteSizeLimits = DEFAULT_SIZE_LIMITS,
    maximum_push_meters: float = 0.0,
    maximum_unavoidable_push_meters: float = 0.0,
    *,
    reader_language: str | None = None,
) -> dict[str, Any]:
    """Convert a one-leg Valhalla trip into the app's route shape.

    Every maneuver must be ``bicycle``, except that a pedestrian maneuver of at
    most ``maximum_push_meters`` is accepted as a short push-the-bike stretch,
    and that a ferry Valhalla reports as pedestrian (one tagged
    ``bicycle=dismount``) is a ferry like any other, not a walk. A route
    still needs at least one bicycle maneuver. A route refused only for a
    longer walk raises ``LongPushError``, which says where to ask around it
    and carries the route itself when every such walk is at most
    ``maximum_unavoidable_push_meters`` and has no stairs, lift or escalator.

    A maneuver the rider does not ride carries ``mode``: ``"walk"`` for a
    pedestrian one and ``"ferry"`` for a crossing. A ridden maneuver has none.

    Where Valhalla prints a street's names in several scripts, an instruction
    keeps the ones ``reader_language`` is written in (see
    ``instruction_names``); without it, the ones of the trip's own language.

    A maneuver also carries ``street``, the street it turns onto with the
    same names its instruction prints, when Valhalla names one in at most
    ``MAXIMUM_STREET_LENGTH`` characters, and entering a roundabout carries
    ``exit``, Valhalla's ``roundabout_exit_count`` from 1 to
    ``MAXIMUM_ROUNDABOUT_EXIT``. Neither ever costs the rider the route.
    """
    if not isinstance(trip, dict) or trip.get("status") not in (0, None):
        raise ValueError("invalid-trip")
    legs = trip.get("legs")
    if not isinstance(legs, list) or len(legs) != 1 or not isinstance(legs[0], dict):
        raise ValueError("invalid-legs")
    leg = legs[0]
    shape = leg.get("shape")
    if not isinstance(shape, str) or not shape:
        raise ValueError("invalid-shape")
    points = decode_polyline6(shape, limits.shape_points)
    if len(points) < 2:
        raise ValueError("invalid-shape")
    raw_maneuvers = leg.get("maneuvers")
    if not isinstance(raw_maneuvers, list) or not raw_maneuvers:
        raise ValueError("invalid-maneuvers")
    if len(raw_maneuvers) > limits.maneuvers:
        raise RouteTooLargeError("too-many-maneuvers")
    maneuvers: list[dict[str, Any]] = []
    language = trip.get("language")
    names = InstructionNames(raw_maneuvers, reader_language, language if isinstance(language, str) else None)
    previous_end = 0
    cycles = False
    # Every stretch on foot, and the one under way.
    pushes: list[_Push] = []
    push: _Push | None = None
    for index, raw in enumerate(raw_maneuvers):
        if not isinstance(raw, dict):
            raise ValueError("invalid-maneuver")
        # Never present driving, transit or long walking directions as a bike
        # route. A short pedestrian stretch is pushing the bike; Valhalla
        # splits one stretch into a maneuver per turn, so back-to-back
        # pedestrian maneuvers count as one stretch. On a ferry tagged
        # bicycle=dismount the whole crossing comes back as pedestrian;
        # nobody walks it, so it ends a stretch as riding does.
        mode = raw.get("travel_mode")
        maneuver_type = raw.get("type")
        walked = 0.0
        on_ferry = raw.get("ferry") is True or maneuver_type == FERRY_MANEUVER_TYPE
        ferry = mode == "pedestrian" and maximum_push_meters > 0 and on_ferry
        if mode == "bicycle":
            cycles = True
            push = None
        elif ferry:
            push = None
        elif mode == "pedestrian" and maximum_push_meters > 0:
            walked = _number(raw.get("length", 0), "length") * 1000
        else:
            raise ValueError("non-bicycle-maneuver")
        begin = raw.get("begin_shape_index")
        end = raw.get("end_shape_index")
        instruction = raw.get("instruction")
        if (
            type(maneuver_type) is not int or type(begin) is not int or type(end) is not int
            or not 0 <= begin <= end < len(points) or begin != previous_end
            or not isinstance(instruction, str) or not instruction.strip() or len(instruction) > 512
        ):
            raise ValueError("invalid-maneuver")
        previous_end = end
        if mode == "pedestrian" and not ferry:
            if push is None:
                push = _Push(begin, end)
                pushes.append(push)
            push.end = end
            push.meters += walked
            push.carries = push.carries or maneuver_type in CARRY_MANEUVER_TYPES
        item: dict[str, Any] = {
            "type": maneuver_type,
            "instruction": names.instruction(index, instruction.strip()),
            "beginShapeIndex": begin,
            "endShapeIndex": end,
            "lengthMeters": round(_number(raw.get("length", 0), "length") * 1000, 1),
            "timeSeconds": round(_number(raw.get("time", 0), "time"), 1),
        }
        # How the rider covers this maneuver when it is not riding: on a
        # ferry (whatever mode Valhalla gives the crossing), or on foot.
        if on_ferry:
            item["mode"] = "ferry"
        elif mode == "pedestrian":
            item["mode"] = "walk"
        for source, target in (("bearing_before", "bearingBefore"), ("bearing_after", "bearingAfter")):
            value = raw.get(source)
            if type(value) is int and 0 <= value <= 360:
                item[target] = value
        # The turn as data, for an app that writes the sentence itself.
        onto = _onto_index(raw_maneuvers, index, maneuver_type)
        street = None if onto is None else names.street(onto)
        if street is not None and len(street) <= MAXIMUM_STREET_LENGTH:
            item["street"] = street
        exit_number = raw.get("roundabout_exit_count")
        if (
            maneuver_type == ROUNDABOUT_ENTER_MANEUVER_TYPE
            and type(exit_number) is int and 1 <= exit_number <= MAXIMUM_ROUNDABOUT_EXIT
        ):
            item["exit"] = exit_number
        maneuvers.append(item)
    if previous_end != len(points) - 1:
        raise ValueError("invalid-maneuver-coverage")
    if not cycles:
        raise ValueError("non-bicycle-maneuver")
    summary = trip.get("summary") if isinstance(trip.get("summary"), dict) else {}
    route = {
        "provider": {"id": PROVIDER_ID, "attribution": ATTRIBUTION},
        "travelMode": "bicycle",
        "distanceMeters": round(_number(summary.get("length", 0), "length") * 1000, 1),
        "durationSeconds": round(_number(summary.get("time", 0), "time"), 1),
        # [latitudeE6, longitudeE6], in travel order.
        "pointsE6": [[latitude, longitude] for latitude, longitude in points],
        "maneuvers": maneuvers,
    }
    long_pushes = [stretch for stretch in pushes if stretch.meters > maximum_push_meters]
    if long_pushes:
        servable = all(
            stretch.meters <= maximum_unavoidable_push_meters and not stretch.carries for stretch in long_pushes
        )
        raise LongPushError(
            tuple(_stretch_midpoint(points, stretch.begin, stretch.end) for stretch in long_pushes),
            _number(summary.get("time", 0), "time"),
            (points[0], points[-1]),
            route if servable else None,
        )
    return route
