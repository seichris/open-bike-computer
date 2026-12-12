# Bicycle routes with road, gravel and everyday profiles

Create a Route builds a multi-stop route one leg at a time. Drive and Walk legs
stay on Apple Maps. For bicycle legs the rider picks one of three Valhalla
bicycle profiles (**Road**, **Gravel**, **Everyday**), and each leg is one
request to `POST /v1/bicycle-routes` carrying exactly two coordinates: the
leg's origin and destination. The backend forwards them to Bicino's own
internal Valhalla 3.9.2 service, the one that serves
[saved-route detours](saved-route-detours.md), with the `bicycle` costing and
the profile's options.

Since 2026-11-24 the production graph covers the whole planet (see the
[routing README](../map-platform/routing/README.md)). Since 2026-11-28 both
development and production serve a planet graded with elevation (see
`use_hills` below), and answers credit its elevation sources.
An `unavailable` / `no_bicycle_route` answer still happens where
OpenStreetMap has no way a bicycle may use between the two points, and the
app decides what to fall back to.

## Endpoint

`POST /v1/bicycle-routes?clientInstallationId=…` with `X-Installation-Token`.
The request needs an App Attest–enrolled installation
(`installation_attestation_required` otherwise). The body is limited to
16 KiB, and every response carries `Cache-Control: private, no-store`.

```json
{
  "schema": "bicino-bicycle-route-request-v1",
  "requestId": "<lowercase uuid>",
  "origin": {"latitudeE6": 25206600, "longitudeE6": 55269200},
  "destination": {"latitudeE6": 25225800, "longitudeE6": 55263100},
  "profile": "road",
  "locale": "en-AE",
  "alternatives": 2,
  "surfaces": true
}
```

- `profile` is `road`, `gravel`, `everyday` or `mountain`, matched exactly.
- `alternatives` (optional, integer 0–2, default 0) asks Valhalla for up to
  that many alternative routes as well (`alternates`).
- `surfaces` (optional, boolean, default false) adds a surface breakdown to
  each route. It is read from Valhalla `trace_attributes` with
  `shape_match: edge_walk` over the route's own shape, so it costs one extra
  upstream call per route but no new search. When `edge_walk` cannot follow
  the shape (HTTP 400, error 443), the lookup is asked once more with
  `shape_match: walk_or_snap` within the same time budget. That answer is used
  only if its edges add up to the route length within 30 m or 0.1 %,
  whichever is larger; otherwise the route is served without `surfaces`.
- `locale` is a BCP 47 tag; `en_AE` is normalised to `en-AE`. It is optional
  and defaults to `en-US`.
- Unknown fields are rejected.
- The straight-line separation must be at least 10 m and at most
  `MAP_PLATFORM_BICYCLE_ROUTE_MAX_SEPARATION_METERS` (default 150,000 m).

```json
{
  "schema": "bicino-bicycle-route-response-v1",
  "status": "ready",
  "route": {
    "provider": {"id": "bicino.valhalla", "attribution": "© OpenStreetMap contributors"},
    "travelMode": "bicycle",
    "distanceMeters": 3198.0,
    "durationSeconds": 499.0,
    "pointsE6": [[25206617, 55269262], "…"],
    "maneuvers": [{"type": 2, "instruction": "Bike south on 91b شارع.", "beginShapeIndex": 0,
                   "endShapeIndex": 3, "lengthMeters": 13.0, "timeSeconds": 2.0, "bearingAfter": 180}, "…"],
    "profile": "road",
    "ascentMeters": 6.0,
    "descentMeters": 3.2,
    "surfaces": {"pavedMeters": 3051.0, "gravelMeters": 0.0, "unpavedMeters": 147.0, "unknownMeters": 0.0}
  },
  "alternatives": [{"…": "same shape as route"}],
  "reason": null
}
```

