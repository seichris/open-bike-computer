# Bicino auto-pause and distance consistency

This contract addresses the code-level false-pause/distance-gap class reported
after the August 29 ride and adds the profile-4 Watch-GPS-primary path without
enabling ride automation in production profiles. No immutable sensor trace from
that ride is available, so this document does not claim its exact historical
cause. It covers sensorless rides, coasting, sensor dropout, uncertain workout
provenance, and route continuity.

## Demonstrated code-level risks

Three independent shortcuts can combine into an inconsistent outcome:

1. Watch `HKQuantityTypeIdentifier.cyclingSpeed` aggregates were labelled as a
   paired cycling sensor even though HealthKit delivery alone did not prove the
   sample came from the rider's paired sensor. Firmware therefore selected the
   direct-sensor branch from unconfirmed provenance.
2. The direct-sensor pause branch treated zero cadence as definitive stopped
   evidence. A coasting rider legitimately has zero cadence while GPS and IMU
   show movement, so five seconds of cadence zero could pause the workout.
3. `WatchRouteRecorder` dropped every location while the session reported
   paused and broke its distance segment. A false pause therefore removed real
   route points and introduced a cycling-distance gap even after motion resumed.

Separately, uncorroborated Watch session callbacks defaulted to `manual`. That
made recovery provenance appear stronger than the evidence and could hide
whether an automatic transition was safe to reverse.

## Source and stop policy

| Available evidence | Pause rule |
| --- | --- |
| Qualified raw Watch workout GPS | Primary path: below `0.8 m/s` across distinct location samples spanning five seconds, with no gap over three seconds. |
| Fresh, definitively stopped wheel speed | Five continuous seconds on the short path, accumulated beside a Watch feed that is stopped or not fresh. |
| Wheel moving | Movement veto; cancel/reset a stopped candidate. |
| Cadence moving | Movement veto; may start/resume. |
| Cadence zero or cadence only | Not stopped evidence; require GPS plus IMU fallback. |
| No cycling sensor, and Watch GPS stopped, not fresh, or unavailable | Ten continuous seconds of trustworthy device GPS plus IMU stopped evidence, accumulated beside the Watch candidate. |
| Fresh Watch GPS between `0.8` and `2.0 m/s` | Slow crawl; reset every pause candidate. |
| Wheel dropout | Reset the short candidate; require a new qualified fallback window. |
| Trustworthy GPS plus IMU movement | Movement veto, including while cadence is zero. |
| Missing, stale, conflicting, or poor-quality evidence | Reset the candidate; never convert unavailable to zero. |

Generic HealthKit cycling speed remains eligible for display for five seconds,
but its source flag is HealthKit. The paired-speed flag is reserved for an
explicitly confirmed paired sensor. Paired speed still has presentation
precedence when that future confirmed source is available.

Profile 4 retains profile 3's direct/fallback thresholds and adds qualified raw
Watch workout GPS as the normal active-workout source. Watch GPS is fresh for
three seconds, requires horizontal accuracy no worse than `12.5 m`, pauses
below `0.8 m/s` after a five-second source-sample span, and resumes at or above
`2.0 m/s` after two seconds. A new sample epoch, poor-quality data, a gap over
three seconds between samples, or a regressing sequence resets the Watch
candidate; BLE heartbeats and retries cannot advance it.

Profile 5 keeps the qualified Watch path and adds a fallback when a paired
wheel and a qualified position source are unavailable. The Watch must report
distinct, valid samples below `0.8 m/s` across ten seconds. The board's fresh
IMU must report stillness throughout, and any reported cadence must indicate
stopped. A moving or crawling Watch reading interrupts the span, even when
the Watch's horizontal position accuracy exceeds `12.5 m`. The same speed
veto applies to the existing GPS-plus-IMU stop path. The firmware can resume
an automatically paused ride on a four-second span of Watch readings at or
above `2.0 m/s` with fresh IMU-confirmed motion. The existing manual-start and
manual-resume grace still applies. Neither path uses uncertain speed alone.

Profile 6 applies fresh movement evidence while the board waits for the Watch
to confirm a pause as well as while it counts down. Wheel speed at or above
`0.5 m/s` or cadence at or above `5 rpm` blocks a pause. A stopped wheel
retains priority over poor-position Watch speed alone. A Watch speed of at
least `2.0 m/s` together with a moving bike IMU can veto a stuck wheel reading.
The low-accuracy Watch span starts when the board first observes corroborating
motion or stillness. Delayed Watch fixes cannot give that span an earlier
start. Switching between a direct sensor and alternate GPS restarts the resume
timer for the new source. Turning Auto-Pause off retires pending pause and
resume requests and clears their accumulated evidence.

Direct-sensor and GPS-plus-IMU duration candidates restart when consecutive
detector ticks are over 1.5 seconds apart. This permits half a second of
scheduling jitter while still requiring fresh evidence on each tick.

