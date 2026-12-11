# Strava ride upload plan

- Status: version 2 of the design, 2026-12-11. The first server step (PR 1077)
  and the app core (PR 1087) are merged; the server step is deployed. The
  screens and automatic-upload steps stopped after their last allowed review
  (`REVIEW.md`, "needs-rethink") and are rebuilt on this design. Their
  reviewed fixes carry over.
- Source baseline: `open-bike-computer` main at `2c8ed591`; WorkoutPort
  (`/Users/chris/Documents/Workspace/WorkoutPort`, Apache-2.0) at `0bff8301`.
- Goal: a ride recorded with Bicino, on the Watch or on the iPhone, appears on
  Strava by itself, exactly once, and shows the device **Bicino One**.
- Design rule: build for the newest app and the long term. Nothing here is
  shaped to keep released app versions working.

## Short answers

**Do we have to save our own copy of rides?** No. Apple Health is the source
of truth. Bicino already saves every ride there as a workout with its route,
distance, speed, heart rate, energy and pause events. The upload reads that
workout back from Health when it is time to send it.

**What do we have to store?** On the phone, a small upload record per Health
workout and a short log of when a Bicino was connected. On Bicino's server,
one row per uploaded ride: its workout ID, start and end time, upload and
activity IDs. Never the ride file.

**Can we "simply push to Strava"?** Almost. Four things stand between a Health
workout and a tagged Strava activity, once:

1. Strava permission to upload and to read the rider's activities.
2. The file. Strava takes the device name only from the uploaded file: a TCX
   or GPX file whose creator is `Bicino One`.
3. Timing. Health data cannot be read while the iPhone is locked, and a Watch
   ride's route reaches the iPhone after the workout does.
4. Proof. When an upload's result is unclear, someone must find out whether
   Strava has the ride before anything is sent again.

## What we know