The route has the detour route's shape: `pointsE6` (`[latitudeE6,
longitudeE6]` in travel order) and `maneuvers` (Valhalla `type`,
`instruction`, contiguous `beginShapeIndex`/`endShapeIndex` that cover the
whole shape, length, time and optional bearings). It also carries `profile`,
which echoes the request.

A maneuver the rider does not ride also carries `mode`: `"walk"` for a
push-the-bike stretch and `"ferry"` for a crossing, whichever way Valhalla
reports the ferry. A ridden maneuver has no `mode`. Valhalla's instruction
says "Walk" only on a route's first maneuver and on the one off a ferry
("Continue on Ponte Vecchio." for 102 m on foot), so the app reads `mode` to
tell the rider and to draw those stretches.

An `instruction` names each street in the script of the request's `locale`
where the graph has such a name (see
[Street names in the rider's script](#street-names-in-the-riders-script)).

A maneuver also carries `street` and, on entering a roundabout, `exit`: the
turn as data for an app that writes the sentence itself (see
[The turn as data](#the-turn-as-data)).

- `alternatives` appears only when the request asked for them. It holds up to
  that many routes of the same shape, in Valhalla's order. An alternative that
  fails the checks (for example a walking push segment) is left out rather
  than failing the answer, so the list can be shorter or empty. If the
  alternatives make Valhalla's answer larger than the size limit, the route is
  asked for again without them and the list is empty.
- `ascentMeters` and `descentMeters` are the climb and the descent along the
  route, in metres. Each route and each alternative carries its own, always
  both or neither. They appear when the served graph is graded with
  elevation (the condition of `elevationAttribution` below) and the route's
  height profile could be read.
  - **Source:** the heights the graph itself stores. On a graded graph the
    service adds `elevation_interval: 10` to its `/route` request, and
    Valhalla returns one stored height every 10 m along the route and along
    each alternative. It is the same request, so there is no extra upstream
    call, and no elevation tiles are read. On 2026-12-02 the planet graph of
    2026-12-01 returned the same shapes with and without it on 30 routes of
    3–160 km, in the same time. The heights stay on the server.
  - **Rule:** the climb of [Everyday's hill setting](#everydays-hill-setting).
    A rise counts once a height is 3 m above the lowest point since the last
    counted rise; it is measured from that lowest point, and counting goes
    on from the height reached. Descent is counted the same way downwards.
    Ripple under 3 m adds nothing. Lisbon's Cais do Sodré to Graça leg has
    118 m of climb and 38 m of descent by this rule; every rise between
    neighbouring heights adds up to 125 m, and its ends are 79 m apart.
  - **Missing:** the heights never cost the rider the route. A route is
    served without the two fields when the graph is not graded, when
    Valhalla's answer holds no heights for it, and when the heights cannot
    stand for the route: a height that is not a number between −500 m and
    9,000 m, or a profile that does not span the route length within 30 m
    or 1%. If the heights make Valhalla's answer larger than the size limit
    even without alternatives, the route is asked for once more without
    them.
  - **Limits:** the figures are the graph's, with its errors.
    - Valhalla samples the terrain every 60 m along a way, and a bridge or
      a tunnel only at its two ends, with its slope held to 3%. A shorter
      rise can be missed, and a steep bridge ramp reads low.
    - Outside lidar areas mountain roads are stored too low at the top, as
      staircases and with flat stretches: Jebel Jais is 201 m low at the
      top (issue 997, [the known-climbs check](../map-platform/routing/known-climbs-20261202.md)).
      The steps add rises and falls the road does not have, so both figures
      read too high there. That check found the stored ascent a median 17%
      above the published gain on 15 such climbs, and 148% above it through
      Taroko Gorge. On 2026-12-02 the development service answered 871 m of
      climb and 241 m of descent for 14.0 km up Jebel Hafeet, a road
      published at 774 m of gain and 23 m of descent over its 11.4 km. In
      lidar areas that check found a median difference of 1.2% in
      foot-to-top climb.
    - The graph of 2026-12-01 holds 126 public-road ways with a false step
      at a pit or beside a crossing in the terrain model (see
      [the refresh history](../map-platform/routing/refresh-history.md#false-steps-at-crossings)).
      A route over one gains a rise and a drop it does not have.
    - A Walk plan and an Apple Maps fallback come from Apple and have no
      such figures.
- `surfaces` appears on each route only when requested and when the lookup
  succeeded. If the lookup fails, the route is served without it. The lookups
  of one request share a 5-second budget, and after the first failed lookup
  the remaining routes are served without surfaces instead of being looked up.
  - **Paved:** Valhalla `paved_smooth`, `paved` and `paved_rough`.
  - **Gravel:** `compacted` and `gravel`.
  - **Unpaved:** `dirt`, `path` and `impassable`.
  - **Unknown:** edges without a surface.
  - **Ferries:** a crossing is left out. Valhalla stores it as paved, and
    the 1.8 km to Cacilhas made a Lisbon leg read 97% paved. A route that
    is all crossing is served without `surfaces`.
  - The groups add up to the route length less its ferries, within rounding.
- `elevationAttribution` appears only when the served graph is graded with
  elevation, that is when `MAP_PLATFORM_BICYCLE_ROUTING_ELEVATION_SOURCES` is
  set. It is a list of credit lines, one list for the route and its
  alternatives, for the terrain models the graph's hill grades come from:
  `["U.S. Geological Survey 3D Elevation Program (3DEP), …", "…"]`. Detour
  answers carry the same field. The provider `attribution` stays exactly
  `© OpenStreetMap contributors`, because installed apps refuse a route whose
  provider differs, so the elevation credits travel beside it.

| Outcome | Meaning |
| --- | --- |
| `200` `ready` | `route` as above, `reason: null`. |
| `200` `unavailable`, `no_bicycle_route` | Valhalla 170/171/442/443 (no path, or a point outside the loaded graph), or Valhalla answered with a maneuver that is neither `bicycle` nor a pedestrian push stretch the service accepts (see below). |
| `200` `unavailable`, `request_too_long` | Valhalla 154 (beyond its bicycle distance limit), or the answer exceeds the size caps below. Asking again cannot help. |
| `200` `unavailable`, `service_disabled` | No upstream configured, or `MAP_PLATFORM_BICYCLE_ROUTE_ENABLED=0`. |
| `400` `bicycle_route_invalid_request` | Schema, field, profile, locale or separation error. |
| `401` | Missing or wrong credential, or `installation_attestation_required`. |
| `413` | Body over 16 KiB. |
| `429` | Per-IP or per-installation hourly/daily limit, with `Retry-After`. |
| `503` `bicycle_route_busy` | All route slots in use; `Retry-After: 5`. |
| `503` `bicycle_route_unavailable` | Valhalla unreachable, timed out or answered unexpectedly; `Retry-After: 30`. |

`GET /v1/capabilities` advertises the endpoint next to `bicycleDetour`:

```json
"bicycleRoute": {
  "available": true,
  "schema": "bicino-bicycle-route-request-v1",
  "provider": "bicino.valhalla",
  "attribution": "© OpenStreetMap contributors",
  "profiles": ["road", "gravel", "everyday", "mountain"],
  "maximumAlternatives": 2,
  "surfaces": true,
  "maximumSeparationMeters": 150000
}
```

On a graded graph, `bicycleRoute` and `bicycleDetour` also list the same
`elevationAttribution` lines as the answers. When the service is disabled,
`available` is `false`, `provider` and `attribution` are `null`, and there is
no `elevationAttribution`. `/healthz` reports
`bicycleRoute: {"enabled", "provider"}`.

## Profiles

| Profile | `bicycle_type` | `use_roads` | `use_hills` | `avoid_bad_surfaces` | `use_ferry` |
| --- | --- | ---: | ---: | ---: | ---: |
| `road` | `road` | 0.5 | 0.5 | 0.9 | 0 |
| `gravel` | `cross` | 0.2 | 0.5 | 0.0 | 0 |
| `everyday` | `hybrid` | 0.25 | 0.25 | 0.5 | 0 |
| `mountain` | `mountain` | 0.1 | 0.5 | 0.0 | 0 |

- **Road** favours smooth surfaces. `avoid_bad_surfaces` 0.9 weighs unpaved
  surfaces heavily without making them impassable; 1.0 would, and a leg that
  starts on a short unpaved stretch would then fail.
- **Gravel** uses Valhalla's cyclocross type. It tolerates unpaved surfaces
  and prefers quieter ways to roads.
- **Everyday** is a city or hybrid bike: low-stress streets, a mild dislike of
  hills, and moderate avoidance of rough surfaces.
- **Mountain** accepts any surface the graph allows bicycles on and prefers
  paths and tracks to roads.
- Ferries are never used. `use_hills` acts only on graphs graded with
  elevation. Development and production serve one now, and
  [Everyday's hill setting](#everydays-hill-setting) shows what Everyday's
  0.25 does on it. It took several attempts.
  A planet graph graded from the production-approved Copernicus DEM (GLO-30,
  with GLO-90 where GLO-30 has no cell) was built on 2026-11-24 and not
  shipped. The DEM is a surface model: it measures the tops of buildings and
  trees, so flat cities get steep grades that are not there, and the
  profiles that avoid hills ride around them. Everyday legs became up to 21%
  longer in Buenos Aires, New York, Amsterdam, Tokyo and Houston. City
  samples on 2026-11-25 kept flat-city routes unchanged when the same
  Copernicus tiles were first passed through a 200 m morphological opening,
  while hill avoidance still worked; the GEDTM30 bare-earth model did not
  fix Buenos Aires. The whole planet graded with that opening on 2026-11-25
  lengthened no flat-city route outside New York by more than 0.5%, but
  Midtown Manhattan's towers still read as steep streets and one New York
  leg became 5.9% longer, so it was not shipped either. On city samples a
  400 m opening kept that leg and every other flat route while hill
  avoidance still worked, at the cost of flattening short, steep hills such
  as Lisbon's. See [the refresh history](../map-platform/routing/refresh-history.md#elevation-sources-on-city-samples)
  before grading a graph again. A planet graded on 2026-11-27 with lidar
  terrain models in the United States (USGS 3DEP) and Canada (NRCan
  MRDEM-30) and the 400 m opening elsewhere met every target, and
  development and production served it from 2026-11-28 (see
  [the hybrid's gate](../map-platform/routing/refresh-history.md#planet-gate-for-the-hybrid-of-2026-11-27)).
  The graph that serves now was built on 2026-12-01 with three more terrain
  models, Sonny's tiles of Europe, LINZ's lidar of New Zealand and CEDD's
  lidar of Hong Kong (see the runbook's
  [current state](../map-platform/routing/refresh-runbook.md#current-state)).

The type also sets Valhalla's default speed on smooth flat roads (road
25 km/h, cross 20, hybrid 18, mountain 16), its per-surface speed factors, and the worst
surface each bike tolerates before `avoid_bad_surfaces` applies.

**How Valhalla parses the type.** Valhalla 3.9.2 lowercases `bicycle_type`
before comparing it with `road`, `cross` and `mountain`, and silently treats
any other value as `hybrid` (`ParseBicycleCostOptions` and the `BicycleCost`
constructor in `src/sif/bicyclecost.cc`; its default is `"hybrid"`). `Road` and
`road` are therefore the same, and the detour endpoint's `"hybrid"` was
already correct. A misspelling is never rejected, so the probe below checks
that each maneuver's `travel_type` matches the requested type.

### Evidence that the profiles differ

[`probe_profiles.py`](../map-platform/routing/probe_profiles.py) sends every
pair in [`profile-probes.json`](../map-platform/routing/profile-probes.json)
through the backend's own `BicycleRouteService` once per profile. It records
the app-facing result together with the raw `travel_type`, and fails in three
cases:
- a type was not applied;
- a pair marked ready is not ready for every profile;
- no pair gives different road and gravel geometry.

The run on 2026-11-24 used the following setup:
- the pinned image `ghcr.io/valhalla/valhalla-scripted@sha256:b523b803…`
  (`linux/arm64` from the same index), archive-only;
- the retained regional qualification archive
  (`db1433b4f93365b64413e8200efa3305716e0e232a88e1d5549294f8a5ed2615`,
  1,013,391,360 bytes, 3,675 tiles), which covers GCC States and
  Argentina/Uruguay.

| Pair | Road | Gravel | Everyday |
| --- | --- | --- | --- |
| Dubai (detour fixture pair) | 3.198 km, 8.3 min | 3.194 km, 10.3 min | 3.194 km, 11.3 min |
| Hatta | 9.364 km, 25.7 min | 8.333 km, 30.6 min | 9.075 km, 34.5 min |
| Al Awir, Dubai | 17.997 km, 45.1 min | 21.629 km, 81.1 min | 17.997 km, 62.0 min |
| Dubai → Ras Al Khaimah | 124.6 km, 5.15 h | 139.5 km, 7.54 h | 139.6 km, 8.21 h |
| Buenos Aires | 7.144 km, 19.2 min | 7.404 km, 24.4 min | 7.404 km, 26.9 min |

- Road and gravel geometry differ on every pair.
- Every maneuver reported `travel_type` `road`, `cross` or `hybrid` as
  requested.
- Each upstream answer took at most 0.2 s.

In a wider sweep of 73 routable random UAE pairs, road and gravel geometry
differed on 60, and durations differed on all.

Re-run it against any private Valhalla origin:

```sh
tools/dev-env --map-backend python map-platform/routing/probe_profiles.py \
  --origin http://127.0.0.1:8002
