# Strava ride upload plan

- Status: step 1 (server) is merged and deployed to development and
  production. Steps 2 to 4 (app core, screens, automatic upload) are built
  and in review, one pull request each; step 5's texts are drafted. The rules
  below describe the code as built.
- Updated: 2026-12-11.
- Source baseline: `open-bike-computer` main at `780425e1`; WorkoutPort
  (`/Users/chris/Documents/Workspace/WorkoutPort`, Apache-2.0) at `0bff8301`.
- Goal: a ride recorded with Bicino, on the Watch or on the iPhone, appears on
  Strava by itself and shows the device **Bicino One**.

## Short answers

**Do we have to save our own copy of rides?** No. Apple Health can be the
source of truth. Bicino already saves every ride there as a workout with its
route, distance, speed, heart rate, energy and pause events. The upload reads
that workout back from Health when it is time to send it. WorkoutPort works the
same way: it re-reads Health right before every upload, and its local copies
exist only for browsing and statistics.

**What do we have to store?** Only a small upload record per Health workout:
its state, the Strava upload ID and the Strava activity ID. Plus, for an honest
device label, a short log of when a Bicino was connected.

**Can we "simply push to Strava"?** Almost. Three things stand between a Health
workout and a tagged Strava activity:

1. Strava permission. Bicino's Strava connection can only read routes today.
   Uploading needs the `activity:write` permission.
2. The file. Strava takes the device name only from the uploaded file. It must
   be a GPX or TCX file whose creator is exactly `Bicino One`.
3. Timing. Health data cannot be read while the iPhone is locked, and a Watch
   ride's route can reach the iPhone minutes after the workout does.

## What we know

| Fact | Evidence |
| --- | --- |
| Strava's Apple Health import never takes Bicino rides | Strava's Health help page: only Apple's own Workout app syncs |
| Strava reads the device from the file: GPX `creator`, TCX `<Creator><Name>`, or a FIT manufacturer number assigned by ANT+ | Strava upload documentation |
| A GPX with `creator="Bicino One"` gets the tag | Manual test on 2026-12-10 (activity 21299036787), reported by Chris; not seen by the agent |
| WorkoutPort cannot produce the tag | Its Strava uploads are always FIT with manufacturer 255, product 0 and no device name (`FitFileBuilder.swift:118-132`) |
| Bicino rides are Health workouts from source `LetItRide.BikeComputer[.dev]`, device Apple Watch | Read-only probe on the iPhone 13 Pro, 2026-12-09 |
| A ride continued from Watch to iPhone is two Health workouts | `PhoneWorkoutRecorder.swift:16-18` (`org.bicino.continuesWatchWorkout.v1`) |

## What WorkoutPort does, and what we take from it

WorkoutPort is about 80,000 lines. The Health-to-Strava path is about 5,000 of
them, a third of that its FIT writer. The rest is statistics, share cards, file
import, widgets and a rule engine.

| Step | WorkoutPort | For Bicino |
| --- | --- | --- |
| Read route and samples | `HealthKitService.swift:1997-2503`: route query, series expansion for heart rate, nearest sample within 10 s per route point | Use the same approach |
| Build the file | FIT only for Strava; GPX and TCX writers exist for manual export (`WorkoutFileBuilder.swift`) | Write our own GPX or TCX with the Bicino creator |
| Strava sign-in | Tokens in the iPhone Keychain; a small server holds only the client secret | Bicino's server already holds the secret and the tokens; see decision 1 |
| Upload | `POST /uploads` as multipart, then poll `GET /uploads/{id}` (`StravaRequest.swift:1245-1423`) | Use the same approach |
| Remember uploads | `UploadQueueRecord` per Health workout (`UploadQueueState.swift`) | A much smaller record |
| Avoid duplicates | Local record, then a search of the rider's Strava activities | Local record, plus Strava's own "duplicate of activity" answer |
| Detect new workouts | Health observer with background delivery, installed at app launch (`HealthKitService.swift:563-707`) | Use the same approach |
| Filters | Rule engine: sport, weekday, dates, distance, duration, energy, route, source, device | Two settings: minimum distance and minimum duration |

