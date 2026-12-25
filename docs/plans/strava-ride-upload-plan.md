# Strava ride upload plan

- Status: version 2 of the design, 2026-12-11. Revised after three review
  passes (findings PL-1 to PL-20) and after Carbon's and Neon's reviews of
  the merged plan (findings R1 to R6, listed under "Reviews of the merged
  plan"). Since decision 14, route import and upload share one Strava
  sign-in (section 1), and decision 15 sets where Strava sits in the app
  (section 8). Part 1 of the Strava test ran on 2026-12-11; its results
  are under "Strava test". The first server step (PR 1077) and the
  app core (PR 1087) are merged; the server step is deployed. The screens
  and automatic-upload steps stopped after their last allowed review
  (`REVIEW.md`, "needs-rethink") and are rebuilt on this design. Their
  reviewed fixes carry over, and their open findings are listed under
  "Carried from the stopped reviews".
- Source baseline: `open-bike-computer` main at `52230263`; WorkoutPort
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
workout. On Bicino's server,
one row per uploaded ride: its workout ID, start and end time, and for
seven days Strava's upload and activity IDs. Never the ride file, and none
of Strava's wording.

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
| On Strava's consent page the rider can untick any permission an app asks for. Strava asks apps to check which ones were granted, to request only the permissions they need to function normally, and to make clear before and after the sign-in which ones they rely on. Activity webhooks need `activity:read` | Authentication page, read 2026-12-11 |
| Strava's brand guidelines: its Connect with Strava button, where an app uses it, must link to Strava's authorize page; Strava's logos may not be changed or animated, must stand apart from the app's own name and logo and may not be more prominent; a link to Strava data must read "View on Strava", legible and marked as a link by bold type, an underline or Strava's orange (#FC5200); an app describes working with Strava only as "Powered by Strava" or "Compatible with Strava" | Brand guidelines page (revised 2025-09-29), read 2026-12-11 |
| With the server as deployed on 2026-12-11, a sign-in on a second phone decides what the rider's first phone may do. One that asked for upload left upload working on the first phone. One for routes only (`read,read_all`), from a phone that was not linked, ended it: the server reported the first phone as not allowed to upload and gave it no new token. The token that phone already held still answered an upload status seven minutes after that sign-in. The server stores the newest sign-in's token and permissions for the athlete (`strava_integrations.py:1556-1600`). Not learned: what Strava itself does to the earlier token when it is refreshed, because the server hands none out any more | Strava test T8, two runs on 2026-12-11: the iPhone 13 Pro, and a second phone with Bicino Dev |
| A TCX file posted from the phone with `visibility=only_me` and the creator `Bicino One` became an activity that the rider sees as Only You, with the device Bicino One. The upload's `external_id` comes back as sent with `.tcx` appended, in the answer to the post and in the upload status. The answer to the post carried the usage headers for both overall windows and none for reads; the status read carried both sets. The activity was there at the first status read, two seconds after the post | Strava test T1, 2026-12-11; the activity seen by Chris on strava.com |
| The same file sent again makes no second activity while the first exists. The refusal comes in the upload status, not in the answer to the post: "There was an error processing your activity.", with an error that names the first activity as the duplicate and carries a link | Strava test T2, 2026-12-11 |
| Two posts of one file at the same moment are both accepted and become two activities. Strava's duplicate check does not cover sends that overlap | Strava test T3, 2026-12-11 |
| A file with heart rate and no positions becomes an activity that shows heart rate and no map. The same ride sent later with its positions is refused as a duplicate of the first. Not recorded yet: whether Strava labels the first one as an indoor or stationary ride | Strava tests T4 (the activity seen by Chris) and T4b, 2026-12-11 |
| Another track at the time of an existing activity, under another `external_id`, was refused as a duplicate of that activity. So the check needs neither the same `external_id` nor the same track | Strava test T5, 2026-12-11 |
| After the rider deletes an activity, its upload status reads "The created activity has been deleted.", with no activity ID. Once the status said so, Strava took the same file again, under the same `external_id`, as a new activity. Not measured: how soon after the deletion the status changes. It was under 13 minutes for the T3 and T4 uploads, which were sent at 20:00 and read as deleted at 20:13. At 20:08 ride A's status still read "ready" and the same file was refused as a duplicate of ride A's activity. It is not certain that the activity was deleted by then, so whether Strava refuses a file while a deletion is not finished is neither shown nor ruled out | Strava tests T6, T6b and T7, 2026-12-11 |
| Upload statuses still answer 100 minutes after the first send, also for uploads refused as duplicates and for uploads whose activity was deleted. The reads after one, three and six days are still to come | Strava test T7, reads at 20:13 and 21:30 on 2026-12-11 |
| The five newest Bicino rides had the same Health UUID on two iPhones of one rider: the fingerprints of their times and UUIDs matched | Strava test T9, 2026-12-11: iPhone 13 Pro and iPhone 16 Pro Max |
| A new Strava app may connect 1 athlete, 10 after the self-serve upgrade, and more only after Strava's review. Bicino's current capacity is not checked yet | Rate-limits page |
| Rate limits are per app and shared by every rider: 200 requests per 15 minutes and 2,000 per day overall, of which 100 and 1,000 for reads (twice that after Strava's self-serve upgrade). Upload posts do not count as reads; upload status questions do | Rate-limits page |
| Strava's API Policy: data from the API may be kept seven days at most (6.2); a deletion on Strava must show in the app within 48 hours (6.3); when a rider revokes access or asks, their Strava data is deleted within 30 days and the deletion confirmed to them in writing (2.5, 7.4); Strava data may not be used with AI tools (5.3); Standard Tier apps have a subscription requirement (3.3). "Strava data" is all data read from the API | Strava API Policy and API Agreement, effective 2026-06-01, read 2026-12-11 |
| Strava's limits run in two windows: a quarter hour, ending at :00, :15, :30 and :45, and a day, ending at midnight UTC. Every answer carries the app's usage and limit for both (`X-RateLimit-Usage`, `X-RateLimit-Limit`, and `X-ReadRateLimit-…` for reads). A request over the short limit still counts toward the daily one | Rate-limits page |
| iOS tells an app whether it still has to ask for a Health read permission, never whether the rider refused it: a refused read looks like no data | HealthKit documentation (`getRequestStatusForAuthorization`, read authorization) |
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
| Permission | `activity:read_all,activity:write` at every sign-in | One sign-in for route import and upload: `read,read_all,activity:read,activity:read_all,activity:write`. Upload itself is a switch in the app |
| Unclear result | Never posts again by itself. Checks the rider's activities 2 min, 15 min, 1 h, 6 h and 24 h later, matching the Health UUID inside `external_id`; after a day without a match the rider decides (`AppModel.swift:10298-10450`) | The server settles it; see section 5 |
| Route not there yet | Checks at 90 and 180 s, then waits with no deadline; after two hours shows "Waiting for GPS route" with a confirmed send without a map | Same rule, and the recorder marks a ride that has no route so it does not wait for one |
| Wake-ups | Health background delivery, a scheduled background refresh, a background upload session | Health background delivery and a scheduled background refresh |
| Filters | Rule engine | Minimum distance and minimum duration |

Lessons WorkoutPort paid for, which this plan adopts:

- Install the Health observer from the app delegate, not from a view.
- Do the upload inside the background wake. A background upload session
  started from the background was seen waiting nine minutes.
- Never send a ride again by itself after an unclear result. A search that
  finds nothing does not prove the ride is absent.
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
3. **All Bicino rides use Bicino One** as the Strava device name (updated 2026-12-24).
4. **Watch-only and iPhone-only recordings** use the same name without a paired computer.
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
    Strava". Since decision 13, proof means Strava naming the ride's own
    upload or activity; an empty search is not proof.
11. **A ride for which no route was recorded is sent without a map by
    itself.** This narrows decision 8. The plan's review proposed it
    (finding PL-5: such a ride would otherwise never upload by itself), and
    Chris accepted the review's fixes on 2026-12-11. It applies only when the
    recorder knows it saved no route points.
12. **Strava's API Policy is read strictly.** Strava's IDs are kept seven
    days at most, a rider's Strava data is deleted when access is revoked,
    and deletions on Strava are followed (sections 5, 6 and 10). The third
    review found the conflict (finding PL-19) and Chris accepted this
    reading on 2026-12-11.
13. **Carbon's and Neon's findings on the merged plan are applied before any
    product code** (2026-12-11): one grant per ride enforced by the
    database, no second send on the strength of an empty search, waiting
    rides bound to the authorization that queued them, deletions reflected
    within a day, the two limit windows kept apart, and Health access told
    apart from late sync as far as iOS allows. The probe's cases and pass
    criteria are revised first; live test uploads still need Chris's OK
    each time.
14. **One Strava sign-in for route import and upload** (2026-12-11). Every
    sign-in asks for the full set of permissions, and upload stays a switch
    in Bicino, off by default (section 1). Chris asked for it when test T8
    showed that a routes-only sign-in on a second phone took upload away
    from the first. It was chosen with three costs named:
    - a rider who only imports routes is asked for the upload and activity
      permissions as well, and can untick them;
    - Bicino's server then holds a token that could upload for every
      connected rider, and uses that only for rides the rider sends;
    - Strava asks apps to request only the permissions they need, so
      Strava's review has to accept it (section 1, release gate).
15. **Where Strava sits in the app** (2026-12-11). Strava is not a row in
    the Settings menu. **Connect Strava** is on the profile page, for a
    rider signed in to Bicino. The rides are a section of the Settings
    screen, like Saved Maps and Saved Routes: ten rides, a row that shows
    ten more, and an upload button with Strava's mark in each row. A gear
    icon in the section's heading opens the upload switch and the two
    minimums. **Import from Strava** still connects Strava for a rider who
    is not signed in to Bicino. So do a ride's **Upload** and the upload
    switch (2026-12-12): for a rider with neither a Strava connection nor
    a Bicino account they open the connect sheet of section 8, as for
    everyone else, and Bicino asks for no sign-in of its own first.
    Section 8 fills in the rest and lists, at its end, what it adds to
    these words.

**Weighed again for version 2, and not chosen: handing the file to Bicino's
server.** Now that the server takes part in every send, the phone could give
it the file and let it post to Strava. Repeating that hand-over would be
harmless, because Bicino's server can recognise a ride it already has, so
nearly every unclear result would disappear. The price is that ride files,
with location and heart rate, would pass through and rest on Bicino's server.
Decision 1 stands for that reason.

## Design

### 1. Strava permission

- **One sign-in.** Every Strava sign-in the app starts asks for the same
  permissions, from **Connect Strava**, **Import from Strava**, a ride's
  **Upload** and the upload switch alike:
  `read,read_all,activity:read,activity:read_all,activity:write`.
  The rider authorizes Bicino once, and route import and upload both work
  from it (decision 14).
- Before the sign-in the app says what it asks for and why: to import the
  rider's routes; to upload rides, only once the rider turns that on; and
  to confirm that each uploaded ride arrived exactly once. It says that
  Bicino never edits or deletes anything on Strava, and that a permission
  can be unticked on Strava's page. Strava asks apps to make clear, before
  and after the sign-in, which permissions they rely on ("What we know").
- **Upload is a switch in Bicino, not a second sign-in.** It is off on
  every phone until the rider turns it on there.
  - Turning it on opens no sign-in when the authorization holds
    `activity:write` and this phone's own sign-in was confirmed by the app
    (PR 1088, below). Otherwise it opens one: Strava is not connected, the
    permission is missing, or the phone was linked by a sign-in from
    before sign-ins were confirmed.
  - The server gives send grants and tokens only to a phone whose own
    sign-in was confirmed. A phone asks for them only for a ride that the
    switch took or that the rider sent by hand, from a screen that says
    what is sent. So a phone that only imports routes never holds a Strava
    token. A request without the permission or without a confirmed
    sign-in gets no grant: the ride waits for the permission and reads
    "Reconnect Strava to upload", with **Reconnect Strava**.
  - The switch is tied to the phone's connection. It turns off when that
    connection ends in any way (section 6), and when the phone comes to
    stand under another authorization. After the next sign-in the rider
    turns it on again, on a screen that says what is sent. So a sign-in
    from **Import from Strava** never starts uploads by itself. Rides the
    record already holds as waiting follow section 5.
  - The server uses the activity permissions only for rides a phone has
    asked to send. For a rider without such a ride it reads no activity
    and keeps nothing from an activity event (section 5).
- Strava keeps one authorization per athlete, shared by all of that rider's
  phones, and Bicino's server follows the newest sign-in: its token and
  the permissions granted with it replace the earlier ones
  (`strava_integrations.py:1556-1600`). So a sign-in that grants less
  takes the difference away from every phone of the rider. Test T8 showed
  it: a routes-only sign-in on a second phone ended upload on the first
  ("What we know"). With one sign-in, a second phone can no longer do
  that by asking for less. What is left is the rider unticking a
  permission on Strava's page.
- When a sign-in leaves the authorization without `activity:write`, upload
  stops on all of that rider's phones. Their switches stay as they are.
  Each phone that has its switch on says "Reconnect Strava to upload", and
  its rides wait. A ride still being confirmed that can no longer be
  confirmed becomes "Couldn't confirm". One sign-in that grants the
  permission again, on any of the rider's phones, lets all of them go on,
  with no tap on the others: the authorization is the same one (next
  bullet), each phone's switch was on all along, and the rider gave the
  permission back.
- Bicino's server gives each authorization an ID of its own: a random value,
  not derived from anything of Strava's. A sign-in by the same athlete while
  the server still holds that authorization keeps the ID. A sign-in after
  the authorization ended gets a new ID, same athlete or not, because the
  server has deleted what could tell. It ends in four ways (section 6): a
  disconnect on the last phone, **Disconnect everywhere**, the last phone
  counted as disconnected after 180 days, and a confirmed revocation.
  Section 5 binds waiting rides to this ID.
- The server reports the scopes actually granted, and after the sign-in the
  app shows what a missing one costs, with **Reconnect Strava**, which
  opens the sign-in again:
  - without `activity:write`, nothing can be uploaded, and route import
    works;
  - without `activity:read_all`, uploads work, but a ride whose result is
    unclear goes to the rider, because private activities stay invisible;
  - without `activity:read`, Strava sends no events about the rider's
    activities, and the server's own reads settle every ride (section 6,
    "Webhook");
  - without `read_all`, private routes cannot be imported, as today.
- The server keeps an `off` switch for incidents. Upload is otherwise on for
  every app version that offers it.
- Every Strava sign-in is held until the app that started it confirms it
  (PR 1088). That pull request holds route sign-ins only for Bicino Dev until
  the confirming app is in the App Store. That is deployment order: the mode
  is then set to hold every sign-in, and the switch is removed.
- The full set has a deployment order of its own. An app version from
  before this design accepts only the permission lists it was built for
  (`StravaRouteURL.swift:199-206`), also one that already confirms its
  sign-ins. So the new app names its sign-in to the server. The server
  asks only a sign-in named that way for the full set, and always holds
  it. Every other sign-in is served as today, and can still take upload
  away, as in T8. Once an app that accepts the full list is in the App
  Store, every sign-in is asked for the full set, that path is removed
  too, and an older version has to be updated before it can sign in.
- Release gate: Strava's review of the app, which is needed for more than ten
  connected riders, and limits that fit the expected number of rides. The
  review is shown the one sign-in and its text, because Strava asks apps to
  request only the permissions they need. If Strava does not accept asking
  a rider who only imports routes for the activity permissions, the design
  from before decision 14 returns: route import asks for `read,read_all`,
  turning on upload adds the rest in a second sign-in, and the rule above
  for a sign-in that grants less covers the second phone.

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

**The pieces.** Health stores a ride as separate pieces: the workout, its
heart-rate samples and its GPS route. The Watch saves the workout first and
attaches the route afterwards, and each piece reaches the iPhone on its own,
usually seconds to minutes apart, hours apart when the Watch was away from
the phone. iPhone rides do not have this gap, because Bicino writes their
route itself. What is sent is what Strava keeps. A ride sent without a piece
cannot be completed later: Strava takes the full ride for a duplicate of the
first (test T4b). The full ride gets onto Strava only when the rider deletes
the first activity there and sends the ride again: after a deletion Strava
took the same file again (test T6b). Bicino can offer that only while it
can see the deletion, which is for the seven days it holds Strava's IDs
(section 6). After that the row reads "Uploaded" and offers no send. So the
phone waits for the pieces it expects.

What to expect comes from the workout. When a recording ends, the recorder
(Watch and iPhone) writes on the workout what it knows about the route:
points were saved, none were saved, or it cannot tell (a recording recovered
after a crash, a write that failed). The workout's statistics say whether
it has heart rate.

A piece that does not show up has two causes that look the same to an app:
it has not arrived from the Watch yet, or Bicino may not read it. iOS tells
an app whether it still has to ask for a read permission, never whether the
rider refused one. The states below keep the two apart as far as that
allows, and say so where they cannot.

**The route.**

- **Route points were saved, the recorder cannot tell, or the workout does
  not say** (a ride from an older Watch app): the ride waits for its route.
  - If iOS says the route permission was never asked, the row says "Allow
    Bicino to read workout routes", with **Allow**.
  - Otherwise the row says "Waiting for the route from Apple Watch".
  - Two hours after the workout reached this phone, the row says "Can't read
    this ride's route" and offers **Check Health access** and **Send without
    map**. An iPhone ride gets this at once, because its route was written
    on this phone; so does a ride the rider picks by hand that ended more
    than two hours ago.
  - **Check Health access** shows where the permission is and says which
    cause is more likely: when Bicino can read the route of a newer ride,
    access is fine and this route has not arrived. The path in the Health
    app, and whether Bicino can open Health itself, are checked on a phone
    when the screen is built; until then the steps are shown as text.
  - Whatever the row says, the ride keeps waiting and goes with its map as
    soon as the route can be read. It never goes without its map unless the
    rider taps **Send without map** and confirms. The confirmation says
    that the ride then stays without its map on Strava.
- **No route points were saved** (location or route access was off): there is
  no route to wait for, and the ride is sent without a map. In test T4
  Strava took such a file, and the activity showed heart rate and no map.
  Strava's upload page says it marks a file without positions as a
  stationary ride; whether it did is not recorded yet.

**Heart rate.** A ride whose statistics show heart rate is sent with it.
Samples from the Watch can arrive after the workout, and after the route.
A ride can also end with a gap in them: the sensor lost contact, or the ride
ended in a long pause.

- The samples count as arrived when the last one lies within a minute of the
  end of the last stretch of riding.
- Otherwise the ride waits, reading again at every wake from Health, until
  30 minutes after its other pieces were ready. Then it goes with the
  samples that are there. A ride with a route and no readable samples goes
  without heart rate then, and the rides section says so once, with **Check
  Health access**.
- A ride without a route needs heart rate to show anything. With no samples
  its row says "Waiting for heart rate from Apple Watch", and after two
  hours "Can't read this ride's heart rate", with **Check Health access**.
  It is never sent empty. A ride with no route and no heart rate in its
  statistics is not sent, and its row says so. If that was decided in the
  ride's first minute, one more pass is scheduled within the 30 minutes.
  After that its row offers **Upload**, for samples that came late.

### 4. The file

- TCX with `<Creator><Name>Bicino One</Name></Creator>` (section 9),
  one lap for the ride, one track per stretch between pauses,
  position, elevation, time, distance and heart rate per point. The lap
  carries Health's distance and calories and the time spent moving.
- Compressed with gzip (`tcx.gz`).
- Test uploads during development use `visibility=only_me`. Real uploads
  leave visibility to the rider's Strava default.

### 5. Upload, and proving it arrived once

The app sends the file; Bicino's server keeps track of every send and settles
every ride. Only the server can check while the phone is off, receive
Strava's webhooks, and see the whole app's share of Strava's limits.

**One ride, one grant.** The server keeps one row per ride and gives at most
one grant for it at a time. The database guarantees both, not the order in
which code happens to run. Nothing at Strava stands behind this rule: in
test T3 two posts of one file at the same moment became two activities.

- A request names the ride by its Health UUID and its start and end time.
  The server looks for the rider's ride with that UUID, then for one whose
  start and end both lie within a second of the request's, and creates the
  ride only if neither exists. Looking and creating happen in one SQLite
  write transaction (`BEGIN IMMEDIATE`). SQLite lets one writer in at a
  time, across the API and the maintenance process, so two requests that
  arrive together are answered one after the other, and the second finds
  the first one's row. A lock inside one process would not do.
- The first request's UUID names the ride at Strava for good:
  `external_id = bicino-<that uuid>`. A phone that knows the ride under
  another UUID is told this `external_id` and uses it. The server remembers
  every UUID a ride was asked for under (a UUID belongs to one ride; the
  database refuses it a second time), and settles the ride by its one
  `external_id`, whichever phone wakes up.
- A grant is open until the phone reports on it, or until six hours have
  passed without a report. A unique index over open grants makes the
  database refuse a second one for a ride. The grant is created in the same
  transaction that found the ride. While a grant is open, or the ride is
  being confirmed, every other request for it is answered "being sent" or
  "being confirmed", without a grant.

**Whose Strava account.** Every ride in a phone's record belongs to the
authorization under which it was queued. The phone stores that
authorization's ID (section 1) with the ride and sends it with every
request. The server gives a grant only for the authorization that is
current on that phone.

- The same authorization: nothing to ask. A rider who signs in again while
  the authorization still exists, to widen permissions or on a second phone,
  keeps the ID, and rides waiting for the permission go on by themselves,
  unless they ended more than 90 days ago (section 7).
- Another authorization: nothing goes out without the rider's answer. That
  is the case after another Strava account was connected on this phone, and
  after a revocation followed by a new sign-in, because the server deleted
  what could tell whether it is the same rider. (A disconnect in Bicino
  clears the phone's record, so it leaves no rides behind.)
  - Rides that were waiting are held. The app asks once, naming the account
    that is connected now: "Rides were waiting before you connected this
    Strava account. Send them to <name>? A ride that another iPhone already
    sent can appear on Strava twice." **Send** binds them to the new
    authorization. **Don't send** leaves them "Not sent". A ride that may
    already be on Strava is not part of this question: its own row offers
    **Send again**, with the duplicate warning. A ride the rider declined
    here can still go with its own **Upload**, which warns the same way.
    **Send** chooses the account and is no request for a single ride, also
    where the rider had asked for that ride under the earlier
    authorization. A ride the server already settled under the new one needs
    its own **Send again**.
  - **Upload** and **Send again** on a single ride that is bound to another
    authorization ask the same way, for that ride.
  - The request carries the ID of the authorization the rider chose.
    The server checks this ID against the phone’s current link again when
    granting. A mismatch always needs a new choice, even with
    `riderChoseAccount`. The phone checks the ID again before posting.
- A ride bound to another authorization shows nothing of Strava's on this
  phone. When the phone learns of the change it drops that ride's Strava
  numbers and link: a ride that was on Strava reads "Uploaded", one that was
  being confirmed reads "Couldn't confirm". The phone asks the server about
  a ride only under the authorization the ride is bound to. The server goes
  on settling it for the other phones of that authorization.
- After a revocation the server no longer knows what another phone sent. A
  held ride that goes out on **Send** meets Strava's own duplicate check,
  which refused a second file at the time of an existing activity (tests
  T2 and T5). The ride also carries the same `external_id` where Health
  gave both phones the same UUID for it, as it did for five rides in test
  T9. The check is a guard and not proof, which is why the question warns:
  it missed two sends at the same moment (T3), and it no longer knows an
  activity the rider has deleted (T6b).
- The safeguard keeps nothing of Strava's. The ID is Bicino's own. The
  server reads the account's name from Strava for the question, once, and
  stores it nowhere. If that read fails, the question says "the Strava
  account connected now".

**Sending.**

1. The app asks the server for a send: the ride's UUID, its start and end
   time, the authorization ID stored with the ride, the ID of the phone's
   own record file, whether that record shows an earlier send of this ride
   as started (by this phone, or as the server told it), whether the rider
   asked for this send (Upload, Send again, Send without map), and whether
   the rider chose the account connected now for it. The
   server answers with a grant (an access token, an attempt number and the
   `external_id` to use), or with "already on Strava", "being sent", "being
   confirmed", "couldn't confirm", "deleted on Strava", "needs the rider's
   OK", "too old to send unasked" or "wait until". Nothing leaves the phone
   without a grant.
   - A grant belongs to the phone, record file and original workout UUID.
     The phone stores a fresh `requestId` UUID before asking and uses it
     again if the answer is lost. An identical request can recover the same
     open send ID and attempt under the same authorization and token revision,
     until the phone marks the send started. That includes **Send again**: the
     server keeps what the request said of earlier sends, and a request that
     says something else is not identical. A closed key cannot create a
     second send. Older clients without request IDs wait for a report or
     settlement if an open grant exists. Deploy the server first.
   - If the record shows an earlier send and the server has no row for the
     ride, the answer is "couldn't confirm". Only the rider's own request
     gets a grant then.
   - A ride that ended more than 90 days before the request reached the
     server gets a grant only when the request says the rider asked for
     this send, or chose the account connected now for it. Otherwise the
     answer is "too old to send unasked" (section 7).
   - A ride that is "Deleted on Strava" gets a grant only when the request
     says the rider asked for this send. Otherwise the answer is "deleted
     on Strava", on every phone of the rider.
   - The server counts the grants it gives against Strava's limits and says
     "wait until" before Strava would refuse.
2. The app stores "sending", then posts the file:
   `POST https://www.strava.com/api/v3/uploads`, multipart, `data_type=tcx.gz`,
   `external_id` as the grant names it, `sport_type=Ride`. No name,
   description, trainer or commute.
3. The app reports what happened, and repeats the report until the server has
   it. A report is one outcome from the table below and the numbers in
   Strava's answer: the upload ID, and the activity a duplicate answer
   names. Strava's wording is not passed on.
   - "Never started": no byte of the file left. The connection failed first,
     background time ran out, the record could not be saved, or the grant
     never reached the phone. Only an explicit report for that exact send
     ID and record file can free the ride immediately. A later request is
     never proof. The file gets its "sending" mark before any
     byte leaves, and a reinstalled or restored phone starts a new file
     (section 6), so it cannot say it. "Never started" frees the ride at
     once.
   - Unclear: a timeout, a lost connection after bytes left, a server error,
     or an answer the table does not know.

   If no report ever arrives, the grant ends after six hours and the send
   counts as unclear.

**What Strava's answers mean.** One table for the answer to the post and for
the upload status. The first row that fits decides.

| Strava's answer | In the answer to the post | In an upload status |
| --- | --- | --- |
| "The created activity has been deleted." in `status` or `error`, with or without an activity ID | Deleted on Strava | Deleted on Strava |
| "duplicate of" in `error`, in `status` or in the codes of Strava's error envelope, whatever the HTTP status, with an activity number | The duplicate rule below | The duplicate rule below |
| "duplicate of" without a number that can be read | The duplicate rule, without a number | The duplicate rule, without a number |
| An activity ID | On Strava | On Strava |
| An upload ID and no error | Being confirmed | Still being confirmed |
| An `error` the table knows as a problem with the file | Not sent: Strava could not read the ride | Not sent: Strava could not read the ride |
| Any other `error` text, or on an answer that is not 2xx and has no `error`, any `status` text (Strava's uploads page says a refused post describes its error there) | Unclear | Unclear |
| 400, 409, 413, 415 or 422 without such text | Not sent: Strava did not accept the file | Does not occur; unclear if it does |
| 401 or 403 | Strava took nothing. A refused token, below | The server checks the connection, below. The ride's state stays |
| 429 | Strava took nothing. Strava's limits, below | The read is repeated when the window ends. The ride's state stays |
| 404 | Unclear | No answer for this upload; the list read decides |
| A timeout, a lost connection after bytes left, a 5xx, a 2xx without an upload ID, anything else | Unclear | The read is repeated. The ride's state stays |

- A row decides the send it answers. A ride with an earlier send that is
  still unclear keeps that send's state: "Not sent" for the second try does
  not say the first one failed.
- Wording is matched after JSON and HTML escapes are undone and without
  regard to case. The activity number is taken from the text or from a link
  in it.
- The known file problems are a short list in the shared file below. It
  starts with what Strava's pages and the Strava test show. A wording that
  is not on it is unclear, not "Not sent": it could be a duplicate or a
  deletion in new words.
- The app reads the post's answer and the server reads the upload status, so
  the table is built twice. One shared file of test answers keeps the two
  alike: every row, in plain, JSON-escaped and HTML-escaped form, and both
  test suites must pass it.
- The rider sees Bicino's own words for an outcome, from a fixed list that
  can be translated. Strava's wording is never stored, shown or logged. An
  answer the table does not know is counted on the server, by HTTP status
  and place, so a change at Strava shows up. New wording is then learned
  with the probe on a test account, not from riders' answers.

**Webhook events are prompts, not proof.** Strava does not sign them, so
anyone who learns the callback address could post one.

- The callback address contains a long random secret and is never logged. An
  event counts only if it arrives there, carries Bicino's `subscription_id`
  and names a connected athlete. Anything else is answered and dropped.
- With one sign-in (section 1), Strava sends activity events for every
  connected rider, uploading or not. An event that concerns no send and no
  claim of Bicino's is answered and dropped: nothing is read and nothing is
  kept. For a rider who has sent no ride, that is every activity event.
- Strava's events carry no upload ID (its webhook page lists `object_type`,
  `object_id`, `aspect_type`, `updates`, `owner_id`, `subscription_id` and
  `event_time`; read 2026-12-12). So no event is taken at its word. A create
  event for a rider who has a ride being confirmed, or one "Couldn't confirm"
  from a send in the last seven days, makes the server read that activity
  once and compare its `external_id` and `upload_id` with the ride's. A
  create event for any other rider is dropped unread.
- Every other event only makes the server ask Strava. The two things it
  does before the answer can do no harm: a delete event hides the link of
  the claim it names, and ends a claim about another activity, which no
  check could renew ("What Bicino says about Strava is looked at again").
  - A revoked-access event counts once Strava definitely refuses the rider's
    refresh token. An error that may pass is asked again.
  - A delete event counts once the ride's upload status says the created
    activity has been deleted, which needs only the upload permission. For a
    rider who granted `activity:read_all` it also counts once reading the
    activity answers "not found". Without that permission "not found" can
    also mean the rider set the activity to Only You, so by itself it
    changes nothing.

**Settling** (server). Only positive evidence settles a ride: Strava naming
the ride's own upload or activity. A search that finds nothing proves
nothing. The file may still be in Strava's queue, the activity may not be
visible yet, or the rider may already have deleted it. Waiting longer does
not turn an empty search into proof.

- A create event as above: on Strava, with that activity, after one read of
  it. For most rides this is the only evidence needed.
- `GET /uploads/{id}`, if the send has an upload ID and no event arrived: 1,
  5, 15 and 30 minutes after the send, then hourly for three days. The table
  above says what each answer means.
- "Duplicate of activity N", wherever it arrives. If N is the activity the
  server already holds for this ride, on Strava. Otherwise the server reads
  N once. If N carries the ride's `external_id` or one of its upload IDs,
  on Strava, as N. If it does not, or Strava says N is not there or may not
  be read, the ride becomes "Strava already has an activity at this time",
  with a link to N, and is never sent again by itself. A passing error (a
  429, a server error, no connection) is not an answer: the read is tried
  again.
  - One case is not a claim. For a rider who granted `activity:read_all`,
    "not there" means N is deleted, and Strava's check has not let go of it
    yet. The ride is then "Not sent", with the reason "Strava has not
    finished deleting an earlier activity at this time", keeps no number,
    and offers **Send again**. It is not sent again by itself either.
- A duplicate answer without a number. If the server already holds an
  activity for this ride, on Strava. Otherwise one list read, where the
  rider allows reading: a match settles the ride. Without a match the ride
  becomes "Strava already has an activity at this time", without a link.
- A list read, if the send has no upload ID or its status answers 404:
  `GET /athlete/activities` from 48 hours before the ride's start to 24 hours
  after its end, every page, at 3 minutes, 30 minutes, 2 hours and 6 hours.
  The window is that wide because a hidden start time comes back as
  midnight. A match is an activity whose `upload_id` is one of the ride's,
  or whose lowercased `external_id` contains the UUID in the ride's
  `external_id`. A match settles the ride. No match settles nothing.
- When the reads are used up, the ride becomes "Couldn't confirm": after the
  last list read, or after three days of upload status without a final
  answer and one list read. A send without an upload ID from a rider who
  granted no activity reading gets there at once.
- "Couldn't confirm" gives way to good news. A matching create event later,
  or a match when the server looks again (below), still makes the ride "On
  Strava".

**Nothing is sent again because a search came back empty.** The server never
asks a phone for a second send. A ride goes out again by itself only when it
is certain that Strava took nothing from the last try:

- the phone reported "never started": no byte left, so there is nothing to
  find;
- Strava refused the post itself, with 429 (its limits) or with 401 or 403
  (the token). It says itself that it took nothing.

Everything else waits for the rider. "Couldn't confirm this ride on Strava"
offers **Open Strava** and **Send again**. **Send again** asks first:
"Check Strava first. If this ride is already there, sending it could create
a duplicate activity." **Upload** and **Send without map** ask with the same
warning, also for a ride that was skipped, declined or never seen here: the
server takes any tap on one ride for the rider's consent to a possible
duplicate, and this phone cannot know what another one sent. The warning is
part of the question that each of them asks anyway, not a second one.
Strava's own duplicate check is a last guard, not the proof: it
refused a repeat of an existing activity (tests T2 and T5), and it missed
two sends at the same moment (T3). This should be rare: a send is unclear
only when the answer to the post is lost, and the create event or the first
list read settles most of those.

**What Bicino says about Strava is looked at again.** Strava's policy gives
48 hours to reflect a deletion, and a delete event can be lost. So every
claim that an activity is on Strava, with its link, carries the time Strava
last confirmed it and holds for 24 hours from then. There are two such
claims: "On Strava", and "Strava already has an activity at this time".

- The phone shows the claim and its link only inside those 24 hours. It
  counts them on its own clock from the moment it received the confirmation,
  less the age the server reported with it. A clock that reads earlier than
  that moment counts as outside, and a claim that has run out on a phone
  stays out until the server confirms it again. So a clock that runs slow
  or fast, by however much, and a phone that is offline stop claiming in
  time.
- Outside the 24 hours "On Strava" reads "Uploaded", with its date and no
  link. "Strava already has an activity at this time" reads "Not sent:
  Strava had another activity at this time", without a link, and offers
  **Send again**. The server and the phone then drop that other activity's
  number.
- When the rides section comes on screen, the server looks again at that
  rider's rides whose confirmation is older, while it still holds their IDs
  (section 6): one upload-status read each, the newest ten, each at most
  once an hour. "Ready" renews the 24 hours. "Deleted" makes the ride
  "Deleted on Strava". Rides in "Couldn't confirm" get the same look, a list
  read where there is no upload ID. The claim about another activity has no
  look of its own: the ride's upload status says "duplicate" for good, so
  that claim simply runs out.
- Without read budget the look is skipped, and the rows stay "Uploaded".
- A delete event that names an activity Bicino has a claim about hides
  that claim's link at once, before any check: hiding it early does no
  harm.
  - For "On Strava" the check then decides, as under "Webhook events":
    "Deleted on Strava", or the claim and its link again.
  - For "Strava already has an activity at this time" there is nothing to
    check and nothing to renew. The claim ends as it does after 24 hours:
    "Not sent: Strava had another activity at this time", with **Send
    again**, and the other activity's number is dropped. The ride was never
    on Strava, so it never reads "Deleted on Strava".
- When a ride becomes "Deleted on Strava", the server and the phone drop
  Strava's IDs for it at once. The row offers **Send again**, and the ride
  is never sent again by itself (step 1 of "Sending" above). In test T6b
  Strava took the file again once the upload status said deleted. A ride
  that got this state from an activity read may be refused for a while
  longer; the duplicate rule above says what its row reads then.
- The Strava test showed that the upload status reports a deletion (T6b
  and T7), so the look needs no activity read. How soon after the deletion
  it does so is not measured yet; in part 1 it was under 13 minutes.

**Strava's limits.** Strava counts requests per app in two windows: a quarter
hour, ending at :00, :15, :30 and :45, and a day, ending at midnight UTC.
Every answer carries the app's usage and limit for both. A 429 means a
window is full. On the post it also means Strava took nothing, so the ride
is pending again. On one of the server's reads the read waits and the
ride's state stays.

- Which window: the one whose usage has reached its limit in the 429's own
  headers. The ride waits until that window ends: the next quarter hour, or
  midnight UTC. A daily 429 is not tried again before midnight UTC. Without
  usable headers the phone asks the server. If the server does not know
  either, the wait starts at a quarter hour and doubles, up to midnight UTC.
- A 429 is not a failed try, and there is no count of tries for it to use
  up. A ride that has waited seven days this way becomes "Not sent", with
  the reason "Strava's limit for Bicino was reached", and the rider can
  upload it by hand.
- Pausing every rider needs evidence the server can trust: the usage numbers
  on its own calls to Strava, and the grants it gave. While those show a
  full window, send requests are answered "wait until" its end.
- A phone's report of a 429 holds only that rider's sends, until the end of
  the window it names. It also makes the server check the usage numbers on
  its own next call, with one extra read at most. No phone can hold another
  rider's rides.
- The settle job uses at most a fifth of each read window. The looks above
  come after it. Both stop on a 429 until its window ends.

**A refused token.** When Strava answers the post with 401 or 403, it took
nothing. The ride waits for the permission, and the app reports the refusal.
The server then checks the connection with Strava.

- The connection stands and upload is still allowed: the token had run out
  or been replaced. The ride gets one new grant. A second refusal in a row
  leaves it waiting, with "Reconnect Strava to upload".
- The permission to upload is gone: upload stops as in section 1. The
  ride waits, and goes on by itself after a sign-in under the same
  authorization that grants it again, on any of the rider's phones.
- The connection is revoked: it becomes "not connected" on that rider's
  phones, and the server deletes what it holds for the rider (section 6).
  Each phone keeps its record, without Strava's numbers, and its switch
  turns off (section 1). Rides that were
  waiting stay bound to the authorization that ended, so after a new sign-in
  they are held for the rider's answer ("Whose Strava account", above). A
  ride that was being confirmed becomes "Couldn't confirm": the phone's
  record shows it as sent and the server no longer knows it, so it is never
  sent again by itself.

A 401 or 403 on one of the server's own reads leads to the same check and
leaves the ride's state as it is, unless the connection turns out revoked.

### 6. Records

**Phone**, one small JSON file readable after the first unlock, per Health
workout UUID: state (pending, waiting for a piece, waiting for the
permission, held for the rider's answer, sending, confirming, done, deleted
on Strava, another activity on Strava, couldn't confirm, failed, skipped),
the creator label used, the authorization ID the ride is bound to, the `external_id` the server named,
the next allowed attempt (never more than a day ahead), the reason as one
of Bicino's own outcomes, and for seven days Strava's activity ID with the
moment this phone received Strava's last confirmation of it. The upload
switch, the date it was turned on and the authorization ID it was turned
on under live in the same file. The file has its own random ID and is left
out of backups, so a reinstalled or restored phone starts a new one; the ID
also changes whenever the record is cleared or rebuilt. The app learns each
ride's state from the server when it opens, wakes or finishes a send.
Finished rides are
dropped after 180 days or past 200, and the file keeps the end time of the
newest dropped ride so it never takes those rides again (with a one-second
margin, because stored dates come back a fraction off).

**Server**, per authorization and ride, shared by that rider's phones: every
UUID the ride was asked for under, its `external_id`, start and end time,
each grant with its attempt number and the phone and record file it was
given to, upload IDs and outcomes, the activity ID with the time Strava last
confirmed it, the state.

- Strava's upload and activity IDs are removed seven days after Strava gave
  them, on the server and on the phone, and at once when the ride becomes
  "Deleted on Strava". Settling is over by then. What stays is Bicino's own
  record: the UUIDs, the times, the grants, their outcomes and the state.
- Nothing else Strava returns is stored, and none of its wording. List and
  activity reads are compared and thrown away. Outcomes are kept as Bicino's
  own codes, in rows and in logs.
- A row is deleted 180 days after its ride is settled, or after its last
  send if it never is. That is twice the 90 days in which a ride can go out
  without the rider (section 7). So a phone that asks by itself for a ride
  another phone sent always finds the row, however long it was away and
  whatever the two phones know of each other. The phone keeps a ride as
  long, so a ride the rider can still act on is not unknown to the server.

**Disconnecting and revoking, and what the rider is told.** Removing records
from one phone and deleting them on the server are two events, and each has
its own confirmation.

- A phone that disconnects clears its own record at once and says:
  "Strava upload records were removed from this iPhone." The disconnect
  also removes every imported Strava route and reload reference from
  iPhone and Apple Watch, as **Disconnect Strava and Delete Data** does
  today (`StravaIntegrationCoordinator.swift:347-349`), and says that too.
- While other phones of the rider stay connected, the server keeps the
  authorization and its rows for them. The phone says so, "Strava is still
  connected on 1 other iPhone", and offers **Disconnect everywhere**. The
  same button is on the Strava page of every connected phone (section 8).
- **Disconnect everywhere** ends the authorization for all phones: the
  server asks Strava to withdraw Bicino's access and deletes everything it
  holds for the rider. The other phones read "not connected" when they next
  reach the server. This is the rider's way to delete the server's data
  when a phone is lost, erased or no longer has the app.
- A phone that has not reached the server for 180 days counts as
  disconnected: the server removes its link to the authorization. So a
  phone that is lost, erased or without the app cannot keep the rider's
  data on the server for good, also when it was the rider's only phone.
  - When that leaves no connected phone, the server deletes everything, as
    below.
  - A phone that comes back later reads "not connected", for route import
    as well, and says why: "Strava was disconnected because Bicino was not
    used on this iPhone for six months." It keeps its record without
    Strava's numbers, and its switch is off (section 1).
  - Its new sign-in makes a new link, and the phone starts again like one
    connected for the first time: of the rides that are not in its record,
    it takes by itself only those that end after the rider turns the
    switch on again (section 7).
  - Rides its record holds as waiting follow the rules for every phone. If
    another phone kept the authorization alive, the sign-in keeps its ID
    (section 1): a waiting ride that ended in the last 90 days goes on by
    itself and meets the server's row if another phone sent it, and an
    older one goes out only when the rider asks (section 7). If no phone
    kept it alive, it is a new authorization, and the waiting rides are
    held for the rider's answer (section 5).
  - 180 days is long enough for a winter without riding. It is a number
    Chris can change.
- When the last connected phone disconnects or is counted as disconnected,
  or **Disconnect everywhere** is used, or a revocation on strava.com is
  confirmed, the server deletes everything it holds for the rider: the
  authorization with its athlete number and tokens, and all rows. It keeps
  only the ended authorization's own ID, why it ended (one of Bicino's own
  codes) and when it ended and was deleted, for 90 days, so that it can say
  so and why.
- Only the server's answer that the deletion is done lets the app say:
  "Bicino's server deleted your Strava connection and upload records." A
  phone that was offline says it when it next reaches the server, and not
  before. A phone that cannot reach the server after its own disconnect
  says that the server has not confirmed yet.
- A phone that learns of a revocation removes Strava's numbers from its
  record, turns its switch off (section 1) and keeps the rest.

**Webhook.** One subscription for Bicino's Strava app, on production;
development forwards to it as it does for sign-ins. Events are acknowledged
within two seconds and handled after. Strava retries an event only three
times, and riders report missed events, so no ride depends on an event
alone: whatever an event can settle, the reads above settle too. A delete
event lost after a ride is settled is covered by the 24-hour rule in
section 5. A delete event for an activity whose ID is already removed
changes nothing: that row reads "Uploaded".
Section 5 says what each event may do: a create event can settle a ride; a
delete event hides a link at once and ends the claim about another
activity, and changes an uploaded ride's state only after Strava confirms
it; an `authorized = "false"` event acts only after Strava confirms it.

### 7. Automatic upload

- A Health observer for workouts, workout routes and heart-rate samples with
  background delivery, installed in `AppDelegate`. This is what wakes the
  iPhone app for a Watch ride and for its late pieces. iOS may hand over
  heart-rate samples no more often than hourly.
- Upload is forward only. A phone takes by itself only rides that ended
  after its switch was last turned on, and rides its record already holds
  as waiting, which stay bound to their authorization (section 5). Older
  rides are listed with **Upload**. That includes the rides between a
  sign-in for route import and the day the switch is turned on.
  - The switch stays on when only a permission is lost (section 1), so
    rides that end meanwhile are taken and wait.
  - The switch turns off when the phone's connection ends. So a phone that
    reconnects after a revocation, or after it was counted as disconnected
    (section 6), sends nothing by itself that another phone of the rider
    may have sent before: it takes rides again only once the rider turns
    the switch on, and only those that end after that.
  - After a revocation, rides it held go out only on the rider's answer
    (section 5, "Whose Strava account").
- Nothing older than 90 days goes out by itself, on any phone. A ride that
  ended more than 90 days ago is sent only when the rider asks: with
  **Upload**, **Send again** or **Send without map**, or with **Send** to
  the question about another Strava account.
  - Such a ride that is not in the record yet is listed with **Upload**.
  - One the record holds as waiting keeps its note and its actions. When
    it could go out at last, it reads "Not sent: waited longer than 90
    days", with **Upload**, instead.
  - The server enforces the same limit by its own clock (section 5), and
    keeps a sent ride's row for 180 days (section 6). So a request that
    comes without the rider always meets the row of a ride that another
    phone sent.
  - Past 180 days the row may be gone. A ride that old still goes out
    only when the rider asks, and then Strava's duplicate check is the
    guard, as it is for rides from before the connection.
- Pending rides are also tried when a Bicino recording finishes, when the app
  comes to the foreground and when the phone is unlocked.
- A scheduled background refresh retries rides that are waiting: no network
  where the ride ended, a piece from Health that had not arrived, the end
  of the 30 minutes for heart rate, Strava asking Bicino to wait, a ride
  being confirmed. iOS decides when it runs, so a ride whose wait is over
  can go out later than that. Opening the app always tries.
- Every pass holds background time from the system until it ends. In the
  background a file is not started with less than 20 seconds of that time
  left, and no grant is asked for it. Reports and ride states still go out.
  When the time runs out, nothing more is started and Health gets its
  answer at once.

### 8. Where Strava sits in the app

The Settings screen has no "Strava" row that opens a Strava screen, as the
stopped branch had (decision 15). Strava has three places: the profile
page for the connection, a section of the Settings screen for the rides,
and a menu in that section's heading for the upload settings. Chris set
these places. What this section adds to his words is listed at its end.

**The connect sheet.** Every way in shows the same two things: the text of
section 1, and the **Connect with Strava** button, which leads straight to
Strava's authorize page. The import sheet has that button today
(`StravaRouteImportView.swift:102-107`) and gets the text with it; the
other ways in open a sheet with the same content. Below, both are "the
connect sheet".

**The connection: the profile page** ("Profile, Friends & Group Rides").

- A rider signed in to Bicino sees **Connect Strava** there: a row with
  Strava's mark that opens the connect sheet. A rider who is not signed in
  to Bicino does not see it.
- Once Strava is connected, the profile page has a row "Strava" that opens
  the Strava page. A rider signed in to Bicino sees it in place of
  **Connect Strava**. A rider who is not signed in sees it too, on the
  same page, whatever that page shows about the Bicino account: that
  rider connected from **Import from Strava** or from the Rides section,
  or signed out of Bicino or deleted the Bicino account afterwards (next
  bullet).
- **The Strava connection belongs to the phone, not to the Bicino
  account.** The server holds it under the phone's installation
  (`StravaIntegrationClient.swift:162`), and neither **Sign Out** nor
  **Delete Bicino account** touches it (`SocialCoordinator.swift:576-637`).
  So after either one Strava stays connected, the upload switch stays as
  it is, rides go on being sent and the "Strava" row stays. The footer
  under those two buttons says today what the deletion covers
  (`SocialProfileEditor.swift:58`). While Strava is connected it gets one
  more sentence: Strava stays connected on this iPhone, and **Disconnect
  Strava and Delete Data** on the Strava page ends that.
- The Strava page shows which permissions were granted. While one is
  missing, or this phone's own sign-in is not confirmed, it says what that
  costs and offers **Reconnect Strava**, which opens the connect sheet. It
  also has the link to the rider's Strava account and the support contact
  (section 10), **Disconnect Strava and Delete Data** with the two
  confirmations of section 6, and **Disconnect everywhere**.
- **Disconnect Strava and Delete Data** keeps what the import sheet's
  button of that name does today: it removes every imported Strava route
  and reload reference from iPhone and Apple Watch. It now removes the
  upload records as well (section 6), and its confirmation names both.
- **Import from Strava**, in Saved Routes, is a way in for a rider
  without a Bicino account, as the Rides section is: it opens the connect
  sheet when Strava is not connected. Whenever Strava is connected, the
  import sheet has a row that opens the Strava page, in place of its own
  disconnect button. Today that button shows only while the route
  permission is granted (`StravaRouteImportView.swift:17`). The row shows
  without that permission too, so a rider who unticked it still reaches
  the page.
- **When the connection has ended**, there is no Strava page. What section
  6 has to tell the rider then is a note: why Strava is not connected (a
  revocation, **Disconnect everywhere** on another phone, six months
  without use), and the server's confirmation that its data is deleted,
  when that arrives later. The note shows in three places until the
  rider dismisses it: above the rows of the Rides section, in the import
  sheet, and on the profile page where the "Strava" row stood. For a rider
  signed in to Bicino that place is under **Connect Strava**. A rider who
  is not signed in sees the note there with no row beside it, and in the
  other two places.

**The rides: a section of the Settings screen**, with the heading "Rides",
placed after Saved Routes. It is a list of rows, whatever the grid or list
choice of those two sections.

- It lists the rider's Bicino rides from Health, newest first: ten, and a
  **Show More** row that adds ten more each time. Every rider sees it,
  with or without a Strava connection or a Bicino account. With no ride to
  show it says "No rides yet", and where Health access for Bicino can be
  checked, because iOS does not say whether a read was refused.
- A row shows the ride's date, distance and time, a short state note in
  Bicino's own words, and the action that fits.
- The state notes:
  - waiting for a piece: "Allow Bicino to read workout routes", "Waiting for
    the route from Apple Watch", "Can't read this ride's route", "Waiting
    for heart rate from Apple Watch", "Can't read this ride's heart rate";
  - on its way: "Waiting" (not tried yet), "Reconnect Strava to upload",
    "Waiting for your answer" (another Strava account), "Waiting for Strava"
    (a limit), "Sending", "Sending from another iPhone", "Confirming with
    Strava";
  - settled: "On Strava" for 24 hours after Strava last confirmed it, then
    "Uploaded" with its date and no link; "Deleted on Strava"; "Strava
    already has an activity at this time", also for 24 hours; "Couldn't
    confirm"; "Not sent" with its reason; "Not uploaded" for a ride below
    the minimums, from before upload was turned on, or more than 90 days
    old when this phone first saw it.
- The actions: Allow, Check Health access, Reconnect Strava, Upload, Send
  again, Send without map, View on Strava, Open Strava. **Upload** carries
  Strava's mark, the one **Import from Strava** uses.
- **Show More** can reach a ride whose record has run out (180 days,
  section 6). It is listed like a ride Bicino never sent, with **Upload**.
  If it is still on Strava, Strava refuses it as a duplicate, and the
  duplicate rule of section 5 says what the row reads then.
- **The footer says what is sent.** It names everything the file of
  section 4 carries to the rider's Strava account: the route with its
  elevation, the time, distance, heart rate and calories, and the device
  name of section 9. It also says in one line whether rides are sent by
  themselves and with which minimums. So a ride sent by hand is always
  sent from a screen that says what is sent (section 1), and the switch's
  state shows without opening the menu.
- **Without a Strava connection**, **Upload**, **Send again** and **Send
  without map** open the connect sheet. The sign-in it leads to does not
  itself send that ride: afterwards the row still offers its action, and
  the rider taps it again. If the rider leaves the sheet, nothing is
  queued. Rides that were already waiting for the permission are another
  matter: they go on after a sign-in as sections 1 and 5 say. A rider
  without a Bicino account gets the same sheet: it opens for them as for
  everyone else, and Bicino asks for no sign-in of its own first
  (decision 15).
- Above the rows, when there is one: a note that concerns every ride
  (Health is locked, the record cannot be saved, upload is paused), the
  note about an ended connection, "Upload is off. Turn it on to send new
  rides to Strava." after the switch turned off by itself (section 1), the
  heart-rate note of section 3, and the question about rides waiting for
  another Strava account.
- While the server's `off` switch is set (section 1), the rows keep their
  notes, and **Upload**, **Send again** and **Send without map** are
  disabled. The upload switch can be turned off and not on. The note above
  the rows says that upload is paused.

**The upload settings: a gear icon** at the right of the section's heading.
It opens a menu with three entries:

- **Upload Rides to Strava**, off by default. Turning it on explains what is
  sent and asks for the Health route permission. It opens the connect
  sheet only in the cases of section 1, for a rider with or without a
  Bicino account.
- **Minimum Distance**.
- **Minimum Time**.

**Strava's marks.** They follow Strava's brand guidelines ("What we know").

- Bicino's own rows carry Strava's mark the way **Import from Strava** does
  today: **Connect Strava**, the "Strava" row and **Upload**. The mark is
  not changed, stands apart from Bicino's name and logo, and is no more
  prominent than they are.
- Only the button on the connect sheet reads "Connect with Strava", and it
  links straight to Strava's authorize page.
- The link to a ride's activity reads "View on Strava", bold, underlined
  or in Strava's orange. The links to imported routes use the same words
  today; their type is checked with it.
- Step 5 builds to these rules and step 7 checks them. If Strava's review
  objects to the mark beside **Upload**, the button reads "Upload to
  Strava" without it.

**Added to Chris's words.** These are the plan's own and his to change:

- the connect sheet, and **Connect Strava** as a row that opens it instead
  of leading to Strava at once;
- the "Strava" row and the Strava page, and the import sheet's row to it;
- the heading "Rides", its place, and rows instead of a grid;
- the footer and the notes above the rows;
- what the section shows with no ride, for a ride whose record ran out,
  and while upload is paused;
- "View on Strava" for the link to an activity, and the fallback "Upload
  to Strava";
- one disconnect for imported routes and upload records;
- that a sign-in opened from **Upload**, **Send again** or **Send without
  map** does not itself send that ride;
- the "Strava" row on the profile page for a connected rider who is not
  signed in to Bicino, and the note about an ended connection in its
  place;
- that deleting the Bicino account leaves Strava connected, as signing
  out does, and the sentence in the footer that says so.

**Decided by Chris on 2026-12-12.** For a rider who has neither a Strava
connection nor a Bicino account, **Upload**, **Send again**, **Send
without map** and the switch open the connect sheet, as they do for a
rider with an account. The other choice was to ask for the Bicino sign-in
first. So no rider needs a Bicino account to upload rides. **Connect
Strava** on the profile page stays for riders signed in to Bicino, as he
set it.

### 9. The device label

Every workout recorded by Bicino uses `Bicino One` in the TCX or GPX file,
including iPhone-only and Watch-only rides. Manual, automatic and repeat
uploads use the same label. The phone no longer logs hardware connections
for Strava. Earlier uploads keep their original label until sent again.

### 10. Privacy

- With the rider's consent, the ride goes to Strava.
- Connecting Strava gives Bicino the permission to upload and to read the
  rider's activities, also for a rider who only imports routes. The texts
  say so. Bicino uses them only for rides the rider sends: without such a
  ride the server reads no activity, keeps nothing from Strava's activity
  events and hands no token to a phone (section 1).
- Bicino's server stores, with the rider's Strava athlete number, each
  uploaded ride's workout ID, start and end time and state until 180 days
  after the ride is settled, or after its last send if it never is, and
  Strava's upload and activity IDs for seven days. It never sees the ride
  file and stores nothing else Strava returns, and none of its wording.
  After a deletion it keeps, for 90 days, only its own ID of the ended
  connection, why it ended, and when it ended and was deleted.
- Disconnecting Strava in Bicino stops uploads at once, removes the records
  on that phone and the imported Strava routes on it and on its Apple
  Watch, and deletes what the server holds for the rider once no phone of
  the rider is connected. A phone that has not used Bicino's server for
  180 days counts as disconnected. Revoking Bicino on strava.com deletes
  the server's data as soon as Strava confirms it. The app says in writing
  what was removed on the phone, and separately, once the server has
  answered, that the server's data was deleted (section 6). Activities
  already on Strava stay there; the app says so. **Disconnect everywhere**
  does this from any one phone.
- The Strava connection and what Bicino keeps for it belong to the phone,
  not to the Bicino account. Signing out of Bicino or deleting the Bicino
  account removes none of it. The deletion screen says so and names the
  disconnect (section 8), and the privacy policy says so as well.
- Strava's API Policy also asks for a consent text that names what is
  collected, how, how to withdraw and how to ask for deletion (2.1), a link
  to the rider's Strava account and a support contact (2.4), and Strava's
  brand guidelines (section 4). Step 7 checks the screens against these.
- Update the App Store privacy answers, the privacy policy on bicino.com and
  the Health permission text (PR 1085).

## Strava test, before building on the unknowns

**How.** A debug-only probe inside Bicino Dev (branch
`test/strava-upload-probe`), started with the launch argument
`--strava-upload-probe=<case>` and compiled out of release builds. It is
built from a branch and not merged.

- **Dry unless approved.** A case started alone prints what it would send
  and what would count as a pass, and contacts nobody. A live run also needs
  `--strava-upload-probe-approved=<case>`, which is added only after Chris
  has agreed to that case. `plan` lists every case the same way.
- **The probe build sends no ride of its own.** It is built on the stopped
  screens and automatic-upload code, so that code's sending is switched off
  in it: the upload switch only opens Strava's sign-in, and no ride from
  Health leaves the phone. Only the probe's made-up rides can be sent.
- **Only You comes first.** T1 sends one ride and stops. No other case sends
  anything until Chris has looked at that ride on strava.com and
  `only-you-confirmed` has recorded that it is Only You.
- **Test rides** are made-up loops at ten past three at night, a few days
  back, named "Bicino test ride (delete me)" and sent with
  `visibility=only_me`. Strava's API cannot delete an activity, so Chris
  deletes them on strava.com. A sending case sends once: the send is
  written down before a byte leaves and is not repeated by a second run.
  Only a send of which nothing left the phone, or which Strava refused
  with 401, 403 or 429, can be run again. `forget` starts over.
- **What the probe says.** Every case ends with result lines: PASS, FAIL,
  INFO (a fact the plan needs, with no right answer), UNDECIDED (Strava had
  not finished, which `status` picks up later, or an answer was lost, which
  only a look at strava.com can settle), BLOCKED (a permission or an earlier
  case is missing, or Strava refused the request and took nothing; the case
  can then be run again) or NEEDS-CHRIS (a look at strava.com decides).
- **What leaves the phone.** The lines carry no Strava ID, no token and
  nothing about the account. Of Strava's wording only words from a fixed
  list of ordinary words are printed; every other word and every number is
  blanked, so an activity's title or a name cannot appear. Strava's full
  answers to uploads and status reads stay in a file in the app's own
  folder on the phone, left out of backups. The probe build deletes it
  after seven days, and `forget` deletes it at once. Only the probe build
  does either, so `forget` is run at the end of each part, before another
  build of Bicino Dev is installed over it. Answers that list or describe
  activities are not kept at all.
- **Few requests.** An upload's status is asked at most seven times in a
  row, further and further apart. T8 is the exception: 17 reads in eight
  minutes. The app's shared limits are hardly touched.
- Every result is written into "What we know" in this plan.

Strava's API Policy (5.3) forbids using Strava data with AI tools, and does
not say whether a coding assistant reading a test answer counts. Until Chris
decides that, the result lines are all that leaves the phone.

**Part 1** runs with the server as deployed today. The token can upload, and
cannot read activities.

| Case | Sends | Pass | A fail means |
| --- | --- | --- | --- |
| T1 `only-you` | Ride A, once | Strava creates an activity. Its `external_id` comes back containing the UUID that was sent. The answers carry the usage headers for both windows. Chris sees the ride as Only You, with the device Bicino One | No activity, or not Only You: no further live case, and the probe is fixed first. A missing `external_id` breaks the list-read match. Missing headers leave the doubling wait as the only rule after a 429 |
| T2 `same-again` | Ride A again | No new activity, and the answer names ride A's activity as the duplicate. Records where the answer came (post or status) and whether its text was escaped | Strava's duplicate check is no guard: the warning before **Send again** is the only protection, **Upload** on a ride older than 180 days or from before the connection then needs a warning too, and the outcome table gets the new wording |
| T3 `twice-at-once` | Ride C twice, at the same moment | Both sends get a final answer, and there is exactly one activity | Two sends that overlap can both land, so the one-open-grant rule is the only protection |
| T4 `heart-rate-only` | Ride E: heart rate, no positions | Strava creates an activity. Chris sees a ride without a map, with heart rate, and notes whether Strava shows it as an indoor or stationary ride | Decision 11 cannot use this file. A ride without a route is then not sent, and its row says why |
| T4b `map-after` | Ride E again, now with positions | INFO: refused as a duplicate of ride E, or accepted as a second activity | Accepted: sending the full ride later makes a second activity beside the first, which only the rider can delete, so **Send without map** says so. Refused: a ride sent without its map stays without it until the rider deletes it on Strava. Section 3's waits stand in both cases |
| T5 `same-time` | Ride D: another track at ride A's time, under another `external_id` | INFO: accepted, or refused as a duplicate, and of which test ride | Tells whether "Strava already has an activity at this time" can come from an overlap |
| T6 `after-delete` | One status read, then ride A again. Run after Chris deleted ride A's activity | The upload status of ride A says the created activity was deleted. INFO: whether the file sent again becomes a new activity | The look-again rule reads the activity, not the upload status. If the file is refused after a deletion, **Send again** cannot bring a deleted ride back, and its row must say so |
| T6b `after-delete-settled` | One status read, then ride A again, and only when ride A's upload status says deleted. Added on 2026-12-11, because T6 ran while it was not certain that the activity was deleted | INFO: whether the file sent again becomes a new activity | As T6 |
| T7 `status` | Nothing. One status read per upload, run after an hour, a day, three days and six days | Every upload status still answers. It also picks up rides that were UNDECIDED | The status window in section 5, or the look-again window, shrinks to what Strava keeps. Day seven is not tested: the probe's own records are gone by then |
| T8 `second-phone` | Nothing. Holds one token for eight minutes while Chris signs in on the second phone for routes only, then asks the server for a new token. `second-phone-later`, run after six hours, tests the token the server has refreshed | INFO: the permissions the server reports before and after, whether it saw a new sign-in, and whether the held token, the next token and the refreshed token can still ask for an upload status, which needs the upload permission | Tells what a narrower sign-in does to the rider's permissions. Section 1 stops upload when the new token has fewer |
| T9 `health-ids` | Nothing to Strava. On both phones, prints a fingerprint of the time and of the UUID of the newest Bicino rides | Chris compares the lines: the same ride has the same UUID fingerprint on both phones | Nothing changes: the same-times rule covers it, and every phone uses the server's `external_id`. After a revocation, Strava's duplicate check is then no guard for a held ride |
| T10 | Nothing. Chris reads Bicino's athlete capacity, limits and access tier at strava.com/settings/api | They fit the riders expected | Release gate (section 1) |

**Part 1 ran on 2026-12-11**, with the probe build on the iPhone 13 Pro
and, for T8 and T9, a second iPhone, against the server as deployed. The
facts are in "What we know". This is the verdict for each case.

| Case | Result | What it changes |
| --- | --- | --- |
| T1 | Pass | Nothing. In this test the usage headers for reads came with the status read and not with the post |
| T2 | Pass. The refusal came in the upload status, and its text carries a link | Nothing. The outcome table already reads the number from a link |
| T3 | **Fail**: two activities from one file | Nothing new: the one-open-grant rule was built for this, and it is the only protection (section 5) |
| T4 | Pass. Open: whether Strava labels the ride as indoor or stationary | Decision 11 stands |
| T4b | Refused as a duplicate of the ride without its map | Section 3: a ride sent without its map stays that way. The rider can delete it on Strava and send it again only while Bicino holds Strava's IDs for it, which is seven days |
| T5 | Refused as a duplicate of ride A | "Strava already has an activity at this time" can come from another ride at the same time |
| T6 | No verdict. At 20:08 the status read "ready" and the file was refused as a duplicate, and it is not certain that the activity was deleted by then. At 20:13 the status read "deleted" | Replaced by T6b |
| T6b | The status read "deleted", and the same file then became a new activity | Section 5: "Deleted on Strava" offers **Send again**, only on the rider's request; a duplicate answer that names a deleted activity is not a claim; the look-again rule can rely on the upload status |
| T7 | Pass at 23 and at 100 minutes after the first send | The reads after one, three and six days are still to come |
| T8 | A second phone's sign-in for upload changed nothing. Its sign-in for routes only, from a phone that was not linked, ended upload on the first phone. `second-phone-later` was not run: the server handed out no token to test, and Chris then signed in for upload again | Decision 14 |
| T9 | Pass: the same five fingerprints on both phones | Section 5, "Whose Strava account" |
| T10 | Not read yet | Release gate (section 1) |

Still open from part 1: T7's later reads, T10, the label Strava gives a
ride without positions (T4), and how soon after a deletion the upload
status says so. Part 2 answers the last two: T4 runs again there and T13
reads the label, and the changed T6 measures the delay. What Strava does
to an earlier token when a second phone signs in (T8) stays unknown;
decision 14 does not depend on it.

**Part 2** runs once the server asks for the read permissions and the
webhook exists. It starts over: the phone's test records last seven days, so
the old test rides are deleted, `forget` is run, and T1 and T4 are run
again. T13 runs before T6, and T6 is changed (below); T6b follows it. T11
to T13 are already in the probe and answer BLOCKED until then; T14 to T17
and the changed T6 are added with the server step.

| Case | Sends | Pass | A fail means |
| --- | --- | --- | --- |
| T11 `lost-receipt` | Ride F. The probe hides the upload ID from its own search | A list read finds the ride by its `external_id`, and the row carries the hidden upload ID. Records how long after the send the ride appeared in the list. The first run searches for two minutes; the case can be run again to search later, and fails only when the ride is still missing six hours after the send | The list read cannot settle a lost receipt. Only the create event can, and more rides end in "Couldn't confirm" |
| T12 `lost-receipt-deleted` | Ride G, upload ID hidden. Chris deletes the activity, then the case is run again and searches | The search finds nothing, the hidden upload status says deleted, and nothing is sent again | The live form of the server test for finding R2 |
| T13 `verify` | Nothing | Reading the test activities: ride A is Only You and carries the `external_id` that was sent; ride E has heart rate and no map; the device name is Bicino One. INFO: whether ride E is marked as a trainer ride | As T1 and T4 |
| T6 `after-delete`, changed | Nothing. Chris deletes ride A's activity and starts the case at once. It reads ride A's upload status at most seven times: at the start, then half a minute, 1, 2, 4, 8 and 16 minutes after it, and stops at the first read that says deleted | INFO: how long after the start the status said deleted, or that it did not within 16 minutes; `status` picks that up later | How soon **Send again** works on "Deleted on Strava" (section 5) |
| T14 | Nothing. Events are read from the server's log | A delete event arrives after Chris deletes. INFO: how fast. (Strava's webhook page says a create event carries no `upload_id`, so the server reads the activity; the case no longer asks for one.) | Settling leans on status and list reads |
| T15 `list-window` | Nothing | Which time `before` and `after` filter on, and that a ride with a hidden start time is still found | The window rule in section 5 changes |
| T16 | Nothing. Chris unticks "private" on Strava's consent page | INFO: what is granted, and whether events still arrive | Section 1's words for a missing permission |
| T17 | Nothing | Reading the activity that T5's duplicate answer named | The duplicate rule |
| T8 again | Nothing. Chris signs in on the second phone from **Import from Strava** in the new Bicino Dev; then, while the path for older versions still exists, disconnects on that phone and signs in there for routes only with a build from before this design, as in part 1; then signs in there again with the new one | With the new server the first sign-in asks for the full set, and the first phone still gets a token. After the second sign-in neither phone gets one. After the third the first phone gets one again, with no sign-in there. INFO: whether Strava shows its consent page to a rider who has already granted everything, which decides whether a rider can untick a permission at a later sign-in | Section 1 |

**Not run live: a real 429.** Reaching one means using up the app's shared
limit, which would pause every connected rider. The 429 rules are tested
with made answers; T1 only confirms that the headers they read are there.

The cases cover the earlier question list: 1 is T1, T11 and T13; 2 is T11; 3
is T14; 4 is T2, T3, T4b, T6 and T6b; 5 is T6, T6b and T7; 6 and 10 are
T15; 7 is T16; 8 is T1; 9 is T8; 11 is T5 and T17; 12 is T10; 13 is T9.

## Steps

Each step is its own pull request and follows `REVIEW.md`.

1. **This plan.**
2. **Strava test, part 1**, with the server as deployed today. Run on
   2026-12-11, except for T7's later reads and T10. Needs Chris's
   sign-in from the probe build of Bicino Dev with upload permission, his
   OK for each live case, and the probe described above. That build sends
   no ride of its own, so the sign-in cannot start an upload.
3. **Server.** One scope set for every sign-in the new app names, with
   every other sign-in served as today until that path is removed
   (section 1); granted-scope
   reporting; grants and tokens only for a phone whose sign-in was
   confirmed; an ID for each authorization; one ride and one open grant
   enforced by the database; send
   requests with the send budget, reports and ride states; no grant without
   the rider for a ride older than 90 days; the outcome table with its
   shared test answers; **Disconnect everywhere** and the 180-day rule for
   phones that are gone; the settle job and the look-again rule in
   the maintenance loop (control-plane image, so the signed map worker does
   not move); the two limit windows; the webhook endpoint at its secret
   address and its one subscription; deleting a rider's data on disconnect
   and on confirmed revoked access, with the server's confirmation;
   retention, seven days for Strava's IDs and 180 days for a ride's row.
   Ships through the usual image and
   promotion pull requests. Creating the Strava webhook subscription is a
   production change made with Chris's go-ahead. Part 2 of the Strava test
   runs once this is deployed.
4. **App core changes.** The one sign-in: the full permission list
   accepted in a sign-in address, and the switch tied to the phone's
   connection and its authorization. New states, send requests and
   reports, ride states from the server; the outcome table on the app's
   side; rides bound to their authorization; the 24-hour rule for claims
   about Strava; nothing older than 90 days taken by itself, and finished
   rides kept for 180 days
   where the merged core keeps them for 90; the "route
   recorded" mark written by the Watch and iPhone recorders, and the waits
   for route and heart rate of section 3; and six things the merged core
   gets wrong: a "not found" upload status is taken as Strava refusing the
   file (`StravaRideUploadAPI.swift:137-140`); "The created activity has been
   deleted." is taken as still processing (`:119-129`); a duplicate answer
   is taken as "on Strava" by the phone itself (`:125`, `:139`), where it
   must be reported to the server; a 503 is taken as "Strava took nothing"
   (`StravaRideUploadRunner.swift:232-240`), where it is an unclear result;
   Strava's wording is stored in the record and shown
   (`StravaRideUploadLedger.swift:238`); and a ride is given up after five
   tries (`:93`, `:249`). The record gets a new format, and reason text in
   a record of the old format is dropped when it is first read.
5. **Screens**, rebuilt from the stopped screens branch on this design
   and laid out as section 8 says: the connect sheet; **Connect Strava**
   and the "Strava" row on the profile page, and the Strava page behind
   that row with **Disconnect everywhere** and the two confirmations
   after a disconnect; the note about an ended connection; the Rides
   section of the Settings screen with **Show More**, the state notes and
   actions, the footer that says what is sent, **Check Health access**
   and the question about rides waiting for another Strava account; the
   menu behind the gear icon with the switch that needs no second sign-in
   and the minimums. The Strava row of the stopped branch's Settings
   screen is not rebuilt. For a rider with neither a Strava connection
   nor a Bicino account, **Upload**, **Send again**, **Send without map**
   and the switch open the connect sheet as for everyone else (decision
   15). The profile page shows the "Strava" row to every connected rider,
   and the footer under **Delete Bicino account** says that Strava stays
   connected (section 8).
6. **Automatic upload**: observer, background time, the scheduled background
   refresh.
7. **Privacy texts and release**, then TestFlight. The texts of the stopped
   PR 1085 say 90 days for the upload record; they change to 180 days, and
   they say what the one sign-in allows (section 10).

Steps 3 and 6 are high risk: step 3 changes authorization and runs a job for
every rider, step 6 runs unattended.

Before release: the app that confirms sign-ins is in the App Store (then
PR 1088's switch goes), Strava's review has accepted the one sign-in, and
its limits and access tier fit the number of riders (section 1; API
Policy 3.3). After release, once the app that accepts the full permission
list is in the App Store, the sign-in path for older versions goes too
(section 1).

Chris's go-ahead on this plan is the direction `REVIEW.md` asks for before
the stopped steps get new review rounds. Each rebuilt step starts its own
count of three.

## Carried from the stopped reviews

The screens and automatic-upload branches (`feature/strava-ride-upload-screens`
at `a73419c4`, `feature/strava-ride-upload-background` at `90380d7a`) stay as
the source for the rebuild. Their fixed findings (S1 to S7, A9, A10, B1, B2)
carry over with their tests. What was still open must be closed by the
rebuild:

| ID | What was open | Closed by |
| --- | --- | --- |
| S19 | After the rider revokes Bicino on strava.com and reconnects, a waiting ride stays held | Section 5, "A refused token" and "Whose Strava account": the server confirms the refusal with Strava. After a new sign-in the rider is asked once, and the held rides go out on **Send**. A ride that was being confirmed becomes "Couldn't confirm" |
| S20 | A ride picked by hand that never had a route waits six hours | Section 3: the offer is there at once, and a ride marked "no route recorded" does not wait for one |
| S21 | With the automatic switch off, a ride that has to wait is not tried again until the app is opened | Steps 5 and 6: a waiting ride is tried again on schedule whether or not the switch is on |
| S22 | A wait stored while the phone's clock was wrong can hold every ride | Section 5: the app-wide wait lives on the server. Section 6: the phone keeps no wait more than a day ahead |
| S23 | German wording of "Waiting for Strava" | Step 5 |
| S24 | A pass started by returning permission can send during a recording | Step 5: nothing is sent while a ride is being recorded, whatever started the pass |
| S25 | A refused token counts as one of the five tries | Section 5: there is no count of tries any more. Neither a refused token nor a 429 uses one up |
| S26 | A ride keeps showing an old reason after its state changed | Step 4: the reason is cleared with every state change |
| B7 | A Health wake queued behind a pass that ran out of time has no deadline for its answer | Step 6 |
| B8 | A send can start when background time ran out during the Health read or the server request | Step 6: time is checked again right before the file leaves; a grant not used is reported as "never started" |

S8 to S18 were minor notes from the first screens review. The rebuild's own
review judges them again.

## Tests and checks

- File writer: fixed input, expected file, including pauses and a ride with no
  heart rate.
- Server, settling: every settle path (event, status, list read) and the
  end of each in "Couldn't confirm"; forged events (wrong address, wrong
  subscription, unknown athlete, a delete or revoke that Strava does not
  confirm; a delete event for a rider without `activity:read_all`, with and
  without an upload status that says "deleted"); a duplicate answer that
  names someone else's activity, in the post's answer and in the upload
  status; a duplicate answer without a number, with and without a match in
  the list; a passing error while that activity is read; a hidden start
  time in the window.
- Server, one ride and one grant (R1): two phones ask for the same ride
  under different UUIDs at the same moment, over two database connections,
  with the same times and with times a fraction apart across a full second:
  one ride row, one grant, one `external_id`, and the other phone is told
  "being sent"; the ride is settled when the phone that did not send
  wakes up; "never started" from the granted record file, from another one,
  and for a grant that never arrived; a phone that says it sent a ride the
  server has no row for, by itself and with the rider's Send again.
- Server, unclear sends (R2): a lost receipt settled by a late create event
  and by a list read; a ride that was accepted and deleted before the first
  list read ends in "Couldn't confirm" and is not sent again; no path asks a
  phone for a second send; "Couldn't confirm" turns into "On Strava" on
  later good news; a 401 on the post gets one new grant and a second one
  waits for the sign-in.
- Server and app, accounts (R3): a new sign-in by the same athlete while the
  authorization exists (rides go on); a new sign-in after a revocation
  (rides held until **Send**); a sign-in by another athlete (rides held;
  **Don't send** leaves them "Not sent"); a grant refused for a ride bound
  to another authorization; **Send again** on such a ride asks for the
  account; rides that were on Strava or being confirmed under the other
  authorization lose their link; nothing of Strava's is kept to do it.
- Server and app, one sign-in (decision 14):
  - a sign-in started from **Import from Strava** and one started from the
    switch ask for the same permissions, on a linked phone and on a new
    one;
  - while the path for older versions stands, a sign-in of an older app
    version is served as today, and one for routes only from a phone that
    is not linked stops upload on the rider's other phone; once the path
    is removed, an older version can no longer complete a sign-in;
  - turning the switch on opens no sign-in when the authorization holds
    `activity:write` and the phone's sign-in was confirmed, and opens one
    when either is missing;
  - a phone whose sign-in was not confirmed gets no grant and no token,
    although the authorization could upload;
  - a sign-in on a second phone leaves the authorization without the
    upload permission: the first phone says "Reconnect Strava to upload",
    keeps its switch, and its rides wait; **Reconnect Strava** on either
    phone that grants it again lets both go on, and the rides that waited
    are sent;
  - the switch turns off after a revocation, after **Disconnect
    everywhere** from another phone, after the 180-day rule and after a
    sign-in to another Strava account; a sign-in from **Import from
    Strava** then takes no ride that is not already waiting in the record
    until the rider turns the switch on again, and after that only rides
    that end later;
  - the switch turned on three months after the sign-in takes no ride that
    ended before, and lists those rides with **Upload**;
  - activity events for a rider who has sent no ride are dropped, with
    nothing read and nothing kept.
- App, where Strava sits (decision 15):
  - the Settings screen has no "Strava" row;
  - the profile page shows **Connect Strava** to a rider signed in to
    Bicino and not to one who is not; once Strava is connected it shows
    the "Strava" row to both;
  - after **Sign Out** and after **Delete Bicino account**, Strava is
    still connected, the switch is as it was, a new ride is still sent
    and the "Strava" row is still there; the footer under those buttons
    says that Strava stays connected, only while it is;
  - the button on the connect sheet leads straight to Strava's authorize
    page, from every way in;
  - the import sheet connects Strava for a rider without a Bicino account,
    and its row opens the Strava page also when the route permission is
    missing;
  - **Disconnect Strava and Delete Data** removes the imported routes on
    iPhone and Apple Watch and the upload records, and says both;
  - after a revocation, **Disconnect everywhere** on another phone and the
    180-day rule, the note says why, in the Rides section, on the profile
    page and in the import sheet, and the server's confirmation shows
    there when it arrives later; a rider who is not signed in to Bicino
    sees it in all three places too;
  - the Rides section shows ten rides and ten more for each **Show More**,
    also without a Strava connection and without a Bicino account;
  - its footer names everything the file carries, and follows the switch
    and the minimums;
  - **Upload** on a row opens the connect sheet when Strava is not
    connected; the sign-in does not send that ride, and the row keeps its
    action after it and after the rider leaves the sheet;
  - for a rider with neither a Strava connection nor a Bicino account,
    **Upload**, **Send again**, **Send without map** and the switch open
    the connect sheet, and no Bicino sign-in is asked for; after the
    Strava sign-in that rider can upload, and reaches the Strava page
    from the profile page and from the import sheet;
  - a ride whose record ran out is listed with **Upload**, and a duplicate
    answer for it follows the duplicate rule;
  - with the server's `off` switch set, **Upload**, **Send again** and
    **Send without map** are disabled, the switch can be turned off and
    not on, and the note says that upload is paused;
  - the menu behind the gear icon holds the switch and the two minimums;
  - the link to a ride's activity reads "View on Strava".
- Server and app, deletion (R4): a deletion whose event is lost shows at the
  next look, and as "Uploaded" on an offline phone after 24 hours; the
  claim about another activity runs out after 24 hours, and ends at once
  on a delete event that names it, as "Not sent" and never as "Deleted on
  Strava"; a ride that is "Deleted on Strava" goes out again on **Send
  again** and on no unasked request, from any phone; a duplicate answer
  naming an activity that Strava says is not there is "Not sent" for a
  rider with `activity:read_all` and a claim without it; a forged delete
  event hides a link only until the check renews the claim; a phone clock
  set back, before and after a claim ran out, and one that runs a day and
  a half slow; one of two phones disconnects (the
  phone's confirmation only, rows kept, the other phone counted); **Disconnect
  everywhere** from one phone; a phone silent for 180 days, as one of two
  (its link goes, the other phone goes on) and as the only one (everything
  is deleted; when it comes back it reads "not connected", keeps its record
  without Strava's numbers, and its waiting rides are held after a new
  sign-in); the last phone disconnects; access is revoked; a phone that was
  offline says the server deleted only after the server's answer.
- Server and app, limits and outcomes (R5): a daily 429 is not tried again
  before midnight UTC; a quarter-hour 429 is tried after the quarter hour;
  a 429 without headers; seven days of waiting; one phone's 429 report does
  not pause another rider, and the server's own usage numbers do; a 429 on
  a status read leaves the ride's state alone; the shared test answers for
  the outcome table, in app and server, with the order of its rows (the
  deleted wording beside an activity ID); an unknown `error` text, an
  unknown answer and status polls that run out all end in "Couldn't
  confirm"; no wording of Strava's in a row, a log or the screen; reason
  text in a record of the old format is dropped.
- Server, the rest: the send budget; narrower permissions after another
  sign-in; retention: Strava's IDs gone after seven days and at once on
  "Deleted on Strava", the row 180 days after the ride was settled and not
  a day before, nothing kept from a list read.
- Upload record: every state change, including app restart in the middle of
  sending and a server that never answers.
- Recorders: the "route recorded" mark for a ride with a route, a ride with
  route access off, a ride with no GPS fix, and a recovered recording.
- Health pieces (R6): the route permission never asked; a route that arrives
  late; a route still unreadable after two hours; an iPhone ride whose route
  cannot be read; **Send without map** only on the rider's tap; heart rate
  that arrives after the route, with the wake that sends it; a gap at the
  end of the ride; no samples on a ride with a route, and on one without; a
  ride with neither.
- Forward only: a phone that reconnects after a revocation does not take a
  ride that ended before and is not in its record.
- Server and app, old rides (finding A18 of this plan's own review):
  - the server refuses a grant without the rider for a ride that ended 91
    days ago and gives one for 89 days, by its own clock; with the rider's
    request it gives one for both;
  - a second phone that was silent for 120 days asks by itself for two
    rides the first phone sent: the one from 60 days ago is "already on
    Strava", the one from 100 days ago is not sent and is listed with
    **Upload**, and **Upload** on it is answered "already on Strava";
  - a ride that waited for its route for 95 days reads "Not sent: waited
    longer than 90 days" when the route arrives, and until then keeps its
    note and actions;
  - a ride waiting for the permission goes on after a new sign-in when it
    ended 30 days ago, and not when it ended 100 days ago;
  - a phone back after 180 days to an authorization another phone kept:
    the same ID, its switch off, nothing taken that is not in its record
    until the switch is turned on again, a waiting ride of the last 90
    days answered from the server's row, an older one only with
    **Upload**;
  - a held ride that ended 100 days ago goes out on **Send** to the account
    question, and not before.
- On a real phone: a Watch ride and an iPhone ride each reach Strava without
  Bicino being opened (after the phone is unlocked), show Bicino One, and
  arrive exactly once; a ride ended with no network; a ride whose route
  arrives late; a ride recorded with route access off; revoking on strava.com
  and reconnecting; disconnect stops uploads.

## Reviews of the merged plan

Carbon (state machine) and Neon (rollout and probe) reviewed the plan as
merged in PR 1092. Chris asked for their findings to be worked in before any
product code (decision 13).

| ID | Finding | Closed by |
| --- | --- | --- |
| R1 | Two phones could get competing grants: rides were matched by time, but only the Health UUID was unique | Section 5, "One ride, one grant": the ride row and its single open grant are guaranteed by the database, and one `external_id` serves every phone. Section 7: nothing older than 90 days goes out without the rider, and a ride's row lives 180 days, so a phone that was away cannot be granted a second send unasked |
| R2 | An empty search was taken as proof that a send never landed, and allowed a second send | Section 5, "Settling" and "Nothing is sent again because a search came back empty": only positive evidence settles; the rest goes to "Couldn't confirm" and the rider. Probe cases T11 and T12 |
| R3 | Rides released after a reconnect could go to another athlete | Sections 1 and 5, "Whose Strava account": rides are bound to Bicino's own authorization ID and held for the rider's answer under any other |
| R4 | A lost delete event left "On Strava" for seven days; one confirmation covered two different deletions | Section 5, "What Bicino says about Strava is looked at again": every claim with a link holds 24 hours and fails closed. Section 6: one confirmation for the phone, one for the server, and **Disconnect everywhere** |
| R5 | A daily 429 used up the tries; any phone could pause everyone; duplicate and deletion wording handled unevenly; no end state for a poll that runs out | Section 5, "Strava's limits" and "What Strava's answers mean" |
| R6 | Health data that cannot be read looked like late sync; late heart rate was not covered; the probe lacked pass criteria and three cases | Sections 3 and 7; the Strava test's cases T1, T4, T8 and its pass column |

What is not done, and why:

- **Same rider or not after a revocation.** The server cannot tell, because
  it has deleted the athlete number and may keep nothing derived from it. So
  the rider is asked in both cases, and S19's "released at once" becomes
  "released on one tap" there.
- **Why a Health piece is missing.** iOS does not say whether a read was
  refused. The app can only say what it cannot read, show where to check,
  and say which cause is more likely.
- **Part 2 of the Strava test** (T11 to T17, the changed T6 with T6b, and
  T8 again) waits for the server step: today's token cannot read
  activities, and there is no
  webhook. That includes the lost receipt, the look at Only You through the
  API, and the read permissions after a second sign-in. Today the last one
  is judged by what the tokens can still do.
- **A real 429** is never provoked (see the Strava test).

## Later

- Strava's new API address `https://api-v3.strava.com` is available from
  2027-01-04 (changelog 2026-05-21; the old address is not announced to end).
  Move once it is live.
- **View on Strava** after the seven days, by looking the activity up again
  when the rider taps. Or ask Strava, in its review, whether an app may keep
  the ID of an activity it uploaded.
- One Strava activity for a ride continued from Watch to iPhone.
- More filters, a ride title template.
- FIT, once Bicino has a Garmin-assigned manufacturer number mapped on Strava.

## Reuse and licence

WorkoutPort is Apache-2.0 and this repository is GPL-3.0. Apache-2.0 code can
generally be included in a GPL-3.0 project if its notice is kept (add it under
`LICENSES/`). The plan is to write Bicino's own smaller versions and use
WorkoutPort as the reference.