```

### Everyday's hill setting

Everyday's `use_hills` 0.25 was chosen while no graph had elevation. It was
reviewed on 2026-12-02 on the graded planet graph of 2026-12-01
(`060311aa…`, which development and production serve) and kept.

**What was run.** Development's Valhalla answered the backend's exact
Everyday `/route` body with only `use_hills` changed (0, 0.1, 0.2, 0.25, 0.3,
0.4, 0.5, 0.75 and 1), and the Road body as it is:

- 49 hand-picked legs: 30 in San Francisco, Lisbon, Wellington, Hong Kong
  Island, Pittsburgh, Seattle, Stuttgart and Zurich, which are graded from
  lidar; 10 in Medellín, Bogotá, Rio de Janeiro, São Paulo and Tokyo, graded
  from Copernicus opened at 400 m; and 9 flat controls in Amsterdam, Buenos
  Aires and Dubai;
- 595 random legs of 2–8 km: 40 in each of those 13 hilly cities and 25 in
  each flat one. Both ends are drawn uniformly in a box over the city, with
  a fixed seed, 1.5–5.5 km apart.

**What was measured.** Everything comes from the graph's own stored heights,
read every 10 m along the route with `elevation_interval` on the same
request (it changed the shape of none of the 637 hand-picked routes):

- **climb** is the ascent along that profile, counting a rise once it is 3 m
  above the lowest point since;
- **the steepest 100 m** is the largest rise over any 100 m of it;
- **metres at 10%+** are the 10 m steps whose surrounding 50 m rise at 10% or
  more.

Length × `weighted_grade` summed over the edges of `/trace_attributes` is not
a measure of climb: it gave about two thirds of the profile's. Edges of 60 m
and longer store a weighted grade 10–20% under their own profile's grade, in
steps of 1.67 points.

The 320 random legs in the eight lidar cities, against `use_hills` 1.0:

| `use_hills` | Length | Climb | Metres at 10%+ | Legs with 100 m at 10%+ | Legs on another route |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1.0 | 1,492.5 km | 26,761 m | 60,190 m | 185 | – |
| 0.75 | +1.3% | −3.1% | −24% | 158 | 99 |
| 0.5 | +2.0% | −4.5% | −31% | 141 | 143 |
| 0.4 | +2.3% | −5.0% | −32% | 139 | 155 |
| 0.3 | +2.5% | −5.7% | −33% | 136 | 164 |
| **0.25** | +2.6% | −6.3% | −34% | 132 | 168 |
| 0.2 | +2.8% | −6.2% | −35% | 129 | 170 |
| 0.1 | +3.1% | −6.6% | −37% | 125 | 176 |
| 0 | +3.6% | −7.3% | −42% | 121 | 184 |
| Road | +1.4% | −4.0% | −30% | 145 | 209 |

A change of route "pays" below when the route that avoids hills harder has
10 m less climb, a steepest 100 m at least 2 points gentler or 50 m fewer at
10%+, and is worse on none of the three by that much.

- **Most of the avoidance is done by 0.5.** Going from 1.0 to 0.5 removes
  18,650 of the 20,590 m at 10%+ that 0.25 removes. Below 0.5 each step buys
  a little for a little, and there is no knee near 0.25.
- **0.25 against 0.5, Road's value.** 50 of the 320 legs change. Together
  they are 9.5 km longer, climb 476 m less and have 1,940 m fewer at 10%+.
  That is 20 m of detour for each metre of climb saved, against 25 m between
  1.0 and 0.5. 24 changes pay, 21 change none of the three by that much, 4
  make one worse and 1 is 21% longer for nothing. 10 legs are more than 10%
  longer than at 0.5, and 9 of them pay.
- **0.25 against 0.** 44 legs change. Together they are 14.2 km longer
  (+0.9% of all legs), climb 286 m less and have 4,760 m fewer at 10%+, half
  of that in Hong Kong: 50 m of detour for each metre of climb saved. 21
  changes pay.
- **Walls remain at every value.** At 0.25, 132 of the 320 legs have 100 m at
  10% or more. `use_hills` 0 brings 11 of them under 10%.
- **Opened Copernicus has less to gain.** Over the 200 random legs there,
  0.25 has the length of 1.0, 4.5% less climb and 13% fewer metres at 10%+,
  on 46 changed legs. 0.5 does as well. From 0.25 to 0.1, 8 legs change: 2
  pay, 2 are longer for nothing and 1 is worse.
- **Flat routes do not get longer.** 8 of the 9 hand-picked flat legs keep
  one route at every value; Dubai's Downtown Boulevard leg takes another
  route of the same length at 0.1 and below. Of the 75 random flat legs, 3
  differ between 0.25 and 1.0 and none is longer.
- **Everyday against Road.** In the lidar cities Everyday is 1.2% longer than
  Road, climbs 2.4% less and has 5.9% fewer metres at 10%+. The two take
  different routes on 178 of the 320 legs, and still on 171 when Everyday is
  given Road's 0.5: road use, bike type and surfaces decide which streets,
  and the hill setting accounts for 1,940 m of the 2,480 m gap at 10%+.
- **Two legs where 0.25 is the wrong side of a step.**
  - Lisbon, Baixa to Estrela, the leg that prompted this review: at 0.25 the
    route is 3.51 km with 112 m of climb and 14.1% over its steepest 100 m.
    At 0.5 it is 2.57 km, 91 m and 13.8%; at 0.2 and below it follows the
    ridge by Príncipe Real, 3.71 km, 98 m and 10.7%.
  - San Francisco, 16th and Valencia to Haight and Ashbury: at 0.2 and below
    the route is the Wiggle, 3.98 km with at most 6.5% over 100 m. From 0.25
    to 0.75 it stays on Haight Street, 3.35 km and 11.7%.
  - Across the survey, 0.2 instead of 0.25 changes 12 of the 520 hilly legs:
    4 pay, 2 are better on one measure and worse on another, and 1 is worse.
    That is too few to tell the two values apart.

**Why 0.25 stays.** Flat routes do not get longer, the length it adds over
0.5 mostly pays, and going lower costs more detour for each metre saved and
does little on opened Copernicus. Nothing here separates 0.2, 0.25 and 0.3.
0.1 or 0 would remove more steep metres in lidar cities for about 1% more
length, which is a choice about the profile and not something these numbers
settle. The per-city tables of the hand-picked legs are in the pull request
that added this section.

### Push-the-bike stretches

Valhalla's bicycle routes can include short stretches where the rider walks
the bike. These come back as `travel_mode: "pedestrian"` /
`travel_type: "foot"` maneuvers, typically 12–60 m on a footway or a cycle-path
connector.

- **Bicycle routes:** a push stretch of at most
  `MAP_PLATFORM_BICYCLE_ROUTE_MAX_PUSH_METERS` (default 100 m, `0` turns it
  off) stays in the route with Valhalla's own instructions. Valhalla starts a
  new maneuver at each turn, so back-to-back pedestrian maneuvers are summed
  as one stretch. Chris approved this on 2026-11-24.
- **A longer walk is asked around:** Valhalla takes a longer walk where
  that costs it less than riding around, a bridge or a shopping street
  closed to riding for example. The service then asks again with
  `exclude_locations` holding the midpoint of each such stretch, and serves
  the route that comes back when every walk on it is within the limit,
  Valhalla's time for it is at most 5 minutes longer than for the route with
  the walk, and it starts and ends within 10 m of where that route does. A
  route around that itself walks too far is asked around once more, with
  its stretches added. All of a request's retries share 8 s. After a retry
  that fails or runs out of time, the leg is treated as if nothing rode
  around the walk.
- **A walk nothing rides around is served:** the rider's point inside a
  pedestrian area, the pier onto a ferry, a footbridge with no sensible way
  round. The leg then keeps Valhalla's first route, walk and instructions
  included, when every walk over the limit is at most
  `MAP_PLATFORM_BICYCLE_ROUTE_MAX_UNAVOIDABLE_PUSH_METERS` (default 500 m,
  `0` turns it off) and has no stairs, lift or escalator that Valhalla
  announces as a maneuver (types 40, 39 and 41). An alternative of that
  answer may have the same walks and no other one over the limit. Chris
  approved this on 2026-12-03.
- **A ferry is not a walk:** on a ferry tagged `bicycle=dismount` Valhalla
  reports the whole crossing as pedestrian. It marks the maneuver with
  `ferry: true` (type 28, or a start maneuver when the leg begins on the
  water). Such a maneuver counts like any other ferry and ends a stretch on
  foot as riding does.
- **Refused:** a walk over that length or with stairs that nothing rides
  around, any other mode, or a route with no bicycle maneuver at all is
  `no_bicycle_route`.
- **Detours:** saved-route detours never accept a pedestrian maneuver, a
  ferry's included, and are not asked again.

In the UAE sweep with the old all-strict rule, 11 of 73 routes failed this
way. Most were longer than 25 km (7 of the 18 routes over 100 km), each with
17–173 m of walking in total, spread over 12–60 m stretches.

**What the limit refuses (survey of 2026-12-03).** On the development
server's planet graph of 2026-12-01, each of 36 city centres got 30 random
legs of 1.5–5 km, asked as Everyday and as Road, and 10 legs of 8–25 km
asked as Everyday: 2,520 legs, of which Valhalla routed 2,470. 255 routes
(10.3%) had a stretch on foot. In 156 of them every stretch was within the
limit (median 30 m). In 99 (4.0%), spread over 16 of the cities, one was
longer, and before the two changes of 2026-12-03 each of those legs was
`no_bicycle_route`:

| The walk over 100 m | Legs | Ridden around | Served with the walk | Still refused |
| --- | --- | --- | --- | --- |
| Between two ridden stretches | 61 | 30 | 26 | 5 |
| From the leg's start or to its end | 28 | 1 | 24 | 3 |
| On a ferry tagged `bicycle=dismount` | 10 | 0 | 10 | 0 |
| **All** | **99** | **31** | **60** | **8** |

The three right-hand columns are the service's own answers for each leg on
that graph: refused legs fall from 4.0% of the routed ones to 0.3%. 32 of
the 99 legs have an end that Valhalla matched to a way more than 100 m off,
a random point in water, a park or a field that landed on a pier, a
promenade or a ferry line, so riders will meet the ferry cases less often
than this count suggests.

- **Walks Valhalla prefers.** It weighs a walk by its time at 5.1 km/h and
  by how calm the way is, so it walks where the ride around is busier, not
  only where it is longer. The 31 routes ridden around are a median 146 m
  longer than the route with the walk and, by Valhalla's own time, a median
  49 s faster; 17 are no slower. Florence's Ponte Vecchio (102 m, 7 legs),
  Madrid's Calle de Carretas (142 m, 8 legs) and Calle de la Montera, and
  Sydney's four legs are all ridden around.
- **Why five minutes.** With no bound, and up to four retries, 41 legs with
  both ends near a way got a route around within the limit. 28 take at most
  5 minutes longer than the route with the walk (16 no longer at all), 4
  take 5–10 minutes longer and 2.6–3.6 km, 3 take up to 30 minutes, and 6
  are 13–36 km longer. Those 6 walk the pier of Lisbon's Cais do Sodré
  ferry terminal (130–197 m): without it a 2.5 km leg becomes 16.6 km.
- **Walks nothing rides around** were `no_bicycle_route` until the leg was
  served with them: 68 legs, 2.8% of the routed ones. 60 are served now.
  50 of those walk 114–470 m (41 of them under 200 m) and 10 are the
  ferries. 8 stay refused: the tunnel in Prague (2), walks with stairs in
  Hong Kong and Montreal (5) and a 513 m footpath in Singapore.
  - *The leg starts or ends inside a pedestrian area:* Rue Boissy d'Anglas
    in Paris (151 m), Rue Sainte-Catherine Ouest in Montreal (172 m), Piazza
    dei Pitti in Florence (117 m), park and harbour paths up to 513 m. With
    the walk excluded Valhalla answers 442, no path, for 23 of the 28. One
    leg in Madrid reached its end from the other side of Calle de
    Fuencarral, with 46 m.
  - *The way onto a ferry:* the pier at Cais do Sodré (130–197 m) and the
    gangways of San Francisco's Ferry Building (120–155 m,
    `access=customers`). A leg across the water has to walk them.
  - *A ferry tagged `bicycle=dismount`:* New York's East River ferries.
    Valhalla reports the crossing itself, a type 28 maneuver, as 0.9–3.0 km
    on foot. A ferry without that tag comes back as `bicycle` and was
    always served; these now are too. On those 240 routes every one of
    the 142 ferry edges lies in a maneuver marked `ferry`, and no other
    edge does.
  - *A bridge or tunnel with no sensible way around:* Singapore's Tanjong
    Rhu Footbridge (130 m; riding around is 2.6 km and 5–8 minutes longer
    on two of its three legs), Bologna's Ponte Francesca Dallabetta (359 m;
    4 km and 12 minutes) and Prague's Deer Moat tunnel (866 m).
  - *Stairs:* three legs in Hong Kong climb 138–166 m of stairs (type 40,
    "Take the stairs"). Excluding a point on them did not exclude them: on
    the Hong Kong Trail Valhalla matched the point, for a bicycle, to
    another way 53 m off. The same route comes back and the service stops
    asking. Two legs in Montreal have 10 m of stairs inside a 175 m walk.
    Valhalla does not announce every flight: of the 32 stairs edges on 240
    of the survey's routes, 29 were in a "Take the stairs" maneuver and
    three, of 1–7 m, sat inside another one (in Melbourne a walked
    "Continue", in Singapore a ridden turn). A flight that short can be in
    any served route, with or without a long walk.
- **Cost.** A leg ridden around took two Valhalla route requests (three for
  3 of the 31), and the service a median 0.2 s longer than refusing it had
  taken (2.1 s at most). Asking around a walk nothing rides around took a
  median 0.4 s (7.1 s at most, a New York ferry leg while its crossing
  still counted as a walk); serving such a leg afterwards adds at most
  0.5 s to that, and a ferry leg now takes one request. The server was busy
  with other work during the runs. 163 legs the service already served, 52
  of them with a short push, got the same route as before from one request.
  18 of the 60 legs served with a walk carry alternatives; every one
  carries its climb and surfaces.

The survey's scripts and answers are on the build Mac under
`~/Library/Application Support/OpenBikeComputer/push-limit-20261203/`.

**Points above stations.** Valhalla snaps a point to the nearest edge in any
layer. On the 2026-11-24 planet graph a destination right above Oxford Circus
snapped 3 m onto an escalator two levels underground (`highway=steps`,
`indoor=yes`), which bicycles cannot reach, so the leg was
`no_bicycle_route` (Valhalla 442) one way and fine the other way. Valhalla's
`exclude_tunnel` search filter did not help. Oxford Street west of the
circus did not work either: bicycles may not use it, so the leg pushed the
bike 131 m. The London probe therefore ends in Cavendish Square, north of
the circus, with at most 21 m of pushing either way.

### Street names in the rider's script

Valhalla prints every name it stores for a street, joined by "/", and never
chooses between them by the request's language: "Turn left onto 外堀通り/Sotobori
Street/405." in Tokyo, "Turn right onto شارع العليا/Al Olaya Street." in Riyadh,
whatever `language` the request names. The service chooses
(`map_platform/instruction_names.py`, for routes, their alternatives and
detours alike). Of the names of one street an instruction keeps those in the
script the request's `locale` is written in. With none of those it keeps the
Latin ones, and with none of those either it keeps what there is.

| Valhalla's instruction | `en-AE`, `de-DE` | Reader of the local script |
| --- | --- | --- |
| Turn left onto 外堀通り/Sotobori Street/405. | Turn left onto Sotobori Street/405. | 外堀通り/405 (`ja-JP`, in Japanese wording) |
| Turn right onto شارع العليا/Al Olaya Street. | Turn right onto Al Olaya Street. | Turn اليمين onto شارع العليا. (`ar`) |
| Turn right onto Sheares Link/薛尔思连路. | Turn right onto Sheares Link. | Turn right onto 薛尔思连路. (`zh-CN`) |
| Bear left onto 海輝道 Hoi Fai Road/海輝道. | Bear left onto Hoi Fai Road. | Bear left onto 海輝道. (`zh-Hant-HK`) |
| Turn right at 四谷見附/Yotsuya Mitsuke. | Turn right at Yotsuya Mitsuke. | unchanged |
| Bear right onto شارع المركز المالي/D71. | unchanged | unchanged |
| Turn left onto 京町堀通. | unchanged | unchanged |
| Continue on Rue de la Colline/Heuvelstraat. | unchanged | unchanged |

- **A road number** ("405", "D71", "E 11") always stays and never takes a
  name's place: an Arabic name beside "D71" is kept for an English reader.
- **A name with no readable counterpart stays as it is.** Nothing is
  transliterated here; the app does that for the Bicino's screen, whose fonts
  hold ASCII only.
- **Names in one script are all kept**, as in Brussels or Minsk.
- **"Continue on":** where the stretch after a turn lists only the local name,
  it takes the readable name the same maneuver gives that name at the turn:
  "Turn left onto Sotobori Street/405. Continue on Sotobori Street/405."
- **Two names written as one:** Hong Kong, Macau and Morocco tag "海輝道 Hoi
  Fai Road" or "Rue 12 زنقة" beside the local name alone. Such a name loses the
  words of the other listed name, in whatever order they stand.
- **Names Valhalla does not list:** `street_names` and `begin_street_names`
  give the exact names of a maneuver's street. Valhalla 3.9.2 lists neither
  junction names nor the names on guide signs, and a roundabout's first
  maneuver lists none at all, so there the text is read. A neighbouring
  maneuver's names count, and otherwise a run of letters goes when it is in a
  script that neither the reader nor the instruction's own wording uses, the
  name on the other side of its "/" is one the reader reads better, and the
  run ends where a name can end. Latin is never read out of the text this way,
  because Valhalla falls back to English wording ("Turn اليمين onto"; `zh-CN`
  and `th-TH` come back entirely in English), so a Japanese reader keeps
  "東京駅南口/Tokyo Station South Exit" at a junction.

What it reaches depends on what the graph stores. Valhalla keeps a street's
`name:<language>` only for the languages of its country's list (`ja;en` in
Japan, `ar;en` in Saudi Arabia, `ar` alone in the Emirates), so on the planet
graph of 2026-12-01 a street in Dubai, Moscow or Seoul has one name, in the
local script, and this step has nothing to choose from. That is decided when
the graph is built, not here: from the next refresh the build adds such a
street's `name:en`, or else its `int_name`, to the names Valhalla keeps (see
[English street names](../map-platform/routing/refresh-history.md#english-street-names)).
On 334
random Everyday legs in 43 cities asked in `en-US` on 2026-12-09, 403 of 6,149
instructions changed and the ones holding letters outside Latin fell from 2,551
to 2,159: Riyadh 108 to 9, Hong Kong 68 to 3, Singapore 42 to 0, Tokyo 50 to 8,
Casablanca 34 to 4, Jeddah 32 to 4, Osaka 39 to 16, and no change in Dubai's
street names, Moscow, Seoul, Athens, Bangkok or Tehran.

### The turn as data

From step 2 of the [device language plan](firmware-localization-plan.md#4-text-from-the-phone)
the app writes each turn's sentence itself, in the reader's language. So a
maneuver also carries the street and the roundabout exit as data. Both
fields are optional and additive: `instruction` stays as it was for apps
that read it, and an app keeps reading the street out of `instruction` for
any maneuver without them (a route saved earlier, or an older server).

- `street` (string): the street the maneuver turns onto, written as the
  instruction writes it after "onto" (or "on" for the first maneuver), with
  the same choice of names for the request's `locale` and the names joined
  by "/": `"Sotobori Street/405"` for `en-US` and `"外堀通り/405"` for `ja-JP`
  where Valhalla lists "外堀通り", "Sotobori Street" and "405".
  - It comes from Valhalla's `begin_street_names` when the maneuver has them,
    and from its `street_names` otherwise. Valhalla 3.9.2 lists
    `begin_street_names` only where the street at the turn is named otherwise
    than the stretch after it, and words that "Turn left onto
    <begin_street_names>. Continue on <street_names>."
  - Entering a roundabout (`type` 26) leads onto the street of the exit
    maneuver (`type` 27) right after it, named by the same rule, as in
    Valhalla's "Enter the roundabout and take the 2nd exit onto …". Its own
    `street_names` are the roundabout's name and are not used. Without an
    exit maneuver after it, it has no `street`.
  - The street is there even where Valhalla's sentence names a junction or a
    sign instead ("Turn right at 四谷見附.", "Bear right toward …"), as long
    as the maneuver lists street names. It is absent when Valhalla lists none
    (an unnamed way, most arrivals) and when it is longer than 256
    characters; it never costs the rider the route.
- `exit` (integer, 1–10): on entering a roundabout only, Valhalla's
  `roundabout_exit_count`, the exit to take counting from the entry. Valhalla's
  own sentence states the number only from 1 to 10, so a count outside that
  range is left out, as is a malformed one.

```json
{"type": 26, "instruction": "Enter the roundabout and take the 2nd exit onto Al Wasl Road/D92.",
 "street": "Al Wasl Road/D92", "exit": 2, "beginShapeIndex": 47, "endShapeIndex": 62, "…": "…"}