WorkoutPort already knows about Bicino: it reads Bicino's
`com.openbikecomputer.workout.rideTransition` pause markers
(`WorkoutModels.swift:2040-2053`) and trusts them only for Bicino's workouts.
That code is a ready reference for turning Bicino's pause markers into pauses
in the file.

Lessons WorkoutPort paid for, which this plan adopts:

- Install the Health observer from the app delegate, not from a view. An app
  that Health wakes in the background never builds its views.
- Do the upload inside the background wake. A background download session
  started from the background was seen waiting nine minutes.
- Never send the same ride again unasked after an unclear result: a timeout, a
  connection lost after part of the file left, or any server error other than
  503. Mark it "check Strava"; the rider decides. 429 and 503 say Strava took
  nothing, so the ride waits and goes later.
- Wait for the route. A ride goes without its map only after six hours of
  waiting, counted from when Bicino first finds the route missing.
- Do not send `trainer=0` or `commute=0`. Strava reads them as claims.
- Keep upload state in files that stay readable while the phone is locked.

## Design for version 1

### 1. Strava permission

- The server asks for `activity:write` only when the rider turns on ride
  upload. Riders who only import routes keep today's read-only connection.
  - `strava_client.py:202` builds the permission list.
  - `strava_integrations.py:46` lists the permissions the server accepts.
- A rider who is already connected reconnects once to grant the new permission.
- The connection status tells the app whether upload is allowed, in a field of
  its own (`canUploadActivities`). The list of permissions in that answer keeps
  naming only `read` and `read_all`: released apps reject the whole answer when
  it names anything else (`StravaIntegrationClient.swift:201-206`).
- The permission is recorded per app installation. Strava keeps one
  authorization per athlete, so Bicino and Bicino Dev on the same account share
  one token; only the installation whose rider turned upload on may use it for
  uploads.
- Known limit: two sign-ins ask for routes only. One is the first sign-in on
  another installation, because the server cannot know the athlete before it.
  The other is any sign-in from an app released before ride upload: those apps
  refuse a sign-in address that asks for more than the two route permissions.
  Either narrows the shared authorization, and upload stops on the other
  installations until one of them reconnects. The app must show this state and
  offer the reconnect.
- The app always names the purpose of a sign-in (`routeImport` or
  `rideUpload`), so the server can tell it from an older app.
- Upload turns on only after the app confirms the sign-in. Strava's return
  ends in whichever browser opened the sign-in link, and that need not be the
  phone that asked. So the return to the app carries a one-time value, and the
  app sends it back to the server within five minutes. A sign-in link opened by
  someone else then gives the sender's installation no upload access.
- The shared token can do everything the athlete allowed. An installation that
  was not given private routes gets no token while the shared authorization
  has them.
- The server offers upload to Bicino Dev installations first
  (`MAP_PLATFORM_STRAVA_ACTIVITY_UPLOAD`, default `development`). `on` opens it
  to everyone; `off` stops it at once.

### 2. Which rides are uploaded

- Only cycling workouts whose source is Bicino's own app or Watch app. This is
  the same test `WorkoutMirrorManager.savedWorkoutInFitness` already uses.
- Only rides that end after the rider turned upload on. No backfill.
- One Health workout becomes one Strava activity. A ride continued from Watch
  to iPhone therefore becomes two activities in version 1, as it is two
  workouts in Fitness.
- No upload starts while a ride is being recorded.

### 3. Reading the ride from Health

- Workout: start, end, pause and resume events, Bicino's pause markers.
- Route: every `HKWorkoutRoute` of the workout, all locations, sorted by time.
- Samples: heart rate, with series expanded so each value keeps its own time.
- New Health read permission: workout routes. The iPhone app reads workouts,
  cycling distance, heart rate and active energy today
  (`PhoneWorkoutRecorder.swift:146`). Ask for routes from the foreground, when
  the rider turns upload on, never at ride start.
