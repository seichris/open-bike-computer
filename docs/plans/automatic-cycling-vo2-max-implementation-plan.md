# Automatic cycling VO₂ max from regular Bicino workouts

[Feature #1027](https://github.com/seichris/open-bike-computer/issues/1027) · Implementation plan · Supersedes the guided test in [#1028](https://github.com/seichris/open-bike-computer/pull/1028)

**Ride as usual.** Start, pause, resume and save a Bicino cycling workout exactly as today.
The recorder collects the available signals throughout the ride. After the workout syncs,
the iPhone checks whether it adds enough evidence to update the rider's estimated VO₂ max.
The rider never starts a test, enters watts, targets a cadence, calibrates against a special
ride or confirms a result. The feature must work even if the rider never opens ride details.

## 1. What the rider sees

After the initial Health permissions, every ordinary Bicino ride is considered automatically.
Keep the existing recording and save experience identical with the feature enabled, disabled,
offline or missing data. No modal, coaching cue, progress meter or notification about qualifying.
Add a persistent **Cycling Fitness** destination in iPhone Settings with the latest estimate,
date, trend and optional setup. It must be reachable while idle, after Done, after relaunch
and following Watch-only sync. The [workout dashboard](../../ios-app/BikeComputer/BikeComputer/Views/WorkoutViews.swift)
may link there, but [its entry point](../../ios-app/BikeComputer/BikeComputer/ContentView.swift)
disappears while idle. Opening either screen must never trigger or gate processing.

| Ordinary ride | Expected outcome |
| --- | --- |
| A commute has several uninterrupted stretches with measured power and heart rate | Add usable stretches to recent evidence. Update once if the combined evidence qualifies. |
| A Watch-only ride syncs after the phone reconnects | Process automatically on sync or catch-up. Date the result to the ride. |
| Several rides provide useful evidence but none is sufficient alone | Combine compatible rides within a bounded period. Show “Learning from your rides” until enough evidence accumulates. |
| An easy recovery ride, stops or dropouts leave too little evidence | Save normally. Keep the previous value and its original date. |
| A phone-only ride has GPS and heart rate but no measured power | Save normally. The first method skips estimation. Explain missing power in details only. |
| Health data is unavailable or an export fails | Save normally. Keep analysis and export status separate from workout status. |

For an accepted update show **Estimated cycling VO₂ max**, mL/kg/min, “Updated [date]”
and a brief explanation such as “Based on power and heart rate from recent rides.”
Label old values as historical after the validated freshness period. Plot only accepted
updates. Distinguish “Waiting for ride data” from “No recent rides with power and heart rate”
so riders without a supported sensor don't see an endless learning state. Avoid false precision,
fitness classifications and claims about changes smaller than the method can distinguish.

**Coverage is a product requirement.** Count every saved Bicino ride when evaluating reach.
Start validation with simultaneous measured cycling power and heart rate. Investigate rides
without power in parallel (section 8). No rider has to buy or pair anything to record a ride.
A new estimate after every ride is neither promised nor a target.

## 2. Integration with today's recorders

Both recording paths currently target outdoor cycling. Keep ownership, recovery, mirroring,
BLE and workout permissions independent of this feature. No new firmware or Watch controls.

- [WatchWorkoutManager](../../ios-app/BikeComputer/BikeComputerWatch/Managers/WatchWorkoutManager.swift)
  uses `HKLiveWorkoutBuilder` and receives heart rate, cycling power and cadence statistics.
  Its [mirrored metrics](../../ios-app/BikeComputer/WorkoutShared/WorkoutContract.swift) are
  snapshots. Verify which timestamped samples survive a saved workout and sync before
  deciding which OS and sensor combinations qualify.
- [WorkoutMirrorManager](../../ios-app/BikeComputer/BikeComputer/Managers/WorkoutMirrorManager.swift)
  already checks for a unique saved cycling workout in `savedWorkoutInFitness`. Factor the
  identity check into a read-only resolver returning the workout. Preserve the existing
  summary API, caller behavior and authorization boundary. Verify the app or paired Watch
  bundle for this build, `HKMetadataKeyExternalUUID` and the Watch sync identifier
  `LetItRide.BikeComputer.workout.<sessionID>`. Reject ambiguous matches and other apps.
- [PhoneWorkoutRecorder](../../ios-app/BikeComputer/BikeComputer/Managers/PhoneWorkoutRecorder.swift)
  has its own identity and currently lacks a measured power stream. Recognize its source
  and external UUID separately. Record the coverage gap. Never borrow a nearby workout's
  samples, estimate watts from speed or treat a missing value as zero.
- [Continue on iPhone](../iphone-owned-workouts.md) can leave two overlapping workouts.
  Only the phone writes `org.bicino.continuesWatchWorkout.v1`. Before using any Watch
  evidence, drain all workout pages and consult a read-only coordinator snapshot of the
  active continuation and [handoff ledger](../../ios-app/BikeComputer/WorkoutShared/WorkoutRecordingOwnership.swift).
  Preserve known links for the analysis horizon. A missing phone workout alone proves nothing.
  Hold while handoff or recovery is pending. For a resolved continuation, clip Watch data
  at the earliest of Watch end, handoff and phone start. Use that cutoff as the evidence
  end and result date. Exclude the phone portion from this method. A discarded phone part
  can still leave a valid pre-handoff Watch portion. Discarded Watch data is never eligible.
  If ownership or cutoff cannot be established, including incomplete ledger coverage, skip.
  Recheck before publication and export. Test both arrival orders, split query pages,
  delayed recovery, discard of either part and ledger expiry.
- [WorkoutSessionCoordinator](../../ios-app/BikeComputer/BikeComputer/Managers/WorkoutSessionCoordinator.swift)
  may signal that data could be ready. Never require a mirror terminal message or delay
  save acknowledgement. Keep analysis state outside the transient
  [recording store](../../ios-app/BikeComputer/BikeComputer/Managers/WorkoutRecordingStore.swift).

## 3. Minimal permissions and automatic inputs

Offer a one-time request for analysis access on the iPhone Cycling Fitness screen in
[Settings](../../ios-app/BikeComputer/BikeComputer/Views/SettingsView.swift). Surface this option
in iPhone onboarding and as a dismissible entry in the idle app for existing Watch riders.
Explain the benefit and request workout, heart rate, cycling power and required personal inputs
together in the foreground. Reuse prior grants. Watch recording and Strava permissions alone
do not cover these reads. Keep this request outside the phone recorder's start authorization,
mirror recovery, Strava upload and background jobs. Skipping it must leave recording unchanged.
Keep the separate Cardio Fitness write switch off by default.

| Input | Source and rule |
| --- | --- |
| Workload | Read workout-associated [cycling power](https://developer.apple.com/documentation/healthkit/hkquantitytypeidentifier/cyclingpower) in watts. No target, FTP entry, trainer control or workload selection. |
| Heart rate | Read associated beats/min with timestamps and source. Use cadence only if already available and helpful to a validated quality check. |
| Weight | Read the most recent valid [body mass](https://developer.apple.com/documentation/healthkit/hkquantitytypeidentifier/bodymass) at or before ride start, converted to kg. Reject stale, conflicting or implausible values under versioned rules. |
| Age | Only if the chosen model uses age, derive completed years at ride start from [date of birth components](https://developer.apple.com/documentation/healthkit/hkhealthstore/dateofbirthcomponents%28%29). Discard birth date immediately. |

Request only the types the released method uses. No profile form, assumed body mass, age-based
maximum pulse by default or fallback of 190 from [heart-rate zones](../../ios-app/BikeComputer/WorkoutShared/WorkoutHeartRateZones.swift).
If required inputs are unavailable, skip quietly. An optional explanation can point to Health.
[HealthKit read visibility](https://developer.apple.com/documentation/healthkit/authorizing-access-to-health-data)
can be limited even after a successful request. Empty results don't establish denial or deletion.
Retry temporary unavailability after unlock or sync. Never repeatedly prompt or reuse stale
personal data to get around missing access.

## 4. iPhone processing and storage

### Discover completed rides independently

1. Introduce an iPhone `CyclingFitnessCoordinator` actor and an injectable HealthKit reader.
   On enablement record the analysis start time. Observe saved cycling workouts with
   `HKObserverQuery` and drain changes with `HKAnchoredObjectQuery`. Request background
   delivery for workouts only. Avoid waking on unrelated ambient heart rate readings.
   Register observers during launch in
   [AppDelegate](../../ios-app/BikeComputer/BikeComputer/BikeComputerApp.swift) even on a
   background wake. While locked, registration can be inert until consent is readable.
   On locked storage or `HKError.errorDatabaseInaccessible`, leave anchors unchanged, complete
   the callback promptly and resume on `protectedDataDidBecomeAvailableNotification`
   or the next foreground. Otherwise commit discovered work before completing the callback.
   Keep estimation outside that callback. Catch up on launch, foreground, unlock and
   recovery even if background registration fails or delivery is delayed. Stop delivery
   when disabled and ignore callbacks until the current consent generation is verified.
2. Commit each page's additions, deletions and anchor together. Key work by HealthKit UUID,
   retain the canonical session identity for deduplication, and serialize decisions per
   logical ride. Reset invalid anchors by rescanning from activation within the evidence
   horizon. Ignore imports, pre-activation rides, discarded attempts and live snapshots.
3. Query associated samples with `HKQuery.predicateForObjects(from:)` for the verified
   workout. Observe late quantity changes while active and recheck incomplete rides with bounded
   backoff and a foreground sweep. Re-read affected windows on changes to inputs or
   continuation links. A missing stream immediately after sync can still arrive.
4. In a single transaction persist the evidence revision, decision and any eligible export
   intent. Distinguish pending sync, unsupported, insufficient evidence, accepted and
   invalidated. Expire pending work at a measured sync horizon. Duplicate events must
   reproduce the same decision without adding evidence. Sort by workout time, never arrival.
5. Hold a candidate while earlier relevant rides are still syncing, bounded by the sync
   horizon. Whenever evidence changes anywhere in its rolling window, reconsider the
   latest eligible unpublished ride, including a previous “insufficient evidence” decision.
   Test two offline rides arriving newest first, with the older ride's power arriving last.
   If the pair qualifies in chronological replay, publish the second ride without a third.
   Freeze accepted decisions. Never backdate a series or publish behind the latest accepted
   ride. A late contribution to an accepted window can inform future updates.
6. On confirmed deletion or invalidation remove evidence, withdraw dependent local results,
   cancel unsent exports and suppress replay. Leave existing Health samples under user control.

### Keep data local

Use one device-local, backup-excluded store with `.completeFileProtection` for analysis
and export enablement, activation times, consent generations, evidence and receipts.
Never restore switches separately from preferences or cloud sync. If state is lost on
restore or reinstall, start disabled with no historical replay. Test lock during a commit,
unlock, restore and a missing store. Keep query anchors, minimal derived
window summaries and quality flags for the rolling horizon, accepted values with contributing
ride IDs and model version, and export receipts. Derive inputs in memory. Avoid persisting raw
series, birth dates, routes or redundant profile records. Specify retention and pruning for
results and receipts before shipping. A local clear cancels pending work, removes local data
and resets activation so old rides cannot be reimported. Allow disabling analysis independently
of recording. Stop reads, cancel work and invalidate outstanding callbacks on disable.

Keep health information out of diagnostics, analytics, cloud sync, sharing, ride files and
support bundles. Audit [privacy policy](../../ios-app/PRIVACY_POLICY.md), [App Store disclosures](../app-store-privacy-disclosures.md),
purpose strings, localization and accessibility alongside implementation. Research data
collection requires separate consent and a separate process.

## 5. Estimate from naturally occurring effort

Build a deterministic Swift module with no HealthKit or UI dependency. Its inputs are
typed time intervals, source information, pauses, validated personal inputs and an immutable
method configuration. Its output is a decision with reason codes, contributing IDs, evidence
dates and, only when accepted, an estimate and uncertainty in mL/kg/min.

### Extract usable intervals

- Normalize timestamps, units and duration. Inspect [condensed and series samples](https://developer.apple.com/documentation/healthkit/accessing-condensed-workout-samples).
  Expand recoverable series and preserve interval semantics. An aggregate covering a minute
  cannot stand in for sixty independent observations. Fail closed when resolution or source
  identity is inadequate. Confirm actual measured watts on supported setups.
- Split at pauses, long gaps, clock discontinuities, sensor changes and conflicts. Deduplicate
  overlaps within a source. Reject conflicting sources unless a validated selection rule
  resolves them. Keep true zero power distinct from missing data. Exclude coasting, stops,
  surges, clipping, dropouts and implausible spikes.
- Find sustained, naturally steady power intervals using time-weighted variation. Allow for
  the delayed heart-rate response after workload changes. Measure joint coverage, pulse
  settling, variability and drift. Exclude unstable portions. Do not interpolate across gaps,
  select the best-looking peak or ask anyone to hold an effort.
- Save independent, non-overlapping window summaries with duration, normalized power,
  heart-rate response and quality. Cap each ride's influence so a long commute or repeated
  overlapping windows cannot dominate. Preserve rejected reasons for coverage evaluation.

### Fit and update

Start research with a transparent baseline. Fit a robust relationship between steady
watts/kg and heart rate across distinct effort levels from recent rides. Compare features
such as the rider's median observed heart rate, corresponding power and within-rider slope
over a well-supported range. Avoid a universal heart-rate target. Treat a narrow range as
insufficient. Include age only if it improves prediction in development validation. Learn the mapping to measured cycling VO₂ max
on the development cohort. Compare against simpler profile-only and single-ride baselines.
Do not treat oxygen cost at a given workload, a short power peak, or a controlled test
equation applied to arbitrary segments as VO₂ max.

Let T be the qualifying ride end, clipped at handoff for continuations (section 2).
For each newly eligible ride, select only compatible evidence available
from rides ending by T within the rolling horizon. Require a usable contribution from this
ride, adequate independent rides and effort spread, agreement between days, supported
input ranges and a sufficiently narrow validated prediction interval. Abstain on unstable
fits, extrapolation or conflicting evidence. Use T as the update time.
Publish at most one result per logical ride. Apply a validated minimum update interval to
avoid a stream of correlated estimates. Reprocessing, aging evidence and a model upgrade
alone never generate a new point. Show a change in trend only above measured repeatability noise.

Version the eligible population and hardware, mass freshness, sample resolution, alignment,
gap and drift tolerances, window lengths, minimum rides and spread, recency, update interval,
coefficients, uncertainty and abstention rules together. Determine values on development
data and freeze the configuration before evaluating held-out riders. Ship no guessed defaults.
Keep incompatible model versions separate in trend history.

## 6. Evidence required before release

The lab comparison is a research activity for consenting participants. It is never a
calibration step for a Bicino user. Separate engineering correctness, fitness accuracy and
Apple Health behavior in the release record.

| Stage | Evidence and decision |
| --- | --- |
| A. Data feasibility | On paired devices compare saved and synced samples against independent timestamped sensor recordings. Check source attribution, pauses, clock offsets, timing error, series fidelity, dropouts and delay by OS, sensor and recording path. If the required resolution is lost, stop that path and investigate capture inside ordinary recording. |
| B. Deterministic replay | Use synthetic fixtures and an independent reference implementation for interval selection, features, units, decisions and uncertainty. Test invariance to query order, chunking, duplicates and relaunch. Verify no result on missing or unsupported data. Keep synthetic samples out of personal Health stores. |
| C. Research and validation | Compare the frozen method against cycling cardiopulmonary exercise testing (CPET) with measured respiratory gases. Require accuracy, repeatability, coverage and subgroup criteria to pass together. |
| D. On-device pilot | In a consenting development cohort compute silently with export disabled. Compare on-device results to replay, measure latency and battery cost, inspect missed and false updates, then evaluate rider comprehension. Confirm no extra actions and no workout regressions. |
| E. Release | Enable local estimates only for validated configurations. Separately qualify the real-device export behavior in section 7 before exposing its switch. |

### Study design and decision rule

1. Recruit across age, sex, fitness, riding habits, devices and sensor types. Include short
   commutes, hills, stop-start traffic, long steady rides and intervals. Follow normal riding
   patterns without prescribing segments. Include rides that yield no usable windows.
   Record potential confounders such as heat, fatigue, altitude and medication effects in
   the study. Don't infer them from sensors that cannot observe them. Specifically evaluate
   systematic error in riders with [heart-rate-limiting conditions or medications](https://support.apple.com/en-gb/108790).
   Stable readings can still be biased. Explain possible overestimation on the Fitness screen
   and before sharing. If this group fails safety or accuracy limits and the method cannot
   distinguish it without extra rider input, hold that method from display and export.
2. Predefine the reference protocol, valid maximal effort criteria, mass measurement, timing
   relative to the riding period and repeat visits. Pair the estimate available at each
   cutoff with a close-in-time cycling CPET. Exclude the reference session from input.
   Repeat measurements in stable riders and follow riders whose fitness changes. Apple
   Watch estimates and other consumer scores are never labels.
3. Split by rider before fitting. Keep every ride and visit from one rider in one partition.
   Tune and calibrate uncertainty on development data only. Reserve a prospective evaluation
   with unseen riders and representative devices. Use chronological replay without future
   inputs. Account for repeated observations and shared rolling evidence in confidence intervals.
4. Before examining holdout outcomes, register sample size and precision targets, numeric
   pass limits, subgroup minimums and a failure policy with the study lead. Report signed
   bias, mean absolute error, limits of agreement, uncertainty calibration, within-rider
   repeatability, false changes and sensitivity to real changes. Report results by subgroup,
   hardware and ride conditions with rider-level confidence intervals.
5. Report both the fraction of **all** Bicino riders and rides reached and the fraction
   among supported sensor setups. Include time and rides to first estimate, update frequency,
   stale histories and rejection reasons. Gate estimator coverage on the prespecified
   supported-sensor cohort, including unsuccessful rides. Report all-rider reach separately
   to prioritize wider support and scope launch claims. Require the prespecified bounds to pass. Narrow unsupported claims
   or revise and test on a fresh holdout after failure. Archive the version, aggregate report,
   limitations and go/no-go decision without identifiable records.

## 7. Optional Apple Health Cardio Fitness export

Add **Save cycling VO₂ max to Apple Health** in Settings, off by default.
“Add new cycling fitness estimates to your Cardio Fitness history.”
Request share access to [`HKQuantityTypeIdentifier.vo2Max`](https://developer.apple.com/documentation/healthkit/hkquantitytypeidentifier/vo2max)
only when enabled. Keep local results available with sharing off or denied. The iPhone is
the sole writer. Never edit Apple Watch samples or change the rider's source priorities.

- Write one discrete `HKQuantitySample` per accepted new update with the frozen value in
  mL/kg/min and both dates at T from section 5. Use `HKMetadataKeyVO2MaxTestType`
  matching the validated method. Require evidence that the specific protocol fits
  [`predictionSubMaxExercise`](https://developer.apple.com/documentation/healthkit/hkvo2maxtesttype/predictionsubmaxexercise)
  before using that value. If no type describes the method, keep export disabled.
  Include method version and opaque result identity, never raw inputs.
- Persist an activation time and consent generation. Only rides starting after activation
  with authorization still in force at acceptance and submission may export. Never backfill
  on opt-in, reauthorization, reinstall, model change or late delivery of an older ride.
  Turning off or observing revoked access cancels unsent work and invalidates its generation.
  Require fresh opt-in after revocation. An in-flight save can finish.
  Existing entries remain in Health. Keep use of earlier evidence for new estimates clear.
- Persist a unique result and pending intent atomically. Freeze payload, date,
  [sync identifier](https://developer.apple.com/documentation/healthkit/hkmetadatakeysyncidentifier)
  `LetItRide.BikeComputer.vo2max.<canonicalSessionID>` and sync version 1. Serialize submission.
  Recheck consent, result validity and sharing status just before saving. Persist in-flight
  state before the call. Record success durably. Never increment the version to force a retry.
- Retry only unsubmitted work or a failure known to preclude commit with the same identity
  and payload. Treat interrupted in-flight writes without a durable success receipt as
  uncertain. Never query VO₂ max for reconciliation, request VO₂ max read access or resend
  an uncertain write. Preserve the receipt or uncertainty marker across restarts. Never
  recreate a rider-deleted sample. Keep future updates independent and show status in Settings.
- On a real iPhone verify date, units, value, Bicino attribution in **Health → Heart →
  Cardio Fitness**, metadata and coexistence with Apple Watch readings. Confine same-version
  replay and any metadata read-back to a separately authorized test harness.
  Exercise denial, revocation, lock, process death before and after commit, toggle races,
  deletion and reinstall. A successful API callback alone cannot prove chart behavior.
  See [Health data sources](https://support.apple.com/en-us/108779).

## 8. Delivery sequence

Each change should leave ordinary workouts usable with analysis entirely disabled.

1. **Characterize ordinary recordings.** Add development-only inspection and synthetic
   fixtures. Produce a supported-path matrix from stage A, including Watch-only sync,
   mirrored rides, phone ownership and continuation. Measure the no-power population.
2. **Build the reader and local pipeline.** Enable [HealthKit Background Delivery](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.healthkit.background-delivery)
   in both iPhone entitlement files (`BikeComputer.entitlements` and `BikeComputerSocial.entitlements`)
   and their provisioning profiles. Check signed builds and extend the
   [release asset tests](../../ios-app/scripts/tests/test_workout_release_assets.py).
   Cover read and write purpose strings for the feature in `Info.plist`, `Info-Development.plist`,
   `Info.plist.template` and `InfoPlist.xcstrings` as each permission ships.
   On physical devices verify a delayed Watch save with the phone app suspended and on
   a system background launch. Also verify catch-up with background delivery unavailable.
   Implement optional permissions, identity, anchored catch-up, protected storage,
   invalidation and deletion. Use a fake clock and store to exercise delayed quantities,
   duplicate delivery, lost anchors, restarts, locked storage, input freshness, birthdays,
   unit conversion and consent changes.
   Extend recorder, mirror and coordinator tests. Assert unchanged start and save behavior.
3. **Develop and validate the estimator.** Implement the pure module, replay suite and
   research evaluation. Register sources and checks in [Swift sources](../../tools/development/swift-sources.json)
   and [check selection](../../tools/development/checks.json) where applicable. Keep the
   pilot in Development builds and verify Production cannot publish unvalidated estimates.
   Complete stages B–D and attach the aggregate decision to the feature issue.
4. **Show validated results.** Add the persistent Fitness screen, history, explanations,
   privacy updates and accessibility tests. Verify on phone and Watch that start, pause,
   save, discard, recovery and offline sync take the same rider actions as before, including
   when all optional access is declined. Measure the time from save to visible update.
5. **Enable opt-in export separately.** Implement the durable writer, crash tests and
   physical chart checks. Release only after stage E. Allow disabling export independently.
   On rollback stop new estimates or writes as affected, cancel queued work and preserve
   normal recording and already saved Health history.
6. **Broaden coverage.** In parallel with the first study, investigate normal rides without
   a power meter. Compare a separately trained model using available heart rate, speed
   and elevation with the same reference and a simple baseline. Examine wind, grade error,
   drafting, e-assist, terrain and coasting. Never silently substitute guessed watts.
   Require independent gates for that method, any future phone power path and indoor
   recordings. Keep the same automatic experience and disclose which method produced
   each result. If accuracy or coverage falls short, continue to abstain.

Feature #1027 stays open through implementation and verification. Merging this plan
enables no estimation, additional Health access or export.