| Fact | Evidence |
| --- | --- |
| Strava's Apple Health import never takes Bicino rides | Strava's Health help page: only Apple's own Workout app syncs |
| Strava reads the device from the file: GPX `creator`, TCX `<Creator><Name>`, or a registered FIT manufacturer and product number | Strava upload documentation |
| A GPX with `creator="Bicino One"` gets the tag | Manual upload 2026-12-10 (activity 21299036787), reported by Chris |
| A TCX with `<Creator><Name>Bicino One</Name></Creator>` gets the tag | Manual upload 2026-12-11, reported by Chris |
| A FIT file shows a device only with a manufacturer number assigned by Garmin and then mapped by Strava; Strava does not read `device_info` or `product_name` | Strava uploads page; Garmin FIT documentation; FIT SDK forum (research 2026-12-11) |
| For rides, Strava computes moving time from GPS with a speed threshold, so FIT's pause events add little | Strava help, "How moving time is calculated" (not tested) |
| Activities carry `external_id` and `upload_id`. Strava appends the file extension to `external_id` (`98765` comes back as `98765.gpx`) | Strava swagger `activity.json`; uploads page |
| Strava does not promise that `external_id` is unique, and does not document what triggers "duplicate of activity" | Uploads page; developer community threads |
| An activity appears in the API only after its upload is processed (mean under 2 s); an upload status can say "The created activity has been deleted." | Uploads page |
| `GET /athlete/activities` shows "Only Me" activities only with `activity:read_all` | Swagger; authentication page |
| Webhooks: one subscription per app; events carry `object_type`, `object_id`, `aspect_type`, `updates`, `owner_id`, `event_time`; since 2026-11-10 activity events also carry `upload_id`; a rider revoking access sends `updates.authorized = "false"` | Webhooks page; changelog |
| Rate limits are per app and shared by every rider: 200 requests per 15 minutes and 2,000 per day overall, of which 100 and 1,000 for reads (twice that after Strava's self-serve upgrade). Upload posts do not count as reads; upload status questions do | Rate-limits page |
| Bicino rides are Health workouts from source `LetItRide.BikeComputer[.dev]` | Read-only probe on the iPhone 13 Pro, 2026-12-09 |
| A ride continued from Watch to iPhone is two Health workouts | `PhoneWorkoutRecorder.swift:16-18` (`org.bicino.continuesWatchWorkout.v1`) |

## What WorkoutPort does

WorkoutPort is about 80,000 lines; the Health-to-Strava path is about 5,000 of
them. It uploads other apps' workouts and backfills, which explains most of
its duplicate machinery. Bicino uploads only its own rides, forward only,
under its own `external_id`.

| Question | WorkoutPort | Bicino |
| --- | --- | --- |
| How the file reaches Strava | Direct from the phone; tokens in the phone's Keychain, a small server only exchanges and refreshes them. An optional server queue that posts the file is off by default | Direct from the phone; Bicino's server keeps the refresh token and hands out six-hour access tokens |
| File | Always FIT, manufacturer 255, no device name (commit `e86fe5d1`: "a Health-derived FIT passthrough"; `SPEC.md:319`). Strava never shows a device | TCX with the Bicino creator |
| Permission | `activity:read_all,activity:write` at every sign-in | Route import: `read,read_all`. Turning on upload adds the activity permissions |
| Unclear result | Never posts again by itself. Checks the rider's activities 2 min, 15 min, 1 h, 6 h and 24 h later, matching the Health UUID inside `external_id`; after a day without a match the rider decides (`AppModel.swift:10298-10450`) | The server settles it; see section 5 |
| Route not there yet | Checks at 90 and 180 s, then waits with no deadline; after two hours shows "Waiting for GPS route" with a confirmed send without a map | Same rule |
| Wake-ups | Health background delivery, a scheduled background refresh, a background upload session | Health background delivery and a scheduled background refresh |
| Filters | Rule engine | Minimum distance and minimum duration |

Lessons WorkoutPort paid for, which this plan adopts:

- Install the Health observer from the app delegate, not from a view.
- Do the upload inside the background wake. A background upload session
  started from the background was seen waiting nine minutes.
- Never send a ride again by itself after an unclear result unless the
  activity has been proven absent.
- Strava changes route points, so route geometry cannot prove identity.
- Read every page of a list; storing the ride's start time keeps the window
  narrow.
- Do not send `trainer=0` or `commute=0`. Strava reads them as claims.
- Keep upload state in files that stay readable while the phone is locked.

## Decisions (Chris)

2026-12-10:

1. **The file goes straight from the phone to Strava.** The server hands the
   app a short-lived access token. Ride files never touch Bicino's server.
2. **File format: TCX**, GPX as the fallback.
3. **Both boards count as Bicino One**, the 1.75 and the 2.06. The e-paper
   board does not.
4. **Rides without a Bicino connected** are uploaded with no device label.
5. **Strava's side is tested, not assumed.**

2026-12-11:

6. **Long term over released apps.** No switch or workaround exists only to
   keep a released app version working.
7. **TCX is confirmed**, so FIT waits until Bicino has its own manufacturer
   number mapped on Strava.
8. **A ride whose route never arrives waits for the rider**, with a short
   note of its state. It is never sent without a map by itself.
9. **Wake-ups:** Health background delivery plus a scheduled background
   refresh for retries. No background upload session.
10. **Unclear uploads are settled without the rider** wherever proof allows
    (section 5). Chris asked for a better long-term answer than "check
    Strava".

## Design

### 1. Strava permission

- Route import keeps asking for `read,read_all`.
- Turning on upload asks for `read,read_all,activity:read,activity:read_all,
  activity:write`. Before the sign-in, the app says in one line why: to upload
  rides, and to confirm each one arrived exactly once.
- Strava lets the rider untick any of them. The server reports the scopes
  actually granted, and the app shows what a missing one costs:
  - without `activity:write`, nothing can be uploaded;
  - without `activity:read_all`, uploads work, but a ride whose result is
    unclear goes to the rider, because private activities stay invisible.
- The server keeps an `off` switch for incidents. Upload is otherwise on for
  every app version that offers it.
- Every Strava sign-in is held until the app that started it confirms it
  (PR 1088).

### 2. Which rides are uploaded

- Only cycling workouts whose source is Bicino's own app or Watch app (the
  test `WorkoutMirrorManager.savedWorkoutInFitness` uses).