- If Health answers "database inaccessible", the phone is locked. Keep the ride
  pending and try again when the phone is unlocked.

### 4. The file

- TCX (decided 2026-12-10), with `<Creator><Name>Bicino One</Name></Creator>`,
  one lap for the ride with one track per stretch between pauses, and
  position, elevation, time, distance and heart rate per point. The lap
  carries Health's distance and calories and the time spent moving.
- The TCX device tag still needs its one manual test upload (step 0). GPX 1.1
  with `creator="Bicino One"` is the fallback: it is the format seen tagged on
  strava.com.
- Compress with gzip (`tcx.gz`). A three-hour ride is about 3 MB uncompressed.

### 5. Upload

- `POST https://www.strava.com/api/v3/uploads`, multipart: `file`,
  `data_type`, `external_id` = `bicino-<health workout uuid>`,
  `sport_type=Ride`. No name, description, trainer or commute.
- Poll `GET /uploads/{id}` for the activity ID: once a minute for ten minutes,
  then every quarter of an hour. When Strava has still not finished the file
  after six hours, the ride becomes "check Strava" and is not asked about
  again. When the question itself keeps failing, the ride stays accepted and
  is asked again every ten minutes; the file is never sent again.
- "duplicate of activity N" counts as done, with N as the activity ID.
- On 429, wait as long as Strava says, within one minute to one day; on 503,
  half an hour. The wait is stored once for all rides: none asks Strava
  anything until it is over, and the rider's tap on a waiting ride changes
  nothing. Strava's limits are per app, shared by all riders.
- A file that Strava answers without taking (429, 503, a refused token) is
  tried five times at most. Having no network does not count as a try.
- A ride held because Strava or Bicino's server refused the upload waits half
  an hour, or until the rider allows uploads again, whichever comes first.
- The file leaves only after "sending" is stored on the phone. If that cannot
  be stored, nothing is sent.

### 6. The upload record

One small JSON file, readable after the first unlock. Per Health workout UUID:

- State: pending, waiting for route, sending, accepted (upload ID), done
  (activity ID), check Strava, failed (reason), skipped (reason).
- Times of the last attempt and the next allowed attempt.
- Finished rides are dropped after 90 days, or when there are more than 200.
  The file keeps the end time of the newest dropped ride and never takes a
  ride from before it, because Health goes on listing those rides. A ride
  ending up to one second after that time counts as dropped too: dates come
  back from the stored file a fraction of a millisecond off.

The record is cleared when the rider disconnects Strava.

Version 1 does not search the rider's Strava activities for duplicates, so it
needs no permission to read activities. Three rules cover it instead: no
backfill, never resend after an unclear result, and Strava's own duplicate
answer counts as done.

### 7. Automatic upload

- A Health observer for workouts and workout routes, with background delivery,
  installed in `AppDelegate` (`BikeComputerApp.swift:54`).
- New entitlement `com.apple.developer.healthkit.background-delivery` in both
  entitlement files.
- Pending rides are also processed when a Bicino recording finishes, when the
  app comes to the foreground, and when the phone is unlocked.
- Every upload pass holds background time from the system until it ends. In
  the background a file is not started with less than 20 seconds of that time
  left. When the time runs out, nothing more is started and Health gets its
  answer at once, so it goes on waking the app; a file cut off on its way
  becomes "check Strava" and is never sent again unasked.
- Not in version 1: background refresh tasks, a Shortcuts action, a background
  upload session.

### 8. Settings

In the existing Strava section of the app:

- **Upload rides to Strava**, off by default. Turning it on explains what is
  sent, asks for the Strava permission and the Health route permission.
- **Minimum distance** and **minimum duration**. Shorter rides are skipped.
- **Recent rides**: the last rides with their upload state, and an upload or
  retry button for each.

### 9. The device label

The creator is `Bicino One` only when a Bicino was connected during the ride.
Both boards count, the 1.75 and the 2.06 (decided 2026-12-10). Otherwise the
creator is `Bicino`, and Strava shows no device. Rides without a Bicino are
still uploaded.