For the Watch sample spans, freshness gates the decision, not the span. The detector runs once a second
while samples arrive on their own clock, so the newest sample can age past
three seconds before its successor is delivered. That sample stays in the
candidate span for one further sample gap (six seconds in all), and a pause or
resume is emitted only on a tick whose newest sample is fresh. A late sample
that is not stopped (or, for resume, not moving) still ends the span even
though it is too old to veto the fallback sources. Those sources keep
accumulating beside a Watch feed that is stopped or not fresh, so an irregular
Watch feed cannot erase their progress. Wheel stopped remains below
`0.5 m/s`, wheel/cadence movement at or above `1.5 m/s`/`20 rpm`, qualified
GPS stopped below `0.8 m/s`, and GPS resume at or above `2.0 m/s` with moving
IMU evidence.

## Route and provenance contract

Pause/resume does not itself break the current route segment. While the workout
reports paused, a point is accepted only when either:

- reported speed is at least `0.8 m/s` with horizontal accuracy no worse than
  25 metres; or
- displacement is at least both 10 metres and the combined uncertainty of the
  previous and current points, and computed speed is at least `0.8 m/s`.

Accepted points preserve route geometry and the route-distance fallback through
short false pauses. This does **not** prove recovery of HealthKit's selected or
saved cycling-distance total: HealthKit remains authoritative when that metric
exists. We do not sum or take the maximum of independent cumulative totals.
Physical Watch/HealthKit qualification is still required for saved distance.

The filter applies to manual and automatic pauses alike; it does not resume the
timer. Capture-time lifecycle classifies delayed batches (up to 30 seconds late),
including batches received after resume. Duplicate/regressing points are ignored.
Stationary rejected points and gaps longer than 10 seconds break distance
interpolation. Recovery treats unknown pre-attachment paused history conservatively.

Watch motion ages include monotonic queue residence at both BLE writers; frames
older than 3 seconds are dropped before submission. Producer epoch reservation
failure disables motion evidence only, not ordinary workout/location snapshots.
Unknown/older phones receive schema-1.5-compatible snapshots until their current
control envelope proves schema-1.6 support.

Transition origin has four durable values: `manual`, `automatic`, `system`, and
`unknown`. Only explicit rider control is manual. An automatic marker stores a
privacy-safe schema-2 diagnostic bundle: detector profile, evidence mask,
source-health mask, candidate-began seconds, and decided-at seconds. Legacy
schema-1 markers remain readable; partial schema-2 bundles fail closed.

## Replay and acceptance evidence

The privacy-safe fixtures contain no coordinates or raw HealthKit data.
`aug-29-coasting-regression.jsonl` is a synthetic, normalized scenario shaped
to the reported failure class; it is not a capture from the historical ride.
It covers cadence-zero coasting, wheel dropout, and a genuine fallback stopped
control. `watch-gps-sensorless-regression.jsonl` simulates a sensorless Watch
ride and proves the five-second pause and two-second resume paths from distinct
source samples. `watch-gps-delayed-delivery-regression.jsonl` is also
synthetic: one Watch sample ages past three seconds before its successor is
delivered, once while stopped and once while moving again, and the pause and
resume must still be emitted on the next fresh sample.

An unconfirmed pause or resume decision is reconciled against workout
telemetry as described under "Decision and confirmation lifecycle" in
[the BLE protocol](ble-protocol.md). The origin of the running state a pause
started from, and the `unknown` origin Watch reports before it has recorded
who caused a transition, do not cancel the decision.

Host acceptance covers the sensor matrix, trace replay, wire origin values,
HealthKit-versus-paired provenance, transition recovery diagnostics, paused
route drift rejection, and distance continuity. A generic iOS/Watch build
proves source integration only; it does not establish physical behavior.

Before merge, the owner must test a real Watch and supported Bicino board with:

- pedalling, coasting, cadence-only, speed-only, and combined sensors;
- no cycling sensor, wheel dropout/reconnect, and sensor disagreement;
- short stops, slow crawl, genuine five-second Watch stops, fallback ten-second
  stops, Watch/device GPS drift, weak GPS, delayed samples, and Watch relaunch;
- automatic versus manual pause/resume and interrupted recovery; and
- route/distance continuity across false-pause movement with stationary drift
  excluded.

The decision-reconciliation and delayed-delivery rules above are verified on
the host only. On each board's production image, separately for the 1.75-inch
and 2.06-inch boards, a ride with a real Watch must still show:

- an automatic pause as the first transition after a manual start, and again
  after a manual resume, each ending with the device's confirmation alert and
  no cancellation (kind `8`) frame for that decision;
- an automatic resume followed within fifteen seconds by a new stop that
  pauses again; and
- a rider pause or resume that races an automatic decision winning, with no
  later automatic pause from the retired decision.
