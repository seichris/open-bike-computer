# Guided cycling VO2max estimate: implementation plan

Status: proposal, 2026-12-07. Based on `main` at
`3962390250ada054efed93a4b94db297cf1fa65c`. No experiment described here has
run. No protocol coefficient, threshold, or physiological claim in this
document has been validated by Bicino. Numbers marked **provisional** are
engineering placeholders that the named validation gates must confirm or
replace before any public release.

Tracks [feature issue #1027](https://github.com/seichris/open-bike-computer/issues/1027).

This plan follows [AGENTS.md](../../AGENTS.md) and the
[review policy](../../REVIEW.md). The feature touches Health data, so every PR
in the sequence is at least medium risk, and the export PR is high risk under
the REVIEW.md classification.

## 1. Product scope

Bicino adds a guided, indoor, submaximal cycling fitness test. The rider
mounts their bike on a trainer, follows a two-stage protocol on Apple Watch,
and receives an estimate of maximal oxygen uptake (VO2max) with full
provenance. The candidate protocol is the revised Ekblom–Bak two-stage
submaximal test (section 5). The estimate is presented as a fitness estimate,
never as a medical or clinical measurement.

In scope for phase 1:

- One guided indoor test type, Watch-owned recording, iPhone mirror
  presentation, on-device calculation, and a local result history.
- A constrained, explicitly verified trainer and sensor setup (section 3.1).
- Instructions for the rider to set trainer resistance manually, confirmed by
  measured power. Bicino does not command the trainer.
- An opt-in, default-off export of the result to Apple Health (section 7).

Out of scope for phase 1:

- Any ESP32 bike-computer requirement or firmware change. The test works with
  Watch and iPhone alone. Showing test cues on the handlebar device is a
  possible later follow-up, not a dependency.
- Trainer control (FTMS/ERG). Phase 1 only tells the rider what resistance to
  reach and verifies it from measured power.
- Passive VO2max estimation from ordinary rides. That is a separate roadmap
  phase (section 8) with its own validation.
- Clinical accuracy claims, medical screening, or training prescriptions.

## 2. Current system, verified at the base commit

The plan builds on the existing single-owner recording architecture and does
not change its ownership rules.

- Apple Watch is the sole owner and writer of the workout it records. The
  iPhone mirror has no builder or Health write path
  ([docs/iphone-owned-workouts.md](../iphone-owned-workouts.md),
  [WorkoutMirrorManager.swift](../../ios-app/BikeComputer/BikeComputer/Managers/WorkoutMirrorManager.swift)).
- The Watch recorder currently accepts only outdoor cycling. Both the start
  path and the recovery path assert `activityType == .cycling` and
  `locationType == .outdoor`
  ([WatchWorkoutManager.swift](../../ios-app/BikeComputer/BikeComputerWatch/Managers/WatchWorkoutManager.swift),
  `startOutdoorCyclingWorkout` around lines 1964–1978 and the recovery check
  around line 1311 at the base commit).
- The live builder already collects heart rate, active energy, cycling
  distance, cycling speed, cycling power, and cycling cadence through
  `HKLiveWorkoutDataSource`, and reads them back as statistics callbacks
  (`quantityIdentifiers` around line 7157 and the statistics switch around
  lines 4850–4911 of
  [WatchWorkoutManager.swift](../../ios-app/BikeComputer/BikeComputerWatch/Managers/WatchWorkoutManager.swift)).
  Apple documents the collected-type contract at
  [HKLiveWorkoutDataSource.typesToCollect](https://developer.apple.com/documentation/healthkit/hkliveworkoutdatasource/typestocollect).
- Every saved workout carries a persisted identity:
  `HKMetadataKeyExternalUUID`, sync identifier
  `LetItRide.BikeComputer.workout.<sessionID>`, and sync version 1
  (`workoutIdentityMetadata` around line 7211). The iPhone already locates
  the saved Watch workout in Fitness with exactly this predicate plus a
  source-bundle filter (`savedWorkoutInFitness` in
  [WorkoutMirrorManager.swift](../../ios-app/BikeComputer/BikeComputer/Managers/WorkoutMirrorManager.swift)
  around lines 546–587). Apple documents the keys at
  [HKMetadataKeySyncIdentifier](https://developer.apple.com/documentation/healthkit/hkmetadatakeysyncidentifier)
  and
  [HKMetadataKeySyncVersion](https://developer.apple.com/documentation/healthkit/hkmetadatakeysyncversion).
- Mirrored live data is a summary-only snapshot (schema 1.7 envelope in
  [WorkoutContract.swift](../../ios-app/BikeComputer/WorkoutShared/WorkoutContract.swift)).
  Snapshots carry most-recent values and running statistics, never a sample
  time series. HealthKit is the candidate source for persisted samples associated with the
  saved workout. Confirm coverage and sensor provenance on hardware, and
  handle the condensed storage format Apple describes in
  [Accessing condensed workout samples](https://developer.apple.com/documentation/healthkit/accessing-condensed-workout-samples).
- External cadence and power sensors are paired to the Watch at the OS level.
  Bicino already tracks their live presence with freshness windows of 5 and
  10 seconds
  ([WatchCyclingSensorObservation.swift](../../ios-app/BikeComputer/WorkoutShared/WatchCyclingSensorObservation.swift)).
- Bicino has a display-only fallback maximum heart rate of 190 bpm
  (`defaultMaximumHeartRateBPM` in
  [WorkoutHeartRateZones.swift](../../ios-app/BikeComputer/WorkoutShared/WorkoutHeartRateZones.swift)).
  Section 5.4 excludes this value, or any configured zone ceiling, from
  entering the estimate.
- Recording ownership and recovery are persisted
  (`WorkoutRecording/owner-v1.json` in
  [WorkoutRecordingStore.swift](../../ios-app/BikeComputer/BikeComputer/Managers/WorkoutRecordingStore.swift),
  Watch recovery files in
  [WatchWorkoutRecoveryStore.swift](../../ios-app/BikeComputer/BikeComputerWatch/Managers/WatchWorkoutRecoveryStore.swift)).
- There is no VO2max code anywhere in the app today (verified by search at
  the base commit), and the App Store privacy answer for Health data is
  currently "not collected" because the app does not send this data to
  Bicino or third-party servers
  ([docs/app-store-privacy-disclosures.md](../app-store-privacy-disclosures.md)).
  Calculation and app storage stay on device. Apple manages any syncing of
  HealthKit records.

## 3. Rider flows

### 3.1 Prerequisites and the supported hardware matrix

Phase 1 supports only a constrained setup that the app can verify:

- Apple Watch on a supported watchOS with Bicino installed and Health
  recording set up (the existing Watch setup flow).
- A bicycle on a stationary trainer.
- A power source paired to the Watch: a crank or pedal power meter, or a
  direct-drive smart trainer that broadcasts cycling power over Bluetooth.
- A cadence source paired to the Watch: most power meters and smart trainers
  broadcast cadence, otherwise a separate cadence sensor is required. The
  protocol is cadence-anchored (60 rpm), so the test refuses to start without
  live cadence (section 5.4).
- Heart rate from the Watch itself or a paired chest strap.

The exact tested device matrix (Watch models and OS versions, specific
trainers and power meters, specific straps) is an output of validation gate
V1 (section 6), recorded the same way other hardware acceptance is recorded
in this repository. Until a combination is on that list it is unsupported,
and the preflight says so instead of letting the rider run an unverifiable
test. Wheel-on trainers at very low workloads are a known risk: the first
Ekblom–Bak stage is a low work rate (section 5.2), and drivetrain losses,
flywheel inertia, and calibration error are proportionally largest there.
Gate V1 must measure each supported trainer at the low stage before it joins
the matrix.

### 3.2 Onboarding and calibration (first run)

A one-time setup flow on iPhone, re-entered whenever an input becomes
invalid:

1. Explain what the test is, what it estimates, what it needs, and what the
   result can and cannot say. Plain fitness-estimate language.
2. Hardware inventory: confirm trainer and sensors, check them against the
   supported matrix. Confirm trainer calibration per the vendor's
   procedure and identify the approved power-source profile.
3. Personal inputs, collecting only what the model needs: sex as used by the
   published model, age at the test date (manual entry or optional
   HealthKit read), and body mass. Persist age at test time instead of full
   birth date. Body mass prefers the latest HealthKit sample on or before
   the test date. If the sample is missing or older than the staleness threshold
   (**provisional: 90 days**), the flow asks the rider to confirm or enter a
   current value and stores the chosen value, its source, and its date with
   the test. There is no silent default body mass.
4. Trainer familiarization: the rider pedals at 60 rpm and practices reaching
   a displayed power target by changing resistance or gears. This step also
   exercises the sensor path end to end.

### 3.3 Preflight (before every test)

On the Watch, immediately before the timed stages. Check compatibility and
personal inputs before reserving the recorder. Live readings require a
Watch-owned indoor session with its builder running. If preflight does
not pass, the rider can end the preparation session or save it to Fitness
as indoor cycling without a test result.

- Live sensor check: power present and nonzero while pedaling, cadence
  present and steady near 60 rpm, heart rate present. Reuses the statistics
  path that the recorder already consumes and the freshness rules from
  [WatchCyclingSensorObservation.swift](../../ios-app/BikeComputer/WorkoutShared/WatchCyclingSensorObservation.swift).
- Before starting, the iPhone derives age from authorized HealthKit date
  of birth for this test or asks the rider to confirm their current age.
  Persist only the confirmed age in the test snapshot. Recheck body mass,
  equation applicability (section 5.3), and the selected workload
  (section 5.5). The Watch must have the current, acknowledged setup
  snapshot before timing begins.
- Readiness instructions from the test manual: the GIH manual prescribes
  pre-test conditions, including restrictions on recent vigorous activity.
  Write rider-facing guidance based on the
  [investigators' test manual](https://www.gih.se/download/18.119eb01e1840e0d095c7e247/1668767533053/Test_Manual_EBtest_eng_electr_upd20171115.pdf)
  during implementation.
- A "begin" confirmation that states the rider controls resistance manually
  and can stop at any time.

Preflight failures are specific and actionable: "No cadence. Pair a cadence
sensor in Watch Settings, then return here", not a generic error.

### 3.4 Guided stages: Watch owns cues, iPhone presents

The Watch owns the session, the recording, every stage decision, and every
cue (display, haptic, optional sound), exactly as it owns ordinary rides
today. The iPhone shows a mirrored, read-only guided view through the
existing snapshot path and offers no stage controls in phase 1. Losing the
mirror never affects the test, matching the existing rule that losing the
mirror is not a workout event.

The session is a Watch-owned `HKWorkoutSession` with `activityType =
.cycling` and `locationType = .indoor`. This is the first indoor session in
the app, so the current outdoor asserts in `WatchWorkoutManager` become an
explicit session-kind decision (outdoor ride or guided indoor test) instead
of being loosened. Indoor tests skip the route builder and GPS entirely.

Stage sequence (details and exact numbers in section 5):

1. Finish calibration and familiarization, then have the rider rest before
   starting the timed stages. The protocol reviewer sets and validates the
   rest procedure for the approved trainer profile.
2. Stage 1: four minutes at the standard low work rate, 60 rpm. The Watch
   shows target and measured power, cadence, HR, and time remaining. Score
   only the four scheduled HR observations in the final minute.
3. Cue the higher work rate at Stage 1 `4:00`, which is also Stage 2
   `0:00`. Keep the Stage 2 timer running during the resistance change.
   Record the ramp and exclude only the profile's bounded ramp interval
   from Stage 2 steady-power checks. Delayed settling or an interruption
   invalidates the test.
4. Stage 2: four minutes at the selected work rate, 60 rpm. Prompt for Borg
   perceived exertion (RPE) during the second minute and at the end. The
   first Bicino variant accepts a completed, stable stage only when it met
   the supported protocol. Stop an invalid attempt and offer a new test at
   a suitable workload on a later occasion. Do not splice a workload
   adjustment or restart into the scored stages. This guided variant requires
   validation alongside the hardware and calculation.
5. Prompt for cool-down. Finish recording through the existing save path.
   Show "Analyzing on iPhone" once a completed test has been saved.

Use the Watch's monotonic clock to time both stages. Persist their absolute
HealthKit timestamps alongside the elapsed offsets, including Stage 2
`4:00` as the test end. The earlier preparation and later cool-down remain
outside all scoring windows. Reject a clock discontinuity that cannot be
reconciled. Every stage transition gets a distinct haptic. The rider never
needs to look at the iPhone during the timed test.

### 3.5 Failure states

The Watch explains what happened and what the rider can change. An invalid
attempt can still be saved as indoor cycling without a test result or
discarded by the rider.

| Condition | Detection | Behavior |
| --- | --- | --- |
| Power or cadence dropout, or source change | Live freshness and workout sample gaps | Show which signal was lost. Invalidate if the required coverage or source identity fails. Keep recording until the rider ends the workout. |
| Cadence or power out of band | Work-rate and cadence coverage, including during the scoring window | Cue the rider. If the protocol's limits fail, finish without an estimate and explain how to retry. |
| Missing scheduled heart rate | Workout-scoped sample extraction | Keep the scheduled windows fixed. If any observation cannot be matched within the validated tolerance, produce no result. |
| Excessive effort or rider decides to stop | RPE prompt or explicit stop | End guidance. Show a stop message and produce no result. |
| Pause or interruption | Watch workout and stage journal | Invalidate the attempt, with the option to save or discard the workout. |
| Watch app crash or reboot mid-test | Existing recovery identity and stage journal | Reconcile the workout through existing recovery. An interrupted active stage remains invalid across restarts. |
| iPhone mirror lost | Existing mirror handling | The Watch continues. The iPhone shows reconnect status when available. |
| Another workout displaces this session | Existing displacement handling | End guidance and withhold the estimate. |
| Save fails or its outcome is unknown | Existing finalization retry and reconciliation | Wait for a confirmed save before scoring. A definitive failure or discard produces no result. |
| Delayed HealthKit sync or read access unavailable | iPhone query and completeness checks | Show pending status or offer Health access help. An empty query cannot identify the cause. |

### 3.6 Result screen

The Watch shows completion or the failure reason. The iPhone result includes:

- The estimate in mL/kg/min, labeled as an estimate of aerobic fitness from
  a submaximal test, with explicit uncertainty language. No clinical claims,
  no training prescriptions in phase 1.
- Provenance, always visible: protocol name and version, model version, both
  work rates as measured (stage power averages), both final-minute heart
  rates, cadence and coverage quality, body mass value with source and date,
  age and sex used, Watch and app versions, and whether the backing workout
  saved to Fitness.
- The result is stored locally on iPhone (section 4.3) and shown in a local
  history. Local availability never depends on HealthKit write access, and
  export is a separate opt-in (section 7).
- An invalid test shows the specific reason and what to change next time
  instead of a number.

## 4. State, persistence, and sync semantics

### 4.1 The stage ledger

Persist a per-test stage ledger beside the existing
[Watch recovery record](../../ios-app/BikeComputer/BikeComputerWatch/Managers/WatchWorkoutRecoveryStore.swift):
the workout session identity, protocol and profile versions, stage
boundaries, RPE and invalidation events, and the minimal inputs needed to
reproduce the result. Reuse the journal's atomic writes and data protection.
Freeze the acknowledged setup by value when Stage 1 starts. Later changes
to weight, permissions, trainer settings, or age cannot alter the frozen
inputs. The ledger owns the test windows. Persisted workout-associated
samples own the scoring data. Live builder statistics power the Watch
cues and can invalidate an attempt.

On iPhone, match a completed ledger to a single saved indoor cycling
workout from Bicino's Watch target using the established workout keys.
Query its associated heart rate, power and cadence using the workout
predicate. Expand quantity series when necessary. Deduplicate by sample or
series identity and normalize timestamps into the fixed test windows.
Respect interval samples, avoid forward-filling gaps, and reject ambiguous
or changing sources. Match four distinct HR observations per stage using
the approved timestamp tolerance and a deterministic tie-breaker. A
reading after a stage boundary cannot fill the previous stage's `4:00`
slot. Apply the work-rate and cadence checks to the same workout. Freeze the canonical input snapshot for a qualified
result. Additional identical observations or late duplicate delivery must
leave the result stable.

V1 must prove the saved data can support the exact windows, provenance and
coverage needed for this path. If it cannot, first evaluate explicitly
captured, deduplicated Watch samples with enough source and timestamp
evidence. Validate that alternative on the same hardware before adopting
it. Otherwise keep the hardware combination unsupported.

### 4.2 Ownership, pauses, interruption, recovery, discard

- One owner: the test is always Watch-owned. The guided test does not add a
  phone-owned variant, does not change
  [WorkoutRecordingOwnership.swift](../../ios-app/BikeComputer/WorkoutShared/WorkoutRecordingOwnership.swift)
  semantics. Keep the guided indoor session kind through save and
  recovery, even when the attempt is invalid. The iPhone can mirror it,
  with Continue on iPhone disabled. Suppress outdoor ride automation,
  route handling and ESP32 relay for this session kind. Preserve the
  existing outdoor controls and behavior.
- Pauses map to the existing pause machinery and invalidate the running
  attempt (section 3.5). The ledger records the pause so recovery cannot
  resurrect it.
- Persist the session kind with the Watch recovery identity before
  collection. Existing records without a kind decode as outdoor rides.
  At recovery, check the persisted kind against the native cycling
  configuration and validated session identity. An indoor session with
  that identity can still follow ordinary save or discard when the stage
  ledger is missing, corrupt, or mismatched. The attempt is ineligible
  for scoring in those cases. Keep the existing reconciliation-only
  rules for an uncertain HealthKit commit.
- Discard behaves like today: discarding the workout also voids the test
  and its pending result. The ledger keeps the tombstone so a late mirror
  snapshot cannot recreate the result.

### 4.3 Transfer to iPhone, late sync, duplicates, out-of-order events

- Use a versioned setup message over the paired WatchConnectivity link.
  The iPhone sends the current test setup (confirmed age, equation group,
  body mass with date and source, trainer profile, workload and protocol
  version). Require the Watch's acknowledgment of that exact revision
  and a capability exchange before allowing the Watch to launch a test.
  Scope the setup and acknowledgment to the current pairing and attempt.
  Refuse stale, replayed, or incompatible setup and keep ordinary rides
  available. After launch, loss of mirroring cannot change the setup.
- Live stage presentation uses an optional addition to the existing
  [snapshot envelope](../../ios-app/BikeComputer/WorkoutShared/WorkoutContract.swift).
  Check the session kind at ownership, control and relay boundaries.
  Test both unsupported-peer directions, including iPhone continuation
  and direct Watch entry points.
- The completed ledger transfers to iPhone durably (WatchConnectivity
  transfer with retry), keyed by the workout session UUID. The iPhone result
  store is idempotent on that UUID. Persist completed result history in
  protected Application Support outside the backup-excluded recorder
  directory. Include it in OS-managed backup and restore,
  with a rider-facing history deletion action. Keep temporary ledgers,
  pending input, delete tombstones and the Health export outbox outside
  the history store. Restored results are read-only history for export
  eligibility. Track monotonically increasing ledger revisions per attempt.
  Replays and out-of-order arrivals cannot duplicate or overwrite a result. Test migration and restore with Health export off
  and confirm that neither a restored result nor a replayed old ledger
  starts a write.
- Wait for the Watch's terminal saved outcome and the matching HealthKit
  workout and associated samples. Add an indoor lookup that returns the
  workout object and requires the expected Watch source, indoor metadata
  and session keys. Reuse the identity and source filters from
  `savedWorkoutInFitness` and preserve its existing callers. Use a durable
  pending status, bounded retries on relevant updates and app activation, and
  explicit retry after resolving permissions. An empty or partial query
  does not mark the test failed or trigger an export.
- Add iPhone read authorization for the workout, workout-linked heart rate,
  cycling power and cadence as part of feature setup. Ask for these reads
  separately from opt-in VO₂ max sharing. If scoring inputs remain
  unavailable, show pending or an actionable unavailable state.
- Require acknowledgments after iPhone persistence. Apply terminal discard
  tombstones before accepting any late revision. Missing or inconsistent
  ledger/workout identity blocks result creation. Test the cases where
  terminal state, ledger, workout, and its samples arrive in different
  orders.

## 5. Candidate protocol: the revised Ekblom–Bak test

### 5.1 Why a guided protocol

A submaximal estimate is only as good as protocol adherence: fixed cadence,
fixed stage durations, a steady-state heart rate averaged over a defined
window, and a known work rate. Unguided riders do not produce these
conditions reliably. A guided test lets the app verify every condition the
published model assumes, refuse to compute when a condition fails, and
record exactly what was measured. That verifiability, not convenience, is
the reason to build guidance before building any passive estimation.

### 5.2 Protocol description from the primary sources

The revised Ekblom–Bak protocol uses two consecutive four-minute work rates
at 60 rpm. The published low stage used 0.5 kp, approximately 30 W on the
mechanically braked Monark 828E. The electronic-ergometer manual proposes
source-specific higher work rates and model inputs. Its table distinguishes
flywheel power from pedal power. Neither its proposed electronic mapping nor
an unadjusted smart-trainer watt reading has demonstrated equivalence to the
original protocol. Use the candidate mapping only in an approved hardware
profile with a measured reference, explicitly validated for both stages.

For each stage the published HR mean uses four observations at 3:15, 3:30,
3:45 and 4:00. The trainer profile defines how measured watts map to the
paper's work-rate terms. Compute `deltaHR = HR_high - HR_low` and evaluate
the selected sex-specific published equation with age in years, the
`deltaHR / deltaPO` term, the separate `deltaPO` term, and low-stage HR.
Follow the manual's source-specific factor table and rounding convention.
Exponentiate the predicted natural log to obtain L/min, then multiply by
1,000 and divide by mass in kg to obtain mL/kg/min. Round only for display
after applying the protocol's prescribed intermediate rounding.

The 2016 model and its cross-validation group used mechanically braked cycle
ergometry for the submaximal test, with respiratory-gas VO₂ max measured on
a **treadmill**. GIH's electronic-ergometer manual explicitly states that
validation on electronically braked ergometers has not been performed.
The plan therefore treats a smart trainer and cycling CPET as transfers
that Bicino must validate before release. The candidate can fail either
gate. A recalibrated protocol or different estimator needs a new version
and an independent holdout before use.
[Björkman et al.](https://link.springer.com/article/10.1007/s00421-016-3412-0)
· [Investigators' manual](https://www.gih.se/download/18.119eb01e1840e0d095c7e247/1668767533053/Test_Manual_EBtest_eng_electr_upd20171115.pdf)

PR 1 will transcribe the coefficients and work-rate table into one
versioned source file with citations. Independently calculate reference
vectors for both equations, conversions, rounding, and each supported
power measurement point. Compare to the investigators' calculator if
available.

### 5.3 Applicability contract

The estimate is offered only inside the population and conditions the model
was built for, taken from the paper and manual during transcription:

- Follow the manual's supported age and result ranges for each published
  equation. Let the rider decline the model input. Withhold the estimate
  when none of the validated choices applies.
- Heart-rate response not artificially constrained (the manual lists
  conditions such as heart-rate-limiting medication under which the test is
  not interpretable). Bicino does not collect medical conditions. Instead
  the onboarding and the result screen state the published limitations, and
  the rider self-screens.
- Work rates, cadence, and heart-rate windows within the manual's bounds.

Out-of-contract tests show "no estimate" with the reason. The contract
check is a pure function in the shared module with exhaustive tests.

### 5.4 Sensor fidelity requirements

- Cadence: a real cadence source is required. The stage is valid only when
  cadence stays inside the band (**provisional: 55–65 rpm**) for at least
  the coverage fraction (**provisional: 90 % of the stage, 100 % of the
  final minute within a wider band**). Watch arm-motion inference is not an
  accepted cadence source for the test.
- Power: the stage work rate is the measured stage average, and it must sit
  inside the tolerance around the protocol target (**provisional: ±5 %**).
  Require stable power within each scoring window as well as an acceptable
  mean. The model uses the approved profile's work-rate mapping, with
  measured watts used to prove adherence.
- Heart rate: the final-minute average needs minimum sample coverage
  at all four scheduled observations, matched within a tolerance fixed in
  V1. Qualify the Watch optical sensor and each supported chest strap
  separately.
- The estimate uses the actual approved profile and measured samples in
  the saved workout. Live statistics provide signal availability and cues.
  Check the rider-confirmed trainer profile against post-save sample
  provenance that the pilot has verified, such as relevant device and
  source fields. If the saved or explicitly captured data cannot establish
  a required measurement point or source, withhold the estimate. The
  ledger keeps identity, profile and boundary metadata. The Bicino 190 bpm
  display default and configured zone ceiling play no role in scoring.

All provisional numbers above are placeholders to make the engineering
testable. Gate V1 and the pilot set the release values, and the distinction
between published protocol requirements (from the manual) and Bicino's own
adherence thresholds stays explicit in the implementation table.

### 5.5 Safety framing

Explain that the test uses submaximal workloads and provide a clear stop
control. On the iPhone, use the approved trainer profile and the manual's table to
propose an initial higher workload from the selected equation's group and
a rider-confirmed activity category. Show the target in measured watts for
the approved measurement point. Transfer the rider-confirmed profile,
workload, age and protocol version to the Watch for preflight. Use recent
practice on that setup, when available, to choose among only the profile's
supported workloads. Retain the selected target and completed RPE with the
attempt. The activity category is setup input, with no reason to keep it
in the result history.

The investigators use age-specific heart-rate target ranges to choose the
higher work rate and perceived effort to adjust or terminate. Keep the
target range distinct from termination. For Bicino's fixed-stage
adaptation, an effort outside the approved scoring range ends the test
without a result. An RPE of 17 or higher terminates under the manual's
rule. An easy effort can suggest a higher approved workload for a
separate test. An excessive effort can suggest a lower one on another
occasion. Omit the suggestion if there is no qualified workload in that
direction. The exercise-testing lead must confirm this selection and retry
rule. V1 qualifies the workload table on each setup, and V2 validates
completion and usability as well as estimation error.

### 5.6 Research comparators, not product defaults

Five-minute maximal power tests can also predict VO2max
([PubMed 34225254](https://pubmed.ncbi.nlm.nih.gov/34225254/)), but an
independent evaluation reported a mean underestimate of 6.6 mL/kg/min
([PubMed 38569579](https://pubmed.ncbi.nlm.nih.gov/38569579/)), and a
maximal effort is a different safety and usability proposition. The pilot
may include a five-minute test arm as a research comparator. It is not a
production default and this plan ships no maximal test.

### 5.7 No synthetic data in real Health history

Development and testing replay fixtures through the shared module and a
debug-only harness. Writing synthetic or debug workouts, heart-rate series,
or VO2max samples into a real Health store is not a routine test procedure.
Device tests that must touch HealthKit run on dedicated test devices or
simulators, and anything written during an authorized device test is
deleted by the test procedure.

## 6. Validation gates

Progression is strictly ordered. A later gate never starts before the
earlier gate is recorded, and no gate is waived by a green build (the
repository already distinguishes builds from physical acceptance).

### Gate V0: reference fixtures and replay

- Transcribed coefficient and table file reviewed against the primary
  sources by two people.
- Fixture tests reproduce independently calculated reference values within
  a specified floating-point tolerance and cover
  boundary ages, work rates, and heart rates, plus every applicability
  refusal.
- A replay harness feeds recorded sensor streams (synthetic and
  consented-donor streams stripped of identity) through the stage engine
  and asserts stage decisions, invalidations, and ledger output. No real
  personal records enter Git or fixtures.

### Gate V1: real hardware matrix

On the supported Watch, iPhone, trainer, and sensor combinations:

- Transfer and observability: verify latency and freshness for Watch cues
  and replay saved HealthKit power, cadence and HR after sync. Confirm
  sensor identity, time coverage, each stage boundary, the four scheduled
  observations, recovery of interval or condensed data, and behavior when
  another paired device supplies a competing measurement. Test locked and
  wrist-down devices, delayed sync, missing reads, and both arrival
  orders for metadata and samples.
- Low-workload trainer behavior: measured power at the stage 1 target
  compared against a calibrated reference (for example pedal versus trainer
  cross-measurement), per trainer model and measurement point. Repeat at
  both stages, including the transition. Compare with calibrated reference
  work rates before locking the profile. Exclude unsupported combinations.
- Recovery, interruption, displacement, and save-retry behavior on device,
  per the failure table in section 3.5.
- Output: the published support matrix and the final adherence thresholds
  replacing the provisional numbers.

### Gate V2: pilot against cycling CPET

Before turning on the production result or enabling Health export:

- Preregistered analysis plan (public registry or a committed, timestamped
  protocol document) written before data collection, including every
  numerical tolerance below, set by the named owners **before outcomes are
  inspected**.
- Same-modality criterion: cycling cardiopulmonary exercise testing with
  respiratory gas analysis on a calibrated metabolic cart, not treadmill
  values and not another wearable's estimate.
- Primary analysis: agreement with measured VO2max as mean bias and limits
  of agreement with confidence intervals (Bland–Altman), plus repeatability
  from a test–retest subset.
- Subgroup reporting: sex, age bands, fitness level, and trainer model at
  minimum.
- Data quality and completion: fraction of attempted tests producing a
  valid result, and reasons for invalidation.
- Holdout by rider: any threshold tuned during the pilot is evaluated on
  riders whose data never informed the tuning.
- Stop/go: preregister minimum completion, maximum bias and limits of
  agreement, repeatability, and required coverage of each supported
  population and setup. If a criterion fails, keep the affected scope
  research-only. Narrow scope only on evidence and validate it on an
  untouched holdout. Owners: repository maintainer for release, an
  exercise-testing lead for the protocol and reference testing, and an
  analysis owner for the statistical report (to be assigned during
  implementation).
- Ethics and privacy: informed consent, minimal data collection, separate
  secured storage outside this repository, no identifiable records in Git,
  fixtures, or CI.

A sensible pilot size is on the order of 20–40 riders with a test–retest
subset, as a planning assumption only. The preregistration fixes the real
number from the predeclared tolerances and expected variance taken from the
published studies.

## 7. HealthKit export of the result

### 7.1 Opt-in, separate authorization, separate writer

- Export is off by default. A rider who never touches the toggle gets a
  fully functional local feature.
- Enabling the toggle (iPhone Settings, near the existing Health section of
  [SettingsView.swift](../../ios-app/BikeComputer/BikeComputer/Views/SettingsView.swift))
  triggers a share-authorization request for the VO2max type only. This
  follows the existing pattern of later-optional share types that never
  gate readiness (`laterOptionalTypesToShare` in
  [WatchWorkoutManager.swift](../../ios-app/BikeComputer/BikeComputerWatch/Managers/WatchWorkoutManager.swift)
  and the `canWriteSpeed` gate in
  [WorkoutRuntimeLogic.swift](../../ios-app/BikeComputer/WorkoutShared/WorkoutRuntimeLogic.swift)).
  The standard workout write authorization is untouched.
- Exactly one logical writer: a new iPhone export coordinator owns every
  VO2max write. The Watch never writes VO2max, so there is no cross-device
  writer race. The coordinator serializes on the result store and keeps a
  persisted outbox so retries survive relaunches.

### 7.2 Sample correctness

- Type [HKQuantityTypeIdentifier.vo2Max](https://developer.apple.com/documentation/healthkit/hkquantitytypeidentifier/vo2max.md),
  unit mL/(kg·min). Set both sample dates to the ledger's Stage 2 `4:00`
  instant, so workout cool-down and later sync cannot shift the entry.
- Metadata `HKMetadataKeyVO2MaxTestType` set to
  [HKVO2MaxTestType.predictionSubMaxExercise](https://developer.apple.com/documentation/healthkit/hkvo2maxtesttype/predictionsubmaxexercise),
  and **only** for results genuinely produced by the submaximal guided
  test. No other result source may ever claim this test type.
- Custom provenance metadata: protocol identifier and version, model
  version, and the backing workout session UUID under reverse-DNS keys
  (`org.bicino.vo2max.*`), so a sample is always traceable to its test.
- Idempotency: sync identifier
  `LetItRide.BikeComputer.vo2max.<sessionID>` with
  `HKMetadataKeySyncVersion` starting at 1. Retry with the same identifier,
  version and frozen payload. Verify same-version behavior and
  outcome-unknown writes on real devices. Apple documents higher-version
  replacement. Use it only for an explicitly consented correction to an
  existing sample with verified identity. A model update alone must not
  revise Health history.

### 7.3 Coexistence, permissions, lifecycle

- Bicino's samples contribute alongside Apple Watch's estimates. Apple
  Health allows users to view and prioritize sources. Confirm the chart
  and listed sources on a real iPhone and leave source order under the
  rider's control. [Apple cardio fitness](https://support.apple.com/en-us/108790)
  · [Apple Health data sources](https://support.apple.com/en-us/108779)
- Only eligible tests completed after opt-in and while sharing is authorized
  enter the outbox. Persist an opt-in timestamp. Turning the toggle off
  cancels unstarted entries. Re-enabling starts a fresh consent period. Recheck opt-in and
  share authorization immediately before submitting a save. Explain that a
  save already in flight can finish and existing samples remain in Health.
  Reinstall or replacement begins with fresh opt-in and excludes older
  tests, even if HealthKit or WatchConnectivity replays them.
- Persist export intent before saving. Bind it to the result identifier
  and current opt-in period, and persist the in-flight transition before
  calling HealthKit. Production reconciliation uses the local outbox.
  Check share authorization before each attempt and never infer permission
  or deletion from an empty query.
  [Authorizing access to health data](https://developer.apple.com/documentation/healthkit/authorizing-access-to-health-data)
- Automate retries only when no save was submitted or a documented
  failure proves it could not commit. An interrupted in-flight save becomes
  outcome-unknown. Preserve the identifier and surface the uncertainty.
  Let the rider check Health and explicitly request another save or dismiss
  the attempt. A completed entry is never requeued by reconciliation.
  Exercise the crash after commit, a crash before submission, and a crash
  followed by deletion in Health.
- Keep result calculation and local history independent of authorization
  to write VO₂ max.

### 7.4 Release acceptance for export

API success is not the acceptance bar. On real devices with consenting
pilot riders' own data:

- The sample appears in the Health app's Cardio Fitness chart with the
  correct date, value, unit, and source attribution, alongside Apple Watch
  samples when present.
- Verify the test-type metadata on a consenting test phone using test-only
  read authorization when needed. Record which details the Health UI
  actually displays. Confirm
  that deleting the sample in Health does not trigger reinsertion.
- Privacy documents are updated in the same release:
  [ios-app/PRIVACY_POLICY.md](../../ios-app/PRIVACY_POLICY.md) describes
  the test and export, and
  [docs/app-store-privacy-disclosures.md](../app-store-privacy-disclosures.md)
  is re-verified against the shipping app's handling and network traffic.
  Recheck iPhone Health read and write purpose strings in the shipped
  configuration and keep any separately consented pilot exports scoped to
  the study.

## 8. Roadmap: passive estimates from ordinary rides

Phase 3, strictly after the guided test has passed its gates. Separate
tracking issue when phase 1 ships.

- Input selection: segments of normal rides with concurrent, plausible
  power and heart rate, steady-state detection, and valid personal inputs
  under the same staleness rules as section 3.2.
- The revised Ekblom–Bak model is **not** repurposed for arbitrary ride
  segments. It is specified for its two fixed work rates, cadence, and
  rest-to-work transition. Passive estimation needs its own model choice
  and its own validation, with the guided test as one calibration anchor.
- Quality, noise, and confounding: heat, dehydration, cardiac drift,
  fatigue, caffeine, altitude, interruptions, and HR lag can affect the
  relationship or the usable windows. Detect what the sensors can actually
  observe. Evaluate residual confounding in the study and abstain when
  evidence is weak. Start with stable intervals per ride, then require
  agreement across several eligible rides before changing a trend.
- Output behavior: versioned provenance identical in spirit to section 3.6,
  a bounded outcome cadence (for example at most one updated estimate per
  week) instead of a jittery daily number, and a preview period where the
  rider sees the passive estimate labeled experimental before it can enter
  any history.
- Validation: held-out riders and ordinary (not protocol-like) rides,
  cycling CPET as the independent reference and the guided test as a secondary
  comparator. Define minimum coverage, error, repeatability and false-change
  rates, then check them on held-out riders, devices and conditions. Run an
  on-device shadow phase before showing estimates to pilot riders.
- Export of passive estimates, if ever offered, is a separate opt-in from
  section 7's toggle, and uses the correct test-type metadata for its
  method (not `predictionSubMaxExercise` unless the method genuinely is a
  submaximal exercise prediction meeting that definition).

## 9. Implementation PRs, dependency ordered

Portable logic goes to
[ios-app/BikeComputer/WorkoutShared/](../../ios-app/BikeComputer/WorkoutShared/)
with a portable test script in
[ios-app/scripts/](../../ios-app/scripts/) wired through the source graphs
under `tools/development/` (per [AGENTS.md](../../AGENTS.md), scripts do not
copy compiler source lists). `tools/dev-check --suite ios` and the existing
workout suites must stay green in every PR.

### PR 1: protocol engine, coefficient table, fixtures (no UI)

- New shared files, suggested names:
  `WorkoutShared/FitnessTestProtocol.swift` (stage state machine, adherence
  accounting, ledger model), `WorkoutShared/FitnessTestModelEB2016.swift`
  (transcribed coefficient and work-rate table, one citation per constant,
  version identifier `eb-revised-2016.v1`),
  `WorkoutShared/FitnessTestApplicability.swift`.
- New script `ios-app/scripts/run-fitness-test-protocol-tests.sh` following
  the pattern of
  [run-workout-contract-tests.sh](../../ios-app/scripts/run-workout-contract-tests.sh).
- Acceptance: independent reference vectors agree within tolerance, every
  applicability refusal tested, replay fixtures for each failure row of
  section 3.5, out-of-order and duplicate ledger-event tests.
- Failure handling proven by tests: missing body mass, stale body mass,
  absent cadence, every invalidation reason distinguishable.
- Gate V0 closes with this PR plus the two-person source review.

### PR 2: Paired setup and Health read permissions

- Establish build-time availability on iPhone and Watch using the existing
  [Development](../../ios-app/BikeComputer/Configuration/Development.xcconfig)
  and [Production](../../ios-app/BikeComputer/Configuration/Production.xcconfig)
  configurations. Permit consented pilot testing only in the Development
  build. Production archives and public TestFlight builds keep the guided
  entry and launch routes, capability advertisement, scoring UI, and
  VO₂ max writes unavailable. Enforce this on both peers in release-asset
  and mixed-build checks starting with PR 2. A later PR may enable the
  validated guided feature after V2 for approved profiles. Export remains
  separately gated by section 7.4 and rider opt-in.
- Add iPhone onboarding, body mass read with staleness and manual entry,
  per-test age confirmation, equation selection, and approved workload
  setup. Request the workout and sample read permissions needed for scoring.
  Implement the paired setup revision and acknowledgment in section 4.3
  before making guided start reachable.
- Test birthdays between attempts, stale inputs and messages, first-test
  workload selection, an adjacent approved retry workload, and absence of
  a retry target when the table is exhausted.

### PR 3: Watch guided session

- `WatchWorkoutManager` adds an explicit session kind (outdoor ride or
  guided indoor test) to the recovery identity. Indoor sessions skip the
  route and GPS. Attach
  [`HKMetadataKeyIndoorWorkout`](https://developer.apple.com/documentation/healthkit/hkmetadatakeyindoorworkout)
  when saving the workout. The stage ledger remains a sidecar and controls
  estimation eligibility. Discard tombstones the pending result.
- Preflight and guided stage UI on Watch
  (`BikeComputerWatch/Views/GuidedFitnessTestView.swift` plus entry from
  [WorkoutStartView.swift](../../ios-app/BikeComputer/BikeComputerWatch/Views/WorkoutStartView.swift)),
  haptic cues, failure states from section 3.5.
- Tests extend
  [WatchWorkoutManagerTests.swift](../../ios-app/BikeComputer/BikeComputerWatchTests/WatchWorkoutManagerTests.swift):
  session-kind routing, recovery with a missing or mismatched ledger while
  retaining ordinary indoor save, ambiguous-save reconciliation, pause
  invalidation, displacement, ledger durability, and legacy outdoor
  recovery. Test Release and mixed-build launch rejection independently
  of the UI. Cover monotonic stage boundaries, ramps, and launch when
  the phone has not confirmed setup.
- Acceptance on hardware is deferred to gate V1, and the PR says so: SDK
  build plus portable tests are not device validation.

### PR 4: iPhone presentation, result store, result screen

- Optional guided-test fields in the snapshot envelope (schema minor bump
  in [WorkoutContract.swift](../../ios-app/BikeComputer/WorkoutShared/WorkoutContract.swift)
  with old-peer tests), read-only guided view in the mirror UI
  ([WorkoutViews.swift](../../ios-app/BikeComputer/BikeComputer/Views/WorkoutViews.swift)).
- Durable ledger transfer, idempotent iPhone result store
  (`WorkoutRecording/fitness-test-results-v1.json`), result screen and
  local history with full provenance, "saved in Fitness" reconciliation
  through the existing `savedWorkoutInFitness` identity checks. Implement
  workout-scoped sample loading, coverage validation and deterministic scoring.
- Tests: transfer replay and duplicate-delivery matrix in the pattern of
  [WorkoutMirrorManagerTests.swift](../../ios-app/BikeComputerTests/WorkoutMirrorManagerTests.swift),
  store idempotency, backup and restore with export off, and schema
  compatibility both directions. Exercise saved-workout lookup without
  changing the outdoor result, attempts to Continue on iPhone, and the
  outdoor-only automation and relay boundaries.

### PR 5: validation tooling and pilot support

- Replay harness packaging, consented-capture export for pilot sessions
  (minimized, outside Git), gate V1 and V2 record templates under
  `docs/` following the existing hardware-validation record style.

### PR 6: HealthKit export opt-in

- Export coordinator with persisted outbox, settings toggle, separate
  share authorization, sample construction per section 7.2, reconciliation
  per section 7.3, privacy document updates, release-asset test extension
  in
  [ios-app/scripts/tests/test_workout_release_assets.py](../../ios-app/scripts/tests/test_workout_release_assets.py)
  to cover the updated purpose strings and export behavior.
- Tests: idempotent retry, reinstall, revocation, deletion-respect, and
  default-off behavior. High-risk review classification, physical
  acceptance per section 7.4 recorded before release.

Milestones and decision points:

| Milestone | Decision | Owner |
| --- | --- | --- |
| M0 | Plan and tracking issue approved | Maintainer |
| M1 (after PR 1) | Coefficients verified against sources, gate V0 recorded | Maintainer plus second reviewer |
| M2 (after PR 2–5) | Gate V1 hardware matrix recorded, provisional thresholds replaced | Maintainer |
| M3 | Pilot preregistration locked before data collection | Maintainer plus analysis owner |
| M4 | Gate V2 stop/go on predeclared tolerances. Production enablement requires a separate PR with the accepted profiles and both platform build checks. | Maintainer (go/no-go), analysis owner (report) |
| M5 | Export release gate (section 7.4) and App Store review notes | Maintainer |
| M6 | Phase 3 passive-estimate decision, separate plan | Maintainer |

## 10. References

- Björkman F, Ekblom-Bak E, Ekblom Ö, Ekblom B. Validity of the revised
  Ekblom Bak cycle ergometer test in adults.
  [PubMed 27311582](https://pubmed.ncbi.nlm.nih.gov/27311582/),
  [Springer full text](https://link.springer.com/article/10.1007/s00421-016-3412-0)
- GIH Ekblom–Bak test manual for electronic ergometers (English, updated
  2017-11-15):
  [gih.se PDF](https://www.gih.se/download/18.119eb01e1840e0d095c7e247/1668767533053/Test_Manual_EBtest_eng_electr_upd20171115.pdf)
- Independent Ekblom–Bak comparison:
  [PubMed 33240095](https://pubmed.ncbi.nlm.nih.gov/33240095/)
- Five-minute maximal test:
  [PubMed 34225254](https://pubmed.ncbi.nlm.nih.gov/34225254/), independent
  evaluation reporting a mean underestimate of 6.6 mL/kg/min:
  [PubMed 38569579](https://pubmed.ncbi.nlm.nih.gov/38569579/)
- Apple HealthKit:
  [vo2Max quantity type](https://developer.apple.com/documentation/healthkit/hkquantitytypeidentifier/vo2max.md),
  [predictionSubMaxExercise test type](https://developer.apple.com/documentation/healthkit/hkvo2maxtesttype/predictionsubmaxexercise),
  [HKLiveWorkoutDataSource.typesToCollect](https://developer.apple.com/documentation/healthkit/hkliveworkoutdatasource/typestocollect),
  [Accessing condensed workout samples](https://developer.apple.com/documentation/healthkit/accessing-condensed-workout-samples),
  [HKMetadataKeySyncIdentifier](https://developer.apple.com/documentation/healthkit/hkmetadatakeysyncidentifier),
  [HKMetadataKeySyncVersion](https://developer.apple.com/documentation/healthkit/hkmetadatakeysyncversion)
- Apple Watch Cardio Fitness:
  [Track your cardio fitness levels](https://support.apple.com/en-us/108790)
- Repository context:
  [docs/iphone-owned-workouts.md](../iphone-owned-workouts.md),
  [docs/native-healthkit-zones.md](../native-healthkit-zones.md),
  [docs/releases/watchos-workout-companion.md](../releases/watchos-workout-companion.md)