```

## Limits and configuration

Bicycle routes share the Valhalla upstream with detours but never their
slots. Each service has its own concurrency cap, so leg planning cannot take
the slots a rider needs for a detour mid-ride. Valhalla itself runs two
worker threads (`valhalla_service … 2`). When both route slots are busy, a
detour can queue behind them inside Valhalla. Measured route times are well
under the detour timeout of 8 s.

| `MAP_PLATFORM_…` | Default | Range |
| --- | --- | --- |
| `BICYCLE_ROUTING_UPSTREAM_URL` | unset (disabled) | internal http(s) origin, shared with detours |
| `BICYCLE_ROUTE_ENABLED` | `1` | `0`/`1` (detours keep `BICYCLE_DETOUR_ENABLED`) |
| `BICYCLE_ROUTE_TIMEOUT_SECONDS` | 15 | 2–60 |
| `BICYCLE_ROUTE_MAX_CONCURRENT` | 2 | 1–32 (detours: separate, 4) |
| `BICYCLE_ROUTE_MAX_SEPARATION_METERS` | 150,000 | 1,000–500,000 (Valhalla's bicycle `max_distance` is 500 km) |
| `BICYCLE_ROUTE_REQUIRE_APP_ATTEST` | true | `'1'` in the production lock; defaults to 1 in development |
| `BICYCLE_ROUTE_IP_LIMIT_PER_HOUR` | 480 | per client IP |
| `BICYCLE_ROUTE_LIMIT_PER_HOUR` | 240 | per installation |
| `BICYCLE_ROUTE_LIMIT_PER_DAY` | 1,200 | per installation |
| `BICYCLE_ROUTING_ELEVATION_SOURCES` | unset (no elevation credits) | comma-separated source IDs of the graph's elevation manifest, shared with detours |

`BICYCLE_ROUTING_ELEVATION_SOURCES` names the terrain models the served graph
was graded with: `usgs-3dep-13`, `nrcan-mrdem-30`,
`copernicus-glo30-public-2021` and `copernicus-glo90-2021` for the planet
graph of 2026-11-27. Each needs a reviewed credit in
`map_platform/topography_notices.py`; an unknown or repeated ID stops the API
from starting. The four regional terrain sources approved on 2026-11-27
(`sonny-dtm-europe-1s-v25`, `linz-nz-lidar-1m-dem`, `cedd-hk-lidar-dtm-2020`
and `gsi-japan-dem5a-dem10b-20261127`) have reviewed credits too, so a graph
graded with them can name them. With all six and both Copernicus products
the list has 13 lines; the app keeps a list of at most 16 lines of at most
600 characters, and a test holds the credits to that. It changes with the graph: the development lock names the
graded graph's four sources, and so does the production lock since
production moved to that graph on 2026-11-28. The lock test requires
production's sources to match the release record of the graph it mounts.

Both `compose.yaml` and `compose.development.yaml` pass these settings to the
API, and only to the API. The public per-IP request limit applies as well.

**Answer-size caps.** These scale with `BICYCLE_ROUTE_MAX_SEPARATION_METERS`
and never drop below the detour caps (2 MiB, 20,000 points, 1,000 maneuvers).
Each straight-line kilometre allows 10 KiB of Valhalla JSON, 300 shape points
and 20 maneuvers, so 150 km gives 2 MiB, 45,000 points and 3,000 maneuvers.

Measured on 2026-11-24 on legs of 60–218 km in the UAE, Oman, Saudi Arabia
and Argentina:
- at most 30 shape points, 1.8 maneuvers and 1 KiB of Valhalla JSON per
  route kilometre;
- at most about 5,200 points per route;
- about 100 KiB of `pointsE6` per route.

An answer over a cap is `request_too_long`, not a retryable `503`.

**Room for the heights.** On a graded graph Valhalla's answer also holds each
route's heights, and the byte cap grows by 6 KiB per straight-line kilometre
of `BICYCLE_ROUTE_MAX_SEPARATION_METERS`: 2 MiB + 900 KiB at 150 km. The
point and maneuver caps do not change. Measured on 2026-12-02 on the planet
graph of 2026-12-01, on legs of 3–160 km with alternatives, the heights add
0.5–0.6 KiB per route kilometre; Dubai to Ras Al Khaimah with two
alternatives (395 km of routes) grew from 417 KiB to 599 KiB.

When an answer is still over the cap, the service asks again with less, in
this order: without alternatives, then without heights. Only a route that
is too large alone and without heights is `request_too_long`.

## In the app

Create a Route offers Road, Gravel, Everyday, Mountain and Walk. A remembered
Drive from an older version opens as Everyday. `MultiStopRoutePlanner` asks
this endpoint for every leg of a Road, Gravel, Everyday or Mountain plan
(`BicinoBicycleRouteService`, `BicycleRouteClient`), using the stops' WGS-84
coordinates, with `alternatives: 2` and `surfaces: true`. Legs are cached per
profile and locale, so editing one stop re-asks only the legs that changed.

- **Alternatives:** each leg keeps the routes its provider offered, the
  preferred one first: Valhalla's alternatives, or up to three Apple Maps
  routes (fastest first) for Walk and the fallback. The map draws the chosen
  legs in blue and the others in a lighter blue beneath them. Tapping a
  lighter line uses it for its leg and re-stitches the plan without a new
  request; the choice stays with that leg while it is cached. An alternative
  that would make the route too long to save is refused with a notice, and the
  current route stays.
- **Surfaces:** when every chosen leg has a breakdown, the panel adds them up
  under the leg count as a bar and "81% paved · 13% gravel · 5% unpaved".
  Apple Maps legs have no breakdown, so the line is hidden for them.
- **Climb:** when every chosen leg carries `ascentMeters` and `descentMeters`,
  the panel adds the ascents up and shows the sum beside distance and time,
  "11.6 km · 40m · 118 m climb", expanded and collapsed. Distance and climb
  read in the same units: kilometres and metres, or miles and feet on an iPhone
  set to miles ("7.2 mi · 40m · 387 ft climb"). Tapping another line shows that
  line's climb without a new request, like the route itself. A plan with a leg
  that has no figure shows none rather than part of the climb, and Walk plans
  and the Apple Maps fallback never have one.
- **Walks and ferries:** the panel adds a line for what the rider does not
  ride, "Includes 270 m on foot and a 1.8 km ferry.", and the map marks those
  stretches on the route line, white dots for a walk and white dashes for a
  ferry. They come from the maneuvers' `mode` and follow the picked line.
  - A walk shorter than 50 m is a connector and gets no line and no mark.
  - The instruction the rider reads on reaching a walk gains "Walk your bike
    140 m.", and a leg that starts on foot opens with it. A step announces
    the maneuver after it, so the sentence goes on the step before the walk.
    It is kept short: the bike computer shows 63 bytes of an instruction.
  - Only a leg asked in English gets the sentence, because Valhalla writes
    its instructions in the request's language. The map and the panel mark
    the walk in every language.
  - The sentence is saved with the route's instructions, in the units the
    iPhone used when the route was planned.
  - A saved route keeps its stretches beside the route, in the phone-only
    sidecar that holds its climb, as ranges of the route's points and with
    no coordinates. They never enter the hashed archive. The saved route's
    card shows the same line, in the rider's current units, and its line on
    the map carries the same marks, also while the rider navigates along
    it. A route saved before this gets them when the same plan is saved
    again.
  - Walk plans and the Apple Maps fallback have none.
- **Shortest Path:** with two or more stops between the start and the
  destination, it keeps both ends and visits the stops in the order with the
  shortest straight-line ride (exact, Held-Karp over at most eight stops).
  Road distances can differ from straight lines.

- **Apple Maps fallback for the whole plan:** `no_bicycle_route` /
  `request_too_long` ("isn't available here"), and a missing or disabled
  service, a refused installation or an unusable answer ("isn't available
  right now"). A leg longer than 150 km goes to Apple Maps without a request.
  A plan never mixes providers, and the panel names the fallback. A fallback
  for an unavailable service lasts only for that plan, so the next plan asks
  again. A route without a Bicino route stays on Apple Maps until the
  session ends.
- **Try Again:** offline, `429` and `503`.
- **Saving:** a Bicino plan saves as `bicino.valhalla` with its original
  OpenStreetMap attribution. It syncs to the private account library when
  supported by the server. Its existing archive scope excludes Watch transfer
  and social sharing. It gets route elevation with the `saved` source and
  detours with the `valhalla` source.
- **Saved climb:** saving keeps the plan's climb and descent beside the route,
  in its phone-only elevation sidecar (`plannedClimb`) and never in the hashed
  archive, so the route's identity does not change. The saved route's card
  shows it beside the distance, "2.6 km · 118 m climb". Only a saved Bicino
  route has one; it goes when the route is deleted. It is the planned figure
  from the routing graph as it was at that save, so a later graph with other
  heights does not change it. Saving the same plan again keeps the newest
  figure, the one the panel showed, and gives a route saved before climbs were
  kept its figure. The card's Elevation section, where it appears, comes from
  the route elevation service's own terrain data and counts ascent with a 5 m
  threshold, so the two can differ. The figure is not sent with the account
  library's copy of the route.
- **Elevation credits:** the app keeps the last `elevationAttribution` a
  route or detour answer carried (`BicycleRoutingElevationCreditsV1`) and
  lists it in Settings under "Elevation data for bike routes", beside the
  OpenStreetMap credit. Nothing is listed until a graded graph has answered,
  and an answer without credits leaves the kept ones in place, since routes
  saved from a graded graph still come from that data. The Create a Route
  panel keeps only the OpenStreetMap line.

## Privacy

For a bicycle leg, the app sends the leg's start and end coordinates, the
chosen profile, the display language and the alternatives and surfaces
options to the Bicino service with the
installation credential. The service computes the route on Bicino's own
Valhalla server and returns it. Neither the coordinates nor the route are
stored or logged. Log lines carry only the outcome, Valhalla's error code,
and the profile name. The upstream address never appears in a response.
Requests count against per-IP and per-installation rate limits, which keep
pseudonymous counters only.