- Only rides that end after the rider turned upload on. No backfill.
- One Health workout becomes one Strava activity.
- No upload starts while a ride is being recorded.
- Rides shorter than the rider's minimum distance or duration are skipped.

### 3. Reading the ride from Health

- Workout: start, end, pause and resume events, Bicino's pause markers.
- Route: every `HKWorkoutRoute` of the workout, all locations, sorted by time.
- Samples: heart rate, series expanded so each value keeps its own time.
- Health read permission for workout routes is asked when the rider turns
  upload on, never at ride start.
- "Database inaccessible" means the phone is locked: the ride stays pending
  until it is unlocked.

**The route.** Health stores a ride as separate pieces: the workout, its
samples and its GPS route. The Watch saves the workout first and attaches the
route afterwards, and each piece reaches the iPhone on its own, usually
seconds to minutes apart, hours apart when the Watch was away from the phone,
and never for a ride without GPS. iPhone rides do not have this gap, because
Bicino writes their route itself.

- A ride without its route waits. Its row says "Waiting for the route from
  Apple Watch".
- After two hours it also offers **Send without map**. It never goes without
  its map unless the rider taps that, because a ride sent without its map
  cannot be completed later: Strava would take the full ride for a
  duplicate until the first one is deleted.

### 4. The file

- TCX with `<Creator><Name>Bicino One</Name></Creator>` (or `Bicino`, see
  section 9), one lap for the ride, one track per stretch between pauses,
  position, elevation, time, distance and heart rate per point. The lap
  carries Health's distance and calories and the time spent moving.
- Compressed with gzip (`tcx.gz`).
- Test uploads during development use `visibility=only_me`. Real uploads
  leave visibility to the rider's Strava default.

### 5. Upload, and proving it arrived once

The app sends the file; Bicino's server keeps track of every send and settles
every ride. Only the server can check while the phone is off, receive
Strava's webhooks, and see the whole app's share of Strava's limits.

**Sending.**

1. The app asks the server for a send: workout UUID, start and end time. The
   server answers with an access token and an attempt number, or "already on
   Strava" or "being confirmed", or "wait until" when Strava's limits are
   reached. Nothing leaves the phone without that answer.
2. The app stores "sending", then posts the file:
   `POST https://www.strava.com/api/v3/uploads`, multipart, `data_type=tcx.gz`,
   `external_id=bicino-<workout uuid>`, `sport_type=Ride`. No name,
   description, trainer or commute.
3. The app reports what happened: the upload ID, Strava's refusal and its
   reason, or the kind of unclear result. If the report never arrives, the
   server still has the send.

**Settling** (server, strongest evidence first; a near match never counts):

- A webhook create event with the send's `upload_id`: done, with that
  activity. For most rides this is the only evidence needed and costs no read.
- `GET /uploads/{id}`, if the send has an upload ID and no event arrived: one
  minute and ten minutes after the send, then hourly for three days.
  - an activity ID: done;
  - "duplicate of activity N": done, as N;
  - "The created activity has been deleted.": deleted on Strava, never sent
    again by itself;
  - any other error: failed, with Strava's reason;
  - not found: settled by the list read below, never taken as a refusal.
- A list read, if the send has no upload ID: `GET /athlete/activities` from
  one hour before to one hour after the ride's start, every page, at 3
  minutes, 30 minutes, 2 hours and 6 hours. A match is an activity whose
  `upload_id` is one of the ride's, or whose lowercased `external_id` contains
  the workout UUID.

**Sending again by itself happens at most once per ride,** and only when all
of these hold:

- no send of the ride ever got an upload ID (an upload ID is Strava's receipt);
- `activity:read_all` is granted, and the same athlete is still connected;
- complete list reads from 15 minutes to at least 6 hours after the send found
  nothing carrying the workout UUID or one of its upload IDs;
- no activity overlaps the ride's time;
- no delete event arrived for that athlete since the send that the server
  could not explain;
- the same file and `external_id` are sent, so Strava's own duplicate check
  remains a last guard.

When nothing settles a ride, the rider sees "Couldn't confirm this ride on
Strava", one reason, **Open Strava** and **Send again**. This should be rare.

**Strava's limits.** 429 and 503 mean Strava took nothing. On 429 the wait is
as long as Strava says, within one minute and one day; on 503, half an hour.
The wait is app-wide: the server records it, and every send request is told
to wait until it is over. The settle job uses at most a fifth of each read
window and backs off on 429. A file Strava answers without taking is tried
five times at most; having no network does not count.

**A refused token.** When Strava answers 401 or 403, the app reports it and
the server checks the connection with Strava. A revoked connection becomes
"not connected" for that rider's apps; reconnecting releases every ride held
for it at once.

### 6. Records

**Phone**, one small JSON file readable after the first unlock, per Health
workout UUID: state (pending, waiting for route, sending, confirming, done,
deleted on Strava, couldn't confirm, failed, skipped), the creator label used,
the next allowed attempt, the reason shown. The app learns each ride's state
from the server when it opens, wakes or finishes a send. Finished rides are
dropped after 90 days or past 200, and the file keeps the end time of the
newest dropped ride so it never takes those rides again (with a one-second
margin, because stored dates come back a fraction off).

**Server**, per athlete and workout UUID: start and end time, sends with
their attempt numbers, upload IDs and outcomes, the activity ID, the state.
Deleted 30 days after a ride is settled, and at once when the rider
disconnects Strava.

**Webhook.** One subscription for Bicino's Strava app, on production;
development forwards to it as it does for sign-ins. Events are acknowledged
within two seconds and handled after. Strava retries an event only three
times, and riders report missed events, so every event has a fallback read
above. Activity create and delete events settle rides; an athlete event with
`authorized = "false"` disconnects that rider.

### 7. Automatic upload

- A Health observer for workouts and workout routes with background delivery,
  installed in `AppDelegate`. This is what wakes the iPhone app for a Watch
  ride.
- Pending rides are also tried when a Bicino recording finishes, when the app
  comes to the foreground and when the phone is unlocked.
- A scheduled background refresh retries rides that are waiting: no network
  where the ride ended, Strava asking Bicino to wait, a ride being confirmed.
  iOS decides when it runs.
- Every pass holds background time from the system until it ends. In the
  background a file is not started with less than 20 seconds of that time
  left. When the time runs out, nothing more is started and Health gets its
  answer at once.

### 8. Settings

In the existing Strava section of the app:

- **Upload rides to Strava**, off by default. Turning it on explains what is
  sent and asks for the Strava permissions and the Health route permission.
- **Minimum distance** and **minimum duration**.
- **Recent rides**, each with a short state note: "Waiting for the route from
  Apple Watch", "Sending", "Confirming with Strava", "On Strava", "Waiting for
  Strava", "Couldn't confirm", "Not sent" with its reason; and the action that
  fits: Upload, Send again, Send without map, Open on Strava.

### 9. The device label

The creator is `Bicino One` only when a Bicino was connected during the ride.
Both AMOLED boards count. Otherwise the creator is `Bicino`, and Strava shows
no device. Rides without a Bicino are still uploaded.

- The iPhone keeps a log of when a Bicino was connected and authenticated,
  for 35 days. A ride gets the label when its time overlaps the log. A ride
  sent again keeps the label of its first send.
- Known gap: a Watch connected directly to the Bicino with no iPhone nearby
  gets no label.

### 10. Privacy

- With the rider's consent, the ride goes to Strava.
- Bicino's server stores each uploaded ride's workout ID and start and end
  time, and Strava's IDs for it, until 30 days after the ride is confirmed.
  It never sees the ride file.
- Update the App Store privacy answers, the privacy policy on bicino.com and
  the Health permission text (PR 1085).
- Disconnecting Strava stops uploads at once and deletes the server's rows.
  Activities already on Strava stay there; the app says so.

## Strava test, before building on the unknowns

Done from Bicino Dev after Chris signs in with the upload permissions. Every
test upload is private (`visibility=only_me`) and asked for first.

1. What `external_id` comes back for a `tcx.gz` upload: in the upload answer,
   the upload status, the list and the detail.
2. Whether list rows carry `external_id` and `upload_id`, also for Only Me
   activities.
3. Whether webhook create events carry `upload_id`, and how fast events
   arrive.
4. The same file sent again while the first is processing, after it is done,
   and after it is deleted: where the duplicate answer comes, if at all.
5. How long `GET /uploads/{id}` keeps answering, and what it says after.
6. Whether `before` and `after` filter on start time.
7. What unticking "private" on the consent page grants, and whether webhooks
   still arrive.
8. How long Strava takes from upload to activity in practice.

The six-hour rule in section 5 is checked against answers 3, 4 and 8, and
the list read against answers 1, 2 and 6.

## Steps

Each step is its own pull request and follows `REVIEW.md`.

1. **This plan.**
2. **Strava test, part 1**, with the server as deployed today: questions 1, 4,
   5 and 8. Needs Chris's sign-in from Bicino Dev with upload permission. No
   code beyond throwaway probes.
3. **Server.** Scopes and granted-scope reporting; send requests, reports and
   ride states; the settle job in the maintenance loop (control-plane image,
   so the signed map worker does not move); the webhook endpoint and its one
   subscription; disconnect on revoked access; retention. Ships through the
   usual image and promotion pull requests. Creating the Strava webhook
   subscription is a production change made with Chris's go-ahead. Part 2 of
   the Strava test (questions 2, 3, 6 and 7) runs once this is deployed, and
   the automatic second send stays off until its answers confirm section 5.
4. **App core changes.** New states, send requests and reports, ride states
   from the server; fixes for two bugs in the merged core: a "not found"
   upload status is taken as Strava refusing the file
   (`StravaRideUploadAPI.swift:137-140`), and "The created activity has been
   deleted." is taken as still processing (`:119-129`).
5. **Screens**, rebuilt from the stopped screens branch on this design: the
   state notes and actions of section 8, the route rule of section 3.
6. **Automatic upload**: observer, background time, the scheduled background
   refresh.
7. **Privacy texts and release**, then TestFlight.

Steps 3 and 6 are high risk: step 3 changes authorization and runs a job for
every rider, step 6 runs unattended.

## Tests and checks

- File writer: fixed input, expected file, including pauses and a ride with no
  heart rate.
- Server: every settle path (event, status, list read, automatic second send
  and each condition that blocks it), the app-wide wait, revoked access,
  retention, rate-limit budget.
- Upload record: every state change, including app restart in the middle of
  sending and a server that never answers.
- On a real phone: a Watch ride and an iPhone ride each reach Strava without
  Bicino being opened (after the phone is unlocked), show Bicino One, and
  arrive exactly once; a ride ended with no network; a ride whose route
  arrives late; revoking on strava.com and reconnecting; disconnect stops
  uploads.

## Later

- Strava's new API address `https://api-v3.strava.com` is available from
  2027-01-04 (changelog 2026-05-21; the old address is not announced to end).
  Move once it is live.
- One Strava activity for a ride continued from Watch to iPhone.
- More filters, a ride title template.
- The device label written into the Health workout itself, so the Watch-only
  case is covered.
- FIT, once Bicino has a Garmin-assigned manufacturer number mapped on Strava.

## Reuse and licence

WorkoutPort is Apache-2.0 and this repository is GPL-3.0. Apache-2.0 code can
generally be included in a GPL-3.0 project if its notice is kept (add it under
`LICENSES/`). The plan is to write Bicino's own smaller versions and use
WorkoutPort as the reference.
