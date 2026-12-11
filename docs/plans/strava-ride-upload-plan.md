# Strava ride upload plan

- Status: version 2 of the design, 2026-12-11, revised after its first review
  (findings PL-1 to PL-10). The first server step (PR 1077) and the app core
  (PR 1087) are merged; the server step is deployed. The screens and
  automatic-upload steps stopped after their last allowed review (`REVIEW.md`,
  "needs-rethink") and are rebuilt on this design. Their reviewed fixes carry
  over, and their open findings are listed under "Carried from the stopped
  reviews".
- Source baseline: `open-bike-computer` main at `2c8ed591`; WorkoutPort
  (`/Users/chris/Documents/Workspace/WorkoutPort`, Apache-2.0) at `0bff8301`.
- Goal: a ride recorded with Bicino, on the Watch or on the iPhone, appears on
  Strava by itself, exactly once, and shows the device **Bicino One**.
- Design rule: build for the newest app and the long term. Nothing here is
  shaped to keep released app versions working. The order of deployment is a
  separate matter: a server change that needs the new app waits until that app
  is in the App Store, and the switch that held it back is then removed.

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
| Webhook events are not signed. The only checks Strava offers are a verify token when the subscription is created and a `subscription_id` in each event | Webhooks page |
| An activity whose start time the rider hides comes back with `start_date` set to midnight plus one second. Not known: whether that also holds for the rider's own token, and which time `before` and `after` filter on | Changelog 2024-07-03 |
| `activity:write` also allows editing the activities the app can see. The API has no call that deletes an activity | Authentication page; swagger (no delete operation) |
| A new Strava app may connect 1 athlete, 10 after the self-serve upgrade, and more only after Strava's review. Bicino's current capacity is not checked yet | Rate-limits page |
| Rate limits are per app and shared by every rider: 200 requests per 15 minutes and 2,000 per day overall, of which 100 and 1,000 for reads (twice that after Strava's self-serve upgrade). Upload posts do not count as reads; upload status questions do | Rate-limits page |
| Bicino rides are Health workouts from source `LetItRide.BikeComputer[.dev]` | Read-only probe on the iPhone 13 Pro, 2026-12-09 |
| The Watch attaches a route to a ride only when it may write one, and the phone cannot tell a ride without a route from one whose route is still on its way | `WatchWorkoutManager.swift:2001-2005`; `StravaRideUploadRunner.swift:167-171` |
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
| Route not there yet | Checks at 90 and 180 s, then waits with no deadline; after two hours shows "Waiting for GPS route" with a confirmed send without a map | Same rule, and the recorder marks a ride that has no route so it does not wait |
| Wake-ups | Health background delivery, a scheduled background refresh, a background upload session | Health background delivery and a scheduled background refresh |
| Filters | Rule engine | Minimum distance and minimum duration |

Lessons WorkoutPort paid for, which this plan adopts:

- Install the Health observer from the app delegate, not from a view.
- Do the upload inside the background wake. A background upload session
  started from the background was seen waiting nine minutes.
- Never send a ride again by itself after an unclear result unless the
  activity has been proven absent.
- Strava changes route points, so route geometry cannot prove identity.
- Read every page of a list, and store the ride's start time so the read
  has a window.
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
   note of its state. It is never sent without a map by itself. (A ride for
   which no route was recorded at all is a different case; see section 3.)
9. **Wake-ups:** Health background delivery plus a scheduled background
   refresh for retries. No background upload session.
10. **Unclear uploads are settled without the rider** wherever proof allows
    (section 5). Chris asked for a better long-term answer than "check
    Strava".

**Weighed again for version 2, and not chosen: handing the file to Bicino's
server.** Now that the server takes part in every send, the phone could give
it the file and let it post to Strava. Repeating that hand-over would be
harmless, because Bicino's server can recognise a ride it already has, so
nearly every unclear result would disappear. The price is that ride files,
with location and heart rate, would pass through and rest on Bicino's server.
Decision 1 stands for that reason.

## Design

### 1. Strava permission

- Route import asks for `read,read_all`.
- Turning on upload asks for `read,read_all,activity:read,activity:read_all,
  activity:write`. Before the sign-in, the app says why in two lines: to
  upload rides and to confirm each one arrived exactly once; Bicino never
  edits or deletes anything on Strava.
- Strava keeps one authorization per athlete, shared by all of that rider's
  phones. Once it holds the upload permissions, every later sign-in from a
  phone already linked to that rider asks for the full set, as the server
  does today for `activity:write` (`strava_integrations.py:1441-1446`).
- A phone that is not linked yet cannot know the rider, so its route sign-in
  asks for `read,read_all` only. What Strava then does to the rider's
  existing permissions is a test question. If the new token has fewer
  permissions, upload turns off on all of that rider's phones, each says
  "Reconnect Strava to keep uploading", and rides still being confirmed that
  can no longer be confirmed become "Couldn't confirm".
- Strava lets the rider untick any of them. The server reports the scopes
  actually granted, and the app shows what a missing one costs:
  - without `activity:write`, nothing can be uploaded;
  - without `activity:read_all`, uploads work, but a ride whose result is
    unclear goes to the rider, because private activities stay invisible.
- The server keeps an `off` switch for incidents. Upload is otherwise on for
  every app version that offers it.
- Every Strava sign-in is held until the app that started it confirms it
  (PR 1088). That pull request holds route sign-ins only for Bicino Dev until
  the confirming app is in the App Store. That is deployment order: the mode
  is then set to hold every sign-in, and the switch is removed.
- Release gate: Strava's review of the app, which is needed for more than ten
  connected riders, and limits that fit the expected number of rides.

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

The phone must know which case it has. When a recording ends, the recorder
(Watch and iPhone) writes on the workout whether it saved any route points.

- **A route was recorded, or the workout does not say** (a ride from an older
  Watch app): the ride waits for its route. Its row says "Waiting for the
  route from Apple Watch". After two hours it also offers **Send without
  map**; for a ride the rider picks by hand that ended more than two hours
  ago, the offer is there at once. The ride never goes without its map unless
  the rider taps that, because a ride sent without its map cannot be
  completed later: Strava would take the full ride for a duplicate until the
  first one is deleted.
- **No route was recorded** (location or route access was off): there is
  nothing to wait for. The ride is sent at once, without a map.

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
   Strava" or "being confirmed", or "wait until". Nothing leaves the phone
   without that answer. The server counts the sends it grants against
   Strava's limits and says "wait until" before Strava would refuse.
2. The app stores "sending", then posts the file:
   `POST https://www.strava.com/api/v3/uploads`, multipart, `data_type=tcx.gz`,
   `external_id=bicino-<workout uuid>`, `sport_type=Ride`. No name,
   description, trainer or commute.
3. The app reports what happened: the upload ID; Strava's refusal and its
   reason; "nothing was sent" when the connection failed before any byte of
   the file left; or the kind of unclear result. "Nothing was sent" frees the
   ride at once, and the server accepts that report late. If no report ever
   arrives, the server still has the send and treats it as unclear.

**Webhook events are prompts, not proof.** Strava does not sign them, so
anyone who learns the callback address could post one.

- The callback address contains a long random secret and is never logged. An
  event counts only if it arrives there, carries Bicino's `subscription_id`
  and names a connected athlete. Anything else is answered and dropped.
- A create event whose `upload_id` and athlete match an open send settles
  that ride. It is the one event taken at its word: forging it needs the
  secret address and a live upload ID, and the worst outcome is one ride
  wrongly shown as on Strava.
- Every other event only makes the server ask Strava. A delete event counts
  once reading that activity answers "not found". A revoked-access event
  counts once Strava refuses the rider's token.

**Settling** (server, strongest evidence first; a near match never counts):

- A create event as above: done, with that activity. For most rides this is
  the only evidence needed and costs no read.
- `GET /uploads/{id}`, if the send has an upload ID and no event arrived: 1,
  5, 15 and 30 minutes after the send, then hourly for three days.
  - an activity ID: done;
  - "duplicate of activity N": the server reads N once. If N carries the
    ride's workout UUID or upload ID, done, as N. If not, the ride becomes
    "Strava already has an activity at this time", with a link to N, and is
    never sent again by itself;
  - "The created activity has been deleted.": deleted on Strava, never sent
    again by itself;
  - any other error: failed, with Strava's reason;
  - not found: settled by the list read below, never taken as a refusal.
- A list read, if the send has no upload ID: `GET /athlete/activities` from
  48 hours before the ride's start to 24 hours after its end, every page, at
  3 minutes, 30 minutes, 2 hours and 6 hours. The window is that wide because
  a hidden start time comes back as midnight. A match is an activity whose
  `upload_id` is one of the ride's, or whose lowercased `external_id` contains
  the workout UUID.

**Sending again by itself happens at most once per ride.** The server has no
file, so it marks the ride "send again" and the phone does it at its next
wake. The rider's own **Send again** is not counted. It happens only when all
of these hold:

- no send of the ride ever got an upload ID (an upload ID is Strava's receipt);
- `activity:read_all` is granted, and the same athlete is still connected;
- complete list reads from 15 minutes to at least 6 hours after the send found
  nothing carrying the workout UUID or one of its upload IDs;
- no activity in the window overlaps the ride's time, and none has a hidden
  start time, because then overlap cannot be judged;
- no delete event arrived for that athlete since the send that the server
  could not explain;
- the second send carries the same `external_id`. The phone builds the file
  again from Health, so its bytes can differ if Health has gained data.
  Strava's own duplicate check is a last guard, not the proof.

When nothing settles a ride, the rider sees "Couldn't confirm this ride on
Strava", one reason, **Open Strava** and **Send again**. This should be rare.

**Strava's limits.** 429 and 503 mean Strava took nothing. On 429 the wait is
as long as Strava says, within one minute and one day; on 503, half an hour.
The wait is app-wide: the server records it, and every send request is told
to wait until it is over. It should seldom come to that, because the server
already holds sends back before the limit. The settle job uses at most a
fifth of each read window and backs off on 429. A file Strava answers without
taking is tried five times at most; having no network or a refused token does
not count.

**A refused token.** When Strava answers 401 or 403, the app reports it and
the server checks the connection with Strava. A revoked connection becomes
"not connected" for that rider's apps; reconnecting releases every ride held
for it at once.

### 6. Records

**Phone**, one small JSON file readable after the first unlock, per Health
workout UUID: state (pending, waiting for route, sending, confirming, done,
deleted on Strava, another activity on Strava, couldn't confirm, failed,
skipped), the creator label used,
the next allowed attempt, the reason shown. The app learns each ride's state
from the server when it opens, wakes or finishes a send. Finished rides are
dropped after 90 days or past 200, and the file keeps the end time of the
newest dropped ride so it never takes those rides again (with a one-second
margin, because stored dates come back a fraction off).

**Server**, per athlete and workout UUID: start and end time, sends with
their attempt numbers, upload IDs and outcomes, the activity ID, the state.
Deleted 90 days after a ride is settled, the same time the phone keeps it,
so a ride the rider can still act on is never unknown to the server. Deleted
at once when the rider disconnects Strava.

**Webhook.** One subscription for Bicino's Strava app, on production;
development forwards to it as it does for sign-ins. Events are acknowledged
within two seconds and handled after. Strava retries an event only three
times, and riders report missed events, so every event has a fallback read
above. Section 5 says what each event may do: a create event can settle a
ride, a delete event and an `authorized = "false"` event act only after
Strava confirms them.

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
  Strava", "Strava already has an activity at this time", "Couldn't confirm",
  "Not sent" with its reason; and the action that fits: Upload, Send again,
  Send without map, Open on Strava.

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
  time, and Strava's IDs for it, until 90 days after the ride is confirmed.
  It never sees the ride file.
- Update the App Store privacy answers, the privacy policy on bicino.com and
  the Health permission text (PR 1085).
- Disconnecting Strava stops uploads at once and deletes the server's rows.
  Activities already on Strava stay there; the app says so.

## Strava test, before building on the unknowns

**How.** A debug-only probe inside Bicino Dev, started with a launch argument
and compiled out of release builds. It runs the scripted uploads and reads
with the app's own token, so the token never leaves the phone, and writes
what Strava answered to the log. It is built from a branch and not merged.
Test rides are made-up tracks with shifted times, private
(`visibility=only_me`), and each one is asked for first. Strava's API cannot
delete an activity, so Chris deletes them on strava.com afterwards.

1. What `external_id` comes back for a `tcx.gz` upload: in the upload answer,
   the upload status, the list and the detail.
2. Whether list rows carry `external_id` and `upload_id`, also for Only Me
   activities.
3. Whether webhook create events carry `upload_id`, and how fast events
   arrive.
4. The same file sent again while the first is processing, after it is done,
   and after it is deleted: where the duplicate answer comes, if at all.
5. How long `GET /uploads/{id}` keeps answering, and what it says after.
6. Which time `before` and `after` filter on, and whether the ends count.
7. What unticking "private" on the consent page grants, and whether webhooks
   still arrive.
8. How long Strava takes from upload to activity in practice.
9. A second phone signs in for routes only while the first has upload on:
   does the first phone's token keep its permissions?
10. With "hide start time" on: what start time does the rider's own token
    see, and does the list read still find the ride?
11. A ride sent while an activity from another source covers the same time:
    does Strava answer "duplicate", and of which activity?
12. Bicino's athlete capacity and limits, read by Chris from Strava's API
    settings page.

Part 1 runs against the server as deployed today (the token can upload but
not read activities): questions 1 (answer and status), 4, 5, 8, 9 and 12, and
the first half of 11. Part 2 runs once the server asks for the read
permissions and the webhook exists: questions 1 (list and detail), 2, 3, 6,
7, 10 and the rest of 11.

The six-hour rule in section 5 is checked against answers 3, 4 and 8; the
list read against answers 1, 2, 6 and 10; the duplicate rule against 4
and 11.

## Steps

Each step is its own pull request and follows `REVIEW.md`.

1. **This plan.**
2. **Strava test, part 1**, with the server as deployed today. Needs Chris's
   sign-in from Bicino Dev with upload permission, and the probe described
   above.
3. **Server.** Scopes and granted-scope reporting; send requests with the
   send budget, reports and ride states; the settle job in the maintenance
   loop (control-plane image, so the signed map worker does not move); the
   webhook endpoint at its secret address and its one subscription;
   disconnect on confirmed revoked access; retention. Ships through the usual
   image and promotion pull requests. Creating the Strava webhook
   subscription is a production change made with Chris's go-ahead. Part 2 of
   the Strava test runs once this is deployed, and the automatic second send
   stays off until its answers confirm section 5.
4. **App core changes.** New states, send requests and reports, ride states
   from the server; the "route recorded" mark written by the Watch and iPhone
   recorders; fixes for two bugs in the merged core: a "not found" upload
   status is taken as Strava refusing the file
   (`StravaRideUploadAPI.swift:137-140`), and "The created activity has been
   deleted." is taken as still processing (`:119-129`).
5. **Screens**, rebuilt from the stopped screens branch on this design: the
   state notes and actions of section 8, the route rule of section 3.
6. **Automatic upload**: observer, background time, the scheduled background
   refresh.
7. **Privacy texts and release**, then TestFlight.

Steps 3 and 6 are high risk: step 3 changes authorization and runs a job for
every rider, step 6 runs unattended.

Before release: the app that confirms sign-ins is in the App Store (then
PR 1088's switch goes), and Strava's review and limits fit the number of
riders (section 1).

## Carried from the stopped reviews

The screens and automatic-upload branches (`feature/strava-ride-upload-screens`
at `a73419c4`, `feature/strava-ride-upload-background` at `90380d7a`) stay as
the source for the rebuild. Their fixed findings (S1 to S7, A9, A10, B1, B2)
carry over with their tests. What was still open must be closed by the
rebuild:

| ID | What was open | Closed by |
| --- | --- | --- |
| S19 | After the rider revokes Bicino on strava.com and reconnects, a waiting ride stays held | Section 5: a refused token is reported, the server confirms it with Strava, and reconnecting releases held rides |
| S20 | A ride picked by hand that never had a route waits six hours | Section 3: the offer is there at once, and a ride marked "no route recorded" does not wait |
| S21 | With the automatic switch off, a ride that has to wait is not tried again until the app is opened | Steps 5 and 6: a waiting ride is tried again on schedule whether or not the switch is on |
| S22 | A wait stored while the phone's clock was wrong can hold every ride | Section 5: the wait lives on the server; the phone never keeps one longer than a day |
| S23 | German wording of "Waiting for Strava" | Step 5 |
| S24 | A pass started by returning permission can send during a recording | Step 5: nothing is sent while a ride is being recorded, whatever started the pass |
| S25 | A refused token counts as one of the five tries | Section 5: only an answer from Strava about the file counts as a try |
| S26 | A ride keeps showing an old reason after its state changed | Step 4: the reason is cleared with every state change |
| B7 | A Health wake queued behind a pass that ran out of time has no deadline for its answer | Step 6 |
| B8 | A send can start when background time ran out during the Health read or the server request | Step 6: time is checked again right before the file leaves |

S8 to S18 were minor notes from the first screens review. The rebuild's own
review judges them again.

## Tests and checks

- File writer: fixed input, expected file, including pauses and a ride with no
  heart rate.
- Server: every settle path (event, status, list read, automatic second send
  and each condition that blocks it); forged events (wrong address, wrong
  subscription, unknown athlete, a delete or revoke that Strava does not
  confirm); a duplicate answer that names someone else's activity; a hidden
  start time in the window; "nothing was sent"; the send budget and the
  app-wide wait; revoked access; narrower permissions after another sign-in;
  retention.
- Upload record: every state change, including app restart in the middle of
  sending and a server that never answers.
- Recorders: the "route recorded" mark for a ride with a route, a ride with
  route access off, and a ride with no GPS fix.
- On a real phone: a Watch ride and an iPhone ride each reach Strava without
  Bicino being opened (after the phone is unlocked), show Bicino One, and
  arrive exactly once; a ride ended with no network; a ride whose route
  arrives late; a ride recorded with route access off; revoking on strava.com
  and reconnecting; disconnect stops uploads.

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