- Version 1: the iPhone keeps a log of when a Bicino was connected and
  authenticated, for 35 days (a little longer than the 30 days of rides the
  rider can pick from). A ride gets the label when its time overlaps the log.
  A ride sent again keeps the label of its first send.
- Known gap: a Watch connected directly to the Bicino with no iPhone nearby
  gets no label. That errs toward claiming too little.

### 10. Privacy

- `docs/app-store-privacy-disclosures.md` says Health data is "not uploaded to
  a developer or third-party server". That changes: with the rider's consent,
  the ride goes to Strava.
- Update the App Store privacy answers, the privacy policy on bicino.com and
  the Health permission text.
- Disconnecting Strava stops uploads at once. Activities already on Strava stay
  there; say so in the app.

## Decisions (Chris, 2026-12-10)

1. **How the upload reaches Strava: direct.** The server hands the app a
   short-lived Strava access token (Strava's tokens last six hours) and the app
   uploads straight to Strava. Ride data never touches Bicino's server. This
   relaxes the earlier rule that no Strava token reaches the app; the refresh
   token and the client secret stay on the server. The alternative, relaying
   the file through Bicino's server, was not chosen.
2. **File format: TCX**, with GPX as the fallback if the manual TCX test shows
   no device tag.
3. **Which hardware counts as Bicino One: both boards**, the 1.75 and the
   2.06. The e-paper board is not included.
4. **Rides without a Bicino connected** are uploaded with no device label.
5. **Strava's side is tested, not assumed:** whether Bicino's Strava
   registration can be given `activity:write`, what Strava does to an existing
   authorization when a sign-in asks for fewer permissions, and whether its
   rider capacity is enough. Open until the first real sign-in from Bicino Dev.

## Steps

0. **Format check, no code.** Upload one hand-made TCX of a real ride with the
   Bicino creator. Note whether the tag appears. About ten minutes.
1. **Server.** Ask for `activity:write` on request, report it in the connection
   status, add the endpoint from decision 1. Tests in
   `map-platform/backend/tests/test_strava_*.py`. Ships through the usual image
   and promotion pull requests.
2. **App core, no screens.** Health reader, file writer, Strava upload client,
   upload record. Host tests with fixed sample rides.
3. **App screens and manual upload.** The settings in section 8. Done when one
   real ride is uploaded by hand from Bicino Dev and shows Bicino One on
   strava.com.
4. **Automatic upload.** Observer, entitlement, locked-phone retry, route wait.
   Done when a Watch ride and an iPhone ride each reach Strava without Bicino
   being opened, after the phone is unlocked.
5. **Privacy and release.** Texts from section 10, then TestFlight.

Each step is its own pull request and follows `REVIEW.md`. Steps 1 and 4 are
high risk: step 1 changes authorization, step 4 runs unattended.

## Tests and checks

- File writer: fixed input, expected file, including pauses and a ride with no
  heart rate.
- Upload record: every state change, including app restart in the middle of
  sending.
- Upload client: multipart body, polling, the duplicate answer, 401, 429, 5xx.
- Server: permission handling, old connections, the new endpoint, rate limits.
- On a real phone: a ride ended with the phone locked; a ride whose route
  arrives late; the same ride never uploaded twice; reinstalling the app does
  not resend old rides; disconnect stops uploads.

## Later

- One Strava activity for a ride continued from Watch to iPhone.
- More filters, a ride title template, private-by-default uploads.
- Background refresh as a second wake-up.
- The device label written into the Health workout itself, so the Watch-only
  case is covered.
- A FIT file, if Bicino gets an ANT+ manufacturer number.

## Reuse and licence

WorkoutPort is Apache-2.0 and this repository is GPL-3.0. Apache-2.0 code can
generally be included in a GPL-3.0 project if its notice is kept (add it under
`LICENSES/`). The plan is to write Bicino's own smaller versions and use
WorkoutPort as the reference, because most of its code serves features Bicino
does not need.
