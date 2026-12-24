# Offline Map Platform Backend

This backend creates ESP32-compatible offline map packs from OpenStreetMap PBF
sources. See the [map-stream format](../../docs/map-stream-format-v1.md) and
[rollout runbook](../../docs/map-stream-rollout-runbook.md) for the production
contract and operating procedure.

## What is implemented

- Operator-only [free global elevation acquisition and contour evidence](../../docs/topography-pipeline.md)
  via `map-topography`; topographic user jobs and app/device artifacts remain disabled.
- `POST /v1/map-jobs` for curated, custom bbox, custom polygon, and route
  corridor requests, with installation-scoped idempotency metadata.
- Installation-authenticated creation, job/list reads, map-pack reads, and
  download-URL issuance. Every public installation-owned request requires the
  server-issued installation ID and matching `X-Installation-Token`; legacy
  unowned jobs are available only through admin operations.
- Apple App Attest enrollment for every new managed installation and a fresh,
  single-use App Attest assertion for every non-idempotent map creation. The
  assertion binds the exact request body, installation, idempotency key,
  renderer/profile identity, and app build.
- Source-region resolution from `map-platform/backend/config/source-regions.json`,
  requiring full polygon coverage for Geofabrik extracts. The three configured
  Geofabrik regions pin their official offline `previewGeometry` polygons from
  Geofabrik's `index-v1.json` so they remain available when dynamic discovery
  is disabled or catalog refresh fails. Any
  unpinned Geofabrik envelope still requires a matching catalog polygon.
  Parsed catalog entries expire with the disk TTL. A failed fetch can use a
  last-good disk snapshot for at most one additional cooldown interval.
- File-backed job storage for local/Coolify deployment.
- Worker wrapper for `osmium extract` plus `tools/OSM_Extract`.
- Map-pack manifest generation with file hashes and OSM attribution.
- Deterministic signed `.bmap` generation behind an explicit rollout flag,
  alongside the compatible `.zip` artifact.
- Immutable content-addressed artifact storage on the persistent volume or an
  S3-compatible object store.
- Artifact metadata and identity-bound download-URL refresh APIs.
- Fail-closed exact-pack and contained bounding-box block reuse, keyed by the
  actual cached PBF snapshot and immutable worker identity.
- Installation-authenticated saved-map names and successful-download receipts,
  plus a redacted admin inventory at `GET /v1/admin/maps`. Receipts are
  idempotent by `receiptId`: replaying an accepted receipt returns 200 even
  after the job expires, and a new receipt for a job that is not ready returns
  409 with `detail.code = "map_job_not_ready"` and the job `status`.
- Durable map-build timing records and p50/p95 summaries at the admin-only
  `GET /v1/admin/map-monitoring` endpoint. Worker completion logs emit the same
  timing data as structured JSON for Coolify log search.
- Optional server-owned preparation ranges on installation-scoped map jobs.
  The versioned estimator combines a checked-in conservative baseline with
  compatible local timing cohorts, then refines selected 3D jobs from actual
  scope, dependency/cache, and pre-normalization building complexity signals.
- Installation-scoped Strava OAuth, connection management, cycling-route
  GPX import, availability checks, encrypted token storage, and revocation
  maintenance behind an opt-in capability flag.
- Installation-scoped route elevation profiles
  (`POST /v1/route-elevation-profiles`): Geoapify hosted terrain with an
  internal Copernicus DEM fallback, conservative OSM bridge/tunnel correction,
  credit budgets and rate limits. See
  [Route elevation](../../docs/route-elevation-profile.md).
- Coolify-oriented compose file and Dockerfile.

## Local API

```sh
cd map-platform/backend
python -m venv .venv
. .venv/bin/activate
python -m pip install -e ".[api]"
export MAP_PLATFORM_INSTALLATION_SECRET='replace-with-at-least-32-random-bytes'
uvicorn --factory map_platform.api:create_app --reload --port 8080
```

Installation issuance and new map creation intentionally cannot be exercised
with an anonymous `curl` request. A genuine iOS client obtains an
`attestation` challenge from
`POST /v1/installations/app-attest/challenges`, submits the Apple attestation
object to `POST /v1/installations`, then obtains a `map-create` challenge and
adds `X-App-Attest-Challenge-Id`, `X-App-Attest-Key-Id`,
`X-App-Attest-Assertion`, and `X-App-Attest-App-Build` to
`POST /v1/map-jobs`. Exact idempotent replays remain readable with the
installation credential and do not consume a second assertion. There is no
runtime test-verifier or disable switch; backend tests inject their verifier
directly through `create_app`.

Normal App Store updates keep the same App Attest key. If iOS reports that the
bound key is no longer available, the app authenticates an `attestation`
challenge with the existing installation token and submits a fresh Apple
attestation plus `previousKeyId`. The backend atomically replaces only that
exact binding, retains the installation ID and owned maps, resets the assertion
counter, and records the retired key so it cannot be reused. A plain server
mismatch or transient DeviceCheck failure never authorizes rotation.
If a database restore removes the server binding entirely, the same owner token
can request a scoped challenge with no previous key and re-establish the binding
without changing the installation ID or abandoning owned maps.

### Strava route import

Strava route import is disabled unless `MAP_PLATFORM_STRAVA_ENABLED=1` and all
provider configuration is present. The iOS app keeps no Strava client secret or
refresh token: it authenticates these endpoints with its existing Bicino
installation credential, and the backend owns OAuth and provider traffic. For
route import no athlete token reaches the app either; [ride upload](#strava-ride-upload)
is the one exception.

`GET /v1/integrations/strava/profile?authorizationId=…` looks up the current
athlete only for a confirmed sign-in on this installation. It returns the
authorization ID and optional Strava username or display name for the local
Profile screen. No profile fields are persisted or shared with other riders.
Older deployments can omit this endpoint without affecting uploads or imports.

`GET /v1/integrations/strava/routes?page=N` uses the encrypted connection's
athlete ID and access token to request 200 routes at a time from Strava. Its
private, no-store response exposes only route ID, name, distance, elevation,
and ride/run type plus the next page number; neither the athlete ID nor any
OAuth credential is returned to iOS.

Standalone Strava integrations use separate registrations. Their exact
callbacks are:

- Development: `https://maps-dev.8o.vc/v1/integrations/strava/oauth/callback`
- Production: `https://maps.8o.vc/v1/integrations/strava/oauth/callback`

To share the production Strava registration with Dev, use the
[shared Strava deployment configuration](../deploy/README.md#development-using-the-production-strava-registration).

Configure each standalone provider with:

```text
MAP_PLATFORM_STRAVA_ENABLED=1
MAP_PLATFORM_STRAVA_CLIENT_ID=<positive numeric client ID>
MAP_PLATFORM_STRAVA_CLIENT_SECRET=<secret from Strava>
MAP_PLATFORM_STRAVA_REDIRECT_URI=<exact callback above>
MAP_PLATFORM_STRAVA_TOKEN_KEY_ID=<non-secret key identifier>
MAP_PLATFORM_STRAVA_TOKEN_KEY_BASE64=<base64 of exactly 32 random bytes>
MAP_PLATFORM_STRAVA_PREVIOUS_TOKEN_KEYS=<optional key-id=base64 pairs or JSON object>
MAP_PLATFORM_STRAVA_CONNECTION_IDLE_TTL_DAYS=30
```

Generate the token-encryption key with `openssl rand -base64 32`. Keep it in
the deployment secret manager and never commit or log it. To rotate, move the
old `key-id=base64-key` pair to `MAP_PLATFORM_STRAVA_PREVIOUS_TOKEN_KEYS`, install a new
current ID/key pair, deploy API and maintenance together, and retain the old
key until every live row has been read or its connection has aged out.

The API applies separate installation and IP quotas. Defaults can be tuned with
`MAP_PLATFORM_STRAVA_OAUTH_START_LIMIT_PER_HOUR` (10),
`MAP_PLATFORM_STRAVA_ROUTE_IMPORT_LIMIT_PER_HOUR` (30),
`MAP_PLATFORM_STRAVA_ROUTE_LIST_LIMIT_PER_HOUR` (120),
`MAP_PLATFORM_STRAVA_ROUTE_VALIDATION_LIMIT_PER_HOUR` (60), and
`MAP_PLATFORM_STRAVA_DISCONNECT_LIMIT_PER_HOUR` (30). Imported GPX responses
always carry a backend-owned seven-day `deleteAfter`; that retention maximum is
compiled in and cannot be extended with an environment variable.

### Strava ride upload

The app sends a finished ride straight to Strava, so the ride itself never
reaches this service. The service only asks Strava for the extra permission and
hands the app a short-lived token:

- `POST /v1/integrations/strava/oauth/start?purpose=rideUpload` requests
  `activity:write` beside the route scopes. `purpose=routeImport` asks for the
  route scopes, plus `activity:write` only when the athlete's grant already
  has it. Without `purpose` the request is exactly `read,read_all`: apps
  released before ride upload send none and reject any other scope list in the
  sign-in address.
- A sign-in that asks for uploads, or keeps an upload consent, is always held
  until the app confirms it ([sign-in confirmation](#strava-sign-in-confirmation)).
  The same confirmation turns uploads on, if Strava granted `activity:write`.
- `GET /v1/integrations/strava/connection` reports `activityUploadAvailable`
  (this caller may ask for the permission) and `canUploadActivities` (the rider
  gave it to this installation and the app confirmed it). `grantedScopes` still
  lists only `read` and `read_all`, because released apps reject any other name
  in it.
- `POST /v1/integrations/strava/activity-upload-token` returns
  `{tokenType, accessToken, expiresAt}` with `Cache-Control: private, no-store`.
  The access token is the rider's own, valid for at least 15 minutes and at most
  six hours. The refresh token and the client secret never leave the service.
  It answers 403 `strava_activity_scope_required` until the rider allows
  uploads, and 404 `strava_activity_upload_unavailable` where the feature is
  off.

Outside the shared development setup a connection belongs to one installation
and is rewritten in place by that installation's next sign-in. Its consent is
stored on the connection row and read together with the tokens, so a consent
given for one sign-in is never applied to the tokens of the next.

Consent is recorded per installation. Strava keeps one authorization per
athlete, so every installation of that athlete shares one token; an
installation that connected only for routes gets neither `canUploadActivities`
nor a token. Its reconnect keeps requesting the scope the shared grant already
has. The shared token carries every scope of the grant, so an installation that
was not given private routes gets no token while the grant has them. Two
sign-ins ask for routes only and so narrow the grant: the first one on another
installation, which cannot know the athlete in advance, and any from an app
released before ride upload. Upload then stops for the athlete's other
installations until one of them reconnects.

`MAP_PLATFORM_STRAVA_ACTIVITY_UPLOAD` selects who may use it: `off`,
`development` (the default: Bicino Dev installations, and a development
deployment with its own registration) or `on`. Set it to `off` to stop issuing
tokens and requesting the scope without a new image. Token requests are limited
by `MAP_PLATFORM_STRAVA_UPLOAD_TOKEN_LIMIT_PER_HOUR` (60) per installation and
per IP; sign-in confirmations share the sign-in limit,
`MAP_PLATFORM_STRAVA_OAUTH_START_LIMIT_PER_HOUR`.

### Strava sign-in confirmation

Strava's redirect ends in whichever browser opened the sign-in link, which need
not be on the phone that asked for it. Someone could start a sign-in and send
its link to another rider. Applied at the callback, that rider's approval would
link the sender's installation to the rider's authorization (their routes,
private ones included) and rewrite the rider's shared grant with the scopes the
sender asked for. So a sign-in is **held** until the app that started it
confirms it:

- The callback consumes the state but does not exchange the code. It stores
  the code and the returned scopes encrypted with the token key ring, bound to
  the session, and returns
  `<scheme>://strava/oauth-complete?result=connected&sessionId=...&confirmation=...`.
  No athlete is known, nothing is asked of Strava, and no grant, link or
  consent changes.
- The app sends the value back within five minutes:
  `POST /v1/integrations/strava/oauth/confirm?sessionId=...` with it in the
  `X-Bicino-Strava-Sign-In-Confirmation` header, authenticated as the
  installation that started the sign-in. Only then is the code exchanged and
  the sign-in applied, with the upload consent it asked for. The answer is the
  connection status.
- A wrong, repeated or late value answers 409 `strava_oauth_session_invalid`;
  a sign-in gets one attempt, so the rider signs in again. Another
  installation's attempt finds nothing and leaves the sign-in intact. Errors
  from Strava's token exchange end the sign-in as well (503 or 429 when Strava
  is unavailable or rate limiting).
- A sign-in nobody confirms expires with its session, and maintenance deletes
  the encrypted code with it.

`MAP_PLATFORM_STRAVA_SIGN_IN_CONFIRMATION` selects the callers whose every
sign-in is held: `development` (the default: Bicino Dev installations, and a
development deployment with its own registration) or `on` (everyone). Those
callers must name a `purpose`, because apps that send none cannot confirm: a
start without it answers 403 `strava_app_update_required` before anyone reaches
Strava. Elsewhere, sign-ins that do not involve uploads are applied at the
callback as before and their return carries no `confirmation`, which released
apps reject. The switch, not anything the caller sends, closes the hole for
production; set it to `on` once the App Store app confirms sign-ins.

### Strava authorizations

Apps with the one Strava sign-in start it with `purpose=connect`. It asks for
`read,read_all,activity:read,activity:read_all,activity:write`, is always held
for the app's confirmation, records no upload consent of its own, and always
joins the athlete's shared authorization, so every phone of a rider stands
under the same one. A link written through a confirmed sign-in is marked as
the phone's own; a link from a sign-in applied at the callback is not.

Each authorization has an ID of Bicino's own (`auth_` and 32 random URL-safe
characters), unrelated to anything of Strava's. It stays while the server holds
the authorization for the same athlete and is new after it ended.

- `GET /v1/integrations/strava/connection` adds `authorization` while connected:
  `id`, `grantedScopes` (every scope, unlike the top-level list that released
  apps read), `signInConfirmed` and `otherPhones`. With
  `authorizationId=<the ID the phone last knew>` it also answers `ended` once
  that authorization is no longer the phone's: `reason` (`disconnected`,
  `disconnectedEverywhere`, `idle` or `revoked`), `endedAt` and `deletedAt`,
  which is set once the server has deleted what it held. A phone that left an
  authorization that lives on for other phones is told why it left
  (`disconnected` or `idle`) and when; any other phone is told nothing. Why
  a phone left is kept until the authorization ends, at most 90 days.
- `DELETE /v1/integrations/strava/connection` adds `authorizationId`,
  `otherPhones` and `serverDeleted`. The last phone's disconnect asks Strava
  to revoke the authorization and deletes it at once; only while Strava is
  unreachable does it stay queued (`revocationPending`) for maintenance.
- `DELETE /v1/integrations/strava/authorization` (Disconnect everywhere) ends
  the authorization for every phone and deletes it the same way. Only a phone
  whose own sign-in was confirmed may call it (403
  `strava_sign_in_unconfirmed` otherwise); it shares the disconnect limit.

After an authorization ends, only its ID, the reason and the two times are kept,
for 90 days after its deletion. `MAP_PLATFORM_STRAVA_CONNECTION_IDLE_TTL_DAYS`
accepts 1 to 180 days (default 30). Images from before this change accept at
most 30 and refuse to start with more, so see the deployment guide before
raising it.

### Strava ride sends

The app sends a ride's TCX file to Strava itself. Before each send it asks the
server, which keeps one row per ride for the authorization, shared by every
phone of the rider, and gives at most one open grant per ride. Each decision
runs in one SQLite write transaction (`BEGIN IMMEDIATE`) and a unique index
refuses a second open grant. Only the Health workout UUID, its start and end
reach the server, never the ride. A ride is the same ride under another UUID
when its start and end both lie within one second; it is sent under
`external_id = bicino-<the first UUID>` for good. All three routes need the
installation token, answer `private, no-store`, and share
`MAP_PLATFORM_STRAVA_RIDE_REQUEST_LIMIT_PER_HOUR` (default 240) per IP and per
installation. Bodies are JSON, read strictly (unknown keys give 422).

- `POST /v1/integrations/strava/rides/send-requests` with `workoutId`,
  `startedAt`, `endedAt`, `authorizationId`, `recordId` (the phone's record
  file) and the flags `earlierSendStarted`, `riderAsked` and
  `riderChoseAccount`. A `grant` carries `sendId`, `attempt`, `externalId`, the
  rider's access token and its expiry; it stays open six hours. Other answers:
  `beingSent`, `beingConfirmed`, `alreadyOnStrava`, `otherActivityOnStrava`,
  `deletedOnStrava`, `couldNotConfirm`, `notSent` (with `reason`),
  `needsPermission`, `needsRiderOK` (the ride is bound to an authorization the
  phone no longer stands under), `tooOldToSendUnasked` (ended more than 90 days
  ago) and `waitUntil` (with `until`). Only a phone whose own sign-in was
  confirmed, under an authorization with `activity:write`, gets a grant.
- `POST /v1/integrations/strava/rides/reports` with `sendId`, `recordId`,
  `outcome` (the shared outcome codes of
  `protocol/fixtures/strava-upload-outcomes-v1.json`, plus `neverStarted`),
  and `uploadId`, `activityId` or `limitWindow` where they apply. Only the
  record the grant was given to may report on it; a repeat changes nothing.
  Strava taking nothing returns the ride to where it was. A refused token gets
  one more grant, then waits for a new sign-in. A 429 holds that rider's sends
  until its window ends, or doubles from a quarter hour; after seven days of
  waits the ride is not sent by itself.
- `POST /v1/integrations/strava/rides/states` with `authorizationId` and up to
  200 rides answers what the server knows of each (`unknown` if nothing).

Answers about Strava carry a `claim` (activity ID and its age) for a day after
Strava last confirmed it. The server stops giving grants before Strava would
refuse them: `MAP_PLATFORM_STRAVA_SEND_LIMIT_PER_QUARTER_HOUR` (default 100)
and `MAP_PLATFORM_STRAVA_SEND_LIMIT_PER_DAY` (default 1000), counted in
Strava's own windows (quarter hours and UTC days). One authorization gets at
most a fifth of each window's budget, so one rider or one phone's retry loop
cannot hold up everyone else. A ride waiting for a sign-in keeps the state it
had before Strava refused the token, so a later send that takes nothing returns
it there. Rides go with their authorization when it ends.

The maintenance loop settles rides between its hourly passes, every 30
seconds. Only Strava naming the ride's own upload or activity settles a ride;
an empty search settles nothing, and nothing is sent again because of one.

- The upload status of the last send is read 1, 5, 15 and 30 minutes after it,
  then hourly for three days; missed reads cost one read. The answer goes
  through the shared outcome table (`map_platform/strava_outcomes.py`).
- A send without an upload ID, or whose status answers 404, is looked for in
  the athlete's activities from 48 hours before the ride to 24 hours after it,
  at 3 minutes, 30 minutes, 2 hours and 6 hours, every page. An activity is the
  ride when its `upload_id` is one of the ride's or its `external_id` contains
  the ride's UUID. After three days of status reads without a final answer
  there is one such look. Then the ride is "Couldn't confirm"; at once for a
  rider who granted no activity reading.
- A duplicate answer: the server reads the activity it names once. The ride's
  own activity settles it as on Strava; any other, or one that is not there or
  may not be read, makes it "Strava already has an activity at this time" with
  that number. For a rider with `activity:read_all`, "not there" is "Not sent"
  (`earlierActivityStillDeleting`). Without a number, one list look.
- A 401 on a read checks the connection; a refused refresh deletes it.

The settle job uses at most a fifth of Strava's read limit in each window,
counted from its own reads (the limits come from Strava's headers, 100 and
1000 until one is seen). A 429 or a full window in Strava's numbers stops the
job until that window ends. A full overall window also answers every rider's
send requests "wait until". A phone's 429 report makes the job look at
Strava's numbers, with one `GET /athlete` (body unread) if it had no other call.

Retention, in the hourly maintenance pass: Strava's upload and activity IDs go
seven days after Strava gave them; the number of another activity a claim
names goes when its 24 hours run out; a ride's row goes 180 days after it was
created, settled or last sent, whichever is latest.

### Strava webhook events

Strava's events are prompts, not proof: Strava does not sign them and sends
no upload ID with them. The callback is
`/v1/integrations/strava/events/<MAP_PLATFORM_STRAVA_WEBHOOK_PATH_SECRET>`
(32 to 128 URL-safe characters); every other address answers 404, and the
access log shows the path as `/v1/integrations/strava/events/<redacted>`.
Strava's subscription check (`GET`, `hub.mode=subscribe`) is answered only
with `MAP_PLATFORM_STRAVA_WEBHOOK_VERIFY_TOKEN`. An event counts only with
`MAP_PLATFORM_STRAVA_WEBHOOK_SUBSCRIPTION_ID` and a connected athlete; it is
answered 200 at once and handled in the settle pass.

- Create: for a rider with a ride being confirmed, or "Couldn't confirm" from a
  send in the last seven days, one read of the activity; a match settles the
  ride. Any other create event is dropped unread.
- Delete: hides the link of the claim it names at once. A claim about another
  activity ends there; a ride "On Strava" is decided by its upload status (or,
  without an upload ID, by an activity read for a rider with
  `activity:read_all`).
- Revoked access (`authorized: "false"`): counts once Strava refuses the
  refresh token, which deletes everything held for the rider.
- An event whose read fails is tried three times, five minutes apart, then
  dropped: the scheduled reads settle whatever an event would.

`POST /v1/integrations/strava/rides/states` with `"look": true` (the rider's
rides section is on screen) marks the newest ten claims older than an hour,
each at most once an hour, and "Couldn't confirm" rides from the last seven
days, for one more read after the settle job's own: "ready" renews a claim's
24 hours, "deleted" makes the ride "Deleted on Strava".

Only production subscribes; development forwards its riders' requests there.
Creating the subscription is a production change.

Only the API and maintenance services receive Strava credentials. The map
worker deliberately receives none. Maintenance removes expired OAuth sessions,
revokes idle connections, and retries transiently failed disconnect
revocations. A pending encrypted revocation credential is deleted after
success or no later than 30 days after disconnection, including when Strava or
its client configuration remains unavailable. Revocation uses Strava's current
Basic-authenticated `POST /oauth/revoke` flow with the encrypted refresh token;
do not restore the legacy deauthorization endpoint.

### Route elevation

Route elevation runs in the API process. Hosted terrain is inert until the
Geoapify key is present; never commit it or pass it to the worker or
maintenance service:

```sh
MAP_PLATFORM_GEOAPIFY_API_KEY=<secret from the deployment secret store>
MAP_PLATFORM_GEOAPIFY_DAILY_CREDIT_BUDGET=1500
MAP_PLATFORM_ROUTE_ELEVATION_INSTALLATION_DAILY_CREDITS=200
```

The Copernicus fallback stays off (`MAP_PLATFORM_ROUTE_ELEVATION_DEM_ENABLED=0`)
and is refused in production until its pinned sources are approved; it samples
only tiles staged with `map-topography stage`. Build a bridge/tunnel index from
an OSM extract and point `MAP_PLATFORM_ROUTE_ELEVATION_STRUCTURE_INDEX_DIR` at
its directory:

```sh
python -m map_platform.cli route-elevation-structures \
  --osm extract.osm.pbf --output structures/region.sqlite3 \
  --source-label geofabrik:region
```

All variables, limits and retention rules are in
[Route elevation](../../docs/route-elevation-profile.md#configuration).

Run a job:

```sh
python -m map_platform.cli run-job <job-id>
```

Inspect persisted server-build monitoring data locally or in a worker
container:

```sh
python -m map_platform.cli monitoring-summary --window-hours 168
```

The production equivalent is the admin-only
`GET /v1/admin/map-monitoring?windowHours=168` route. It is read-only and
calculates queue, processing, and total-duration summaries from the bounded
SQLite sample, including p50/p95 values overall and by renderer format. Admin
response schema version 2 also retains a default maximum of 16 estimate
revisions per job and
reports redacted compatibility cohorts, interval/upper-bound coverage, range
width, revision-to-ready latency, and exclusion reasons. Existing schema-v1 timing
rows receive additive nullable columns transactionally and remain usable only
for coarse summaries when their new compatibility fields are absent. SQLite
`user_version` deliberately remains 1 so the previous digest-pinned API or
worker can continue opening the shared database during rollout and rollback.
Maintenance performs the explicit restart reconciliation and retention prune;
the CLI command above does the same before producing a local summary. The
worker emits a `map_job_run_completed` JSON log event for each processed
attempt; the SQLite record is the restart-safe source of truth, while the log
is the live search surface.

Run the production-style queue worker:

```sh
python -m map_platform.cli worker-loop
```

Run ready-time retention, artifact garbage collection, work-directory cleanup,
expired rate-limit-pseudonym deletion, and lease-aware building-block cache
retention independently from request traffic:

```sh
python -m map_platform.cli maintenance-loop
```

Building-block cache generation defaults to four workers and is bounded to
1-16 with `MAP_PLATFORM_BUILDING_BLOCK_WORKERS`. Derived block-cache namespaces
default to 14 days of idle retention and a 20 GiB ceiling, configurable with
`MAP_PLATFORM_BUILDING_BLOCK_CACHE_RETENTION_DAYS` and
`MAP_PLATFORM_BUILDING_BLOCK_CACHE_MAX_BYTES`. Maintenance skips any namespace
holding a worker lease.

The configured source PBF must exist under
`map-platform/backend/data/source-pbf/` before a worker can run, or the worker
will download it into the configured data root through the source cache.
The backend uses the `previewGeometry` polygons in `config/source-regions.json`
to check requests for Malaysia, Singapore and Brunei, Germany, and Taiwan.
The polygons come from the [Geofabrik catalog](https://download.geofabrik.de/index-v1.json).
`previewGeometryProvenance` records the catalog SHA-256 digest, feature IDs and
source URLs. The refresh tool accepts the original download path and Geofabrik’s
new path with a repeated region name. It preserves each configured source ID,
URL and local path so cached snapshots and OSM.fr fallback rules still apply.

After downloading the catalog, run the first command to refresh the polygons.
The second command checks them against the local catalog without editing files.

```sh
python tools/refresh_source_region_polygons.py --catalog /path/to/index-v1.json
python tools/refresh_source_region_polygons.py --catalog /path/to/index-v1.json --check
```

With discovery enabled the API and operator CLI compare configured regions
and the Geofabrik catalog at job creation. The source must cover the worker's
input extent including complete blocks where required, building buffers for
relation retries, or legacy calibration cells and their halo. The request
geometry stays unchanged. Equivalent catalog URLs retain configured paths,
IDs and pins. Offline or disabled discovery uses verified configured polygons.

The smallest covering envelope is the single-source baseline. If its file
size is known, compare measured alternatives by bytes scanned plus one
transfer for an absent or stale file. The resolver also searches the 16
lowest-cost intersecting Geofabrik extracts for combinations of up to four.
It subtracts verified polygons from the input window and requires no gap.
When comparable byte sizes are unavailable, it estimates cost from envelope
area with the same cache discount. It never needs remote size probes.

The worker leases the input files, requires the same OSM replication instant,
clips each to the processing extent with complete ways and smart relation
handling, then merges overlapping objects. Before publishing, it checks for
conflicting versions, missing way nodes and incomplete multipolygon or
building references. Other relations such as long-distance routes may extend
outside the map. Combined cache entries record each input digest. The worker
leases the resulting PBF like a single extract for generation and reuse.

The job stores the chosen inputs and a verified single-source fallback
when available. A failed download or unsafe merge can switch to that fallback
before build identity is reserved. The worker records the switch on the job.
Without a safe fallback the job fails closed. Cancellation, storage limits and
frozen build inputs prevent switching.

`config/geofabrik-source-fallbacks.json` selects a larger, containing source
for known incomplete regional extracts. Sichuan currently uses China's PBF:
the regional extract has missing relation references, while the China source
index has passed validation. This fallback is enabled only when
`MAP_PLATFORM_DEPLOYMENT_CHANNEL=development` while the larger map is being
qualified on a physical device. The fallback is applied when the job is created;
it never changes the source of an existing job. Resolution fails if the named
parent source does not cover the requested bounds. Remove the entry only after
a refreshed regional extract passes source-index validation.

Checksum-pinned sources are immutable. Mutable sources without a checksum are
revalidated at most once per `MAP_PLATFORM_SOURCE_CACHE_REVALIDATE_SECONDS`
using their HTTP `ETag` and `Last-Modified` validators. The cache records the
requested and resolved URLs, validators, download/validation timestamps, byte
count, and exact SHA-256 in `source-cache.json`, retaining provenance by region
and snapshot SHA after a newer PBF replaces the active file. An existing file
without that provenance falls back to its modification time and is replaced
atomically once it becomes due. Jobs continue to bind their work to the
verified file SHA-256. Empty files and changes to a tracked digest force an
unconditional replacement, except when a new explicit checksum verifies the
replacement. Every source download and refresh shares the volume reserve
(`MAP_PLATFORM_BUILDING_STORAGE_RESERVE_BYTES`, default 1 GiB), including
shadow and non-building jobs. Reclaim raw PBF space through the existing
revision-checked, lease-aware cache deletion path.

When an HTTP source declares `Content-Length`, the cache publishes it only
after receiving exactly that many bytes. A premature EOF is resumed from the
resolved source URL with `Range` plus a stable `ETag` or `Last-Modified`
validator. Conflicting range, size, URL, or validator responses fail closed and
leave the previous stable snapshot untouched.

## Coolify

Use `map-platform/deploy/compose.yaml` for Coolify production. It independently
pins the API/maintenance control plane and the signed-map worker to immutable
GHCR digests and is updated by a reviewed image-promotion pull request.
Use `map-platform/deploy/compose.development.yaml` for the isolated development
Coolify application. Its separate reviewed promotion advances API, maintenance,
and worker together without changing the production lock.
`map-platform/backend/docker-compose.yml` remains the local development and
image-build shape. The service stores mutable state in the `map-platform-data`
volume. The host needs enough CPU, RAM, and temporary disk for the largest
allowed PBF cut-out.

The local compose shape defaults `MAP_PLATFORM_PREPARATION_ESTIMATES_MODE` to
`shadow` and passes the estimator settings to API, worker, and maintenance so
local development records calibration revisions without exposing them to
clients. The digest-pinned development lock also defaults to `shadow`; the
production lock now defaults to `shadow` so it records bounded estimate
revisions and accuracy evidence without exposing unvalidated ranges to clients.

Configure each Coolify resource with repository base directory `/` and only its
own Compose location/watch path: `/map-platform/deploy/compose.yaml` for
production, or `/map-platform/deploy/compose.development.yaml` for development.
Keep runtime secrets in Coolify, but do not set image-selection variables there;
the channel-specific Compose lock is the deployment source of truth. See
`map-platform/deploy/README.md` for migration, promotion, and rollback.

Required Coolify secrets:

- `MAP_PLATFORM_DOWNLOAD_SECRET`: HMAC secret for signed map-pack downloads.
  Use a separate long random value so signed URLs survive API restarts without
  reusing another credential as the signing key.
- `MAP_PLATFORM_INSTALLATION_SECRET`: separate 32-byte-or-longer HMAC secret
  for stateless v2 installation credentials. Rotate it by moving the old value
  into comma-separated `MAP_PLATFORM_INSTALLATION_PREVIOUS_SECRETS`, deploy the
  new current value, then remove retired values after the app migration window.
- `MAP_PLATFORM_STRAVA_CLIENT_SECRET` and
  `MAP_PLATFORM_STRAVA_TOKEN_KEY_BASE64` when Strava import is enabled. Keep
  Development and Production values isolated and configure the complete set
  listed in **Strava route import** above.

The public iOS app contains no server-wide credential. It requests a unique
installation credential from `POST /v1/installations`, stores it in the
Keychain, and presents it only for installation-owned resources. Managed
installation issuance is accepted only after Apple App Attest validates the
app identity, environment, key, certificate chain, nonce, and (when present)
launch-validation extensions. New map work additionally requires a monotonic,
body-bound assertion. App Attest challenges, key bindings, receipts, and
counters live in `/data/app-attest.sqlite3`; that database must use the same
persistent volume and backup policy as the other control-plane state. Issuance,
map creation, download-URL creation, and the general public API are protected
by persistent limits in `/data/rate-limits.sqlite3`. Defaults are intentionally
conservative and can be tuned with:

- `MAP_PLATFORM_PUBLIC_REQUEST_LIMIT_PER_MINUTE` (default `240` per IP)
- `MAP_PLATFORM_INSTALLATION_ISSUE_LIMIT_PER_DAY` (default `3` per IP)
- `MAP_PLATFORM_APP_ATTEST_ROTATION_IP_LIMIT_PER_DAY` (default `12` per IP)
- `MAP_PLATFORM_APP_ATTEST_ROTATION_LIMIT_PER_DAY` (default `3` per installation)
- `MAP_PLATFORM_APP_ATTEST_CHALLENGE_TTL_SECONDS` (default `300`; allowed
  range `30` through `900`)
- `MAP_PLATFORM_MAP_CREATE_LIMIT_PER_HOUR` (default `4` per installation)
- `MAP_PLATFORM_MAP_CREATE_IP_LIMIT_PER_DAY` (default `20` per IP)
- `MAP_PLATFORM_DOWNLOAD_URL_LIMIT_PER_HOUR` (default `30` per installation)
- `MAP_PLATFORM_DOWNLOAD_URL_IP_LIMIT_PER_HOUR` (default `60` per IP)
- `MAP_PLATFORM_MAX_REQUEST_BODY_BYTES` (default `2097152` for every non-GET request; large enough for the maximum supported route corridor)

The API atomically places valid requests in a durable queue. Development allows
20 waiting jobs without a per-installation or rolling cost budget. Production
allows ten public waiting jobs, with two additional operator places, and at
most two waiting jobs per installation. Each stack starts one build at a time.
Accepted jobs remain queued while the worker is busy; only new requests are
rejected when the queue is full. Source and geometry limits, persistent request
rate limits, idempotent creation, and worker resource gates still apply.
Historical job records may contain `map-cost-v1` or `map-cost-v2` metadata;
those fields remain readable but do not affect the queue.

Production Compose requires `MAP_PLATFORM_TRUSTED_PROXY_CIDRS` to contain the
comma-separated CIDRs of the
Coolify reverse proxies that overwrite or append `X-Forwarded-For`. Forwarded
addresses are ignored unless the immediate peer is trusted, and the resolver
walks the chain from the right to prevent client-supplied spoofing. IPv6
addresses are grouped by `/64` so privacy-address rotation cannot trivially
bypass a per-client quota.

Required before enabling Bike Map Stream generation:

- `MAP_PLATFORM_MAP_SIGNING_KEY_ID`: restricted public identifier for the
  active dedicated P-256 map signing key.
- `MAP_PLATFORM_MAP_SIGNING_PRIVATE_KEY_BASE64`: base64 of an unencrypted PKCS8
  PEM P-256 private key. Do not reuse the firmware release key and never commit
  this value.

Supply map-signing secrets only to the worker service. The Internet-facing API
does not load the private key, and inline API workers are disabled in production
with `MAP_PLATFORM_INLINE_WORKER_ENABLED=0`.

Keep `MAP_PLATFORM_MAP_STREAM_ENABLED=0` until the firmware and iOS v2 path is
ready for explicit operator approval. The hardware matrix is optional manual
evidence; exact worker, signing-key, app, and firmware identities remain
mandatory. When generation is set to `1`, missing or invalid signing
configuration fails closed; the backend never emits an unsigned stream artifact.

Map-generation availability is defined in the reviewed, image-pinned
`map-platform/config/generation-profile-policy-v1.json` contract. Set
`MAP_PLATFORM_DEPLOYMENT_CHANNEL` explicitly to `development` or `production`;
invalid values fail startup. Development exposes renderer formats 1, 2, and 3
globally. Production exposes formats 1 and 2 globally and keeps format 3 in a
canary state. The authenticated `GET /v1/capabilities` response is generated
from the same policy used to admit jobs and includes the policy digest, so
clients never need to infer server support from an installation ID or a failed
job request.

OSM 3D-building target 3 retains the target-2 label/FMA1 contract, emits FMB v4
building sections and a signed artifact-derived height-provenance summary. The independent
`MAP_PLATFORM_BUILDING_PREPROCESSING_SCOPE_MODE` rollout control defaults to
`shadow`: it records the bounded selected-area plan while preserving the legacy
expanded source cut-out. Set it to `selected` to use the immutable source index,
sealed calibration generation, relation closure, and selected/aligned blocks
plus the bounded correctness buffer. Set it to `legacy` for emergency rollback
without shadow planning. Invalid values fail startup.
The `chunked_allowlist` mode enables the durable one-parent/many-internal-chunk
coordinator for an explicitly validated development or installation canary;
`chunked` is the full rollout mode. Both preserve the global source, relation,
memory, and artifact ceilings per internal task and require the shared durable
building-task store. Keep production on `shadow` until the benchmark, golden
equivalence, and device acceptance gates in the Shanghai orchestration plan are
complete.
`MAP_PLATFORM_BUILDING_TARGET3_ALLOWLIST` is reserved for production canaries
and accepts exact registered installation IDs. It has no effect in development,
where target 3 is already globally available, and it cannot enable a profile the
checked-in channel policy does not name as canary-capable. Rejected clients
receive a typed list of compatible renderer targets; Bicino intentionally does
not silently downgrade a requested 3D map. Changing rollout state does not
invalidate existing artifacts.

During selected-area preprocessing the public job status remains
`converting_features` for client compatibility. Its optional `progress` object
adds `phase`, `unit`, generic `completed`/`total`, and `indeterminate` fields
while retaining `completedBlocks`/`totalBlocks`. Calibration or source-index
units never count as completed blocks; `phase=block_encoding` resumes the
ordinary block fraction. Artifact metrics record both the bounded selected
scope and the legacy expanded-scope comparison, source/index/calibration
counts, phase timings, retry duration, and the final renderer diagnostics.

The retained Shanghai performance gate is a full legacy-cold/legacy-warm and
selected-cold/selected-warm target-3 run, not the synthetic scope calculator.
Run `tools/benchmark_building_pipeline.py suite --help` with a dated Geofabrik
Shanghai PBF and its verified SHA-256. The harness uses the same source and host
fingerprint for all four runs, measures peak RSS and first-progress timings,
records query bytes/object counts, requires byte-identical FMB blocks, proves a
cold-to-warm calibration-cache transition, and retains signed artifact
receipts. `tools/benchmark_building_scope.py` remains the quick geometry-only
check and cannot satisfy the performance gate by itself.

Signed artifact generation and client delivery are separate controls. The API
defaults `MAP_PLATFORM_MAP_STREAM_ROLLOUT_MODE` to `disabled`. Use `allowlist`
with `MAP_PLATFORM_MAP_STREAM_ROLLOUT_ALLOWLIST` for exact registered hardware
test installations. `percentage` additionally requires
`MAP_PLATFORM_MAP_STREAM_ROLLOUT_BASIS_POINTS`, a stable 32-byte-or-longer
`MAP_PLATFORM_MAP_STREAM_ROLLOUT_SECRET`, and an approved
`MAP_PLATFORM_MAP_STREAM_PROMOTION_ID`; `all` also requires an approved
promotion ID. The Docker build derives `producerBuildSha256` from the exact
worker source, pipeline configuration, Python dependency inventory,
architecture-qualified system packages, and native platform inventory. The
worker executes directly from that hashed source tree, verifies the runtime
package location, recomputes the content identity at startup, and signs it into
every stream manifest. It is not accepted from a build argument or runtime
label, and an approval-only control-plane commit does not change it.
Percentage and global modes refuse to start unless the promotion, current
hardware-requirements hash, and every signing key match the checked-in approval
and production trust registries. They serve only artifacts whose signed worker
content, key material, requesting iOS build, and required device firmware
identity match that approval. Pin the image anchor in
`map-platform/deploy/compose.yaml` to the immutable
`registry/repository@sha256:<digest>` reference used by the hardware run when
promoting. The worker pin supplies both the worker service image and the
API/worker admission identity, while the independently pinned control-plane
image can advance to carry a reviewed approval record without replacing that
tested worker. CI verifies that both digests resolve for Linux/AMD64 and carry
GitHub provenance from this repository's image workflow before the promotion
can merge. Coolify then deploys the reviewed immutable references without
selecting an image tag at runtime. See
`docs/map-stream-rollout-runbook.md` for commissioning, hardware acceptance,
promotion, rollback, retention, and rotation.

Before releasing either iOS channel, enable App Attest for its App ID and
signing profile. Development builds use the `development` entitlement and
`4H5PK8686H.LetItRide.BikeComputer.dev`; Production/TestFlight/App Store builds
use the `production` entitlement and
`4H5PK8686H.LetItRide.BikeComputer`. Deploy the backend before the App Attest
client build. Existing pre-attestation installations may continue reading
their owned resources, but the app creates a new attested installation before
it can submit new map work.

Useful production environment variables:

- `MAP_PLATFORM_ADMIN_TOKEN`: separate server-only bearer token for worker,
  source-cache, maintenance, and downloaded-map inventory API routes. If unset,
  those routes are disabled; the normal worker loop and CLI maintenance remain
  available.
- `MAP_PLATFORM_MAX_PENDING_JOBS`: maximum waiting jobs including a reserved
  return place for each running job until completion. Production defaults to
  `12` (10 public places plus two reserved for operators). Development defaults
  to `20` waiting jobs, with no rolling cost budget.
- `MAP_PLATFORM_MAX_PENDING_PER_INSTALLATION`: maximum public jobs waiting or running for
  one installation, default `2` in production and unlimited in development.
- `MAP_PLATFORM_OPERATOR_RESERVED_PENDING_JOBS`: production waiting places
  held for operator jobs, default `2`; development defaults to `0`.
- `MAP_PLATFORM_MAX_RUNNING_JOBS`: jobs a stack may actively build at once,
  default `1`. Development and production have separate workers and queues.
  An accepted waiting job reports a one-based estimated `queuePosition` in
  public job responses. It changes as jobs start, finish, or are cancelled;
  the worker may skip a yielded job that cannot currently resume.
  A full queue rejects a *new* request with `map_queue_full` or
  `installation_queue_full`; it does not fail an accepted job.
- `MAP_PLATFORM_MAX_ACTIVE_JOBS` and the former cost-budget variables are
  legacy settings and do not apply to the queue policy.
- `MAP_PLATFORM_JOB_RETENTION_DAYS`: days to retain ready job artifacts from
  their immutable completion time, default `30`; later downloads and label
  changes do not extend it. Must be between `1` and `3650`.
- `MAP_PLATFORM_MONITORING_RETENTION_DAYS`: days to retain completed map-build
  timing samples in `$MAP_PLATFORM_DATA_ROOT/map-monitoring.sqlite3`, default
  `90`. This is independent of map-artifact retention and must be between `1`
  and `3650`.
- `MAP_PLATFORM_MONITORING_SUMMARY_RUN_LIMIT`: maximum number of most-recent
  in-window timing samples loaded for an aggregate summary, default `50000`,
  maximum `1000000`. Responses report the matching count, sampled count, limit,
  and whether the summary was truncated.
- `MAP_PLATFORM_PREPARATION_ESTIMATES_MODE`: `off`, `shadow` (default for the
  pinned Coolify compose and local development), or
  `public`. `off` omits generation and the public field; `shadow` stores
  revisions for accuracy review but omits the public field; `public` returns
  the latest validated revision on the existing installation-scoped job API.
- `MAP_PLATFORM_ESTIMATOR_WORKER_CLASS` and
  `MAP_PLATFORM_ESTIMATOR_WORKER_CONCURRENCY_CLASS`: reviewed performance-class
  tokens shared by API and worker. The defaults (`unclassified` and `single`)
  identify the unreviewed default cohort; the separate validated-confidence
  ceiling keeps confidence low until shadow evidence is approved.
- `MAP_PLATFORM_ESTIMATE_MIN_HISTORY_SAMPLES` (default `20`) and
  `MAP_PLATFORM_ESTIMATE_HIGH_CONFIDENCE_SAMPLES` (default `50`): compatible
  successful samples required for medium/high confidence. Sparse history may
  widen but cannot narrow the checked-in baseline.
- `MAP_PLATFORM_ESTIMATE_VALIDATED_CONFIDENCE`: reviewed confidence ceiling,
  default `low`. Raise it to `medium` or `high` only after the corresponding
  shadow coverage gates pass; sample count alone cannot exceed this ceiling.
- `MAP_PLATFORM_ESTIMATE_MAX_REVISIONS_PER_JOB` (default `16`),
  `MAP_PLATFORM_ESTIMATE_MIN_UPDATE_SECONDS` (default `5`), and
  `MAP_PLATFORM_ESTIMATE_MATERIAL_CHANGE_BPS` (default `1000`) bound revision
  churn. Phase, retry, and confirmed reuse transitions may publish immediately.
- `MAP_PLATFORM_ESTIMATE_MAX_SECONDS`: maximum public range endpoint, default
  `604800` (seven days). Invalid or larger ranges become unavailable rather
  than being silently clamped.
- `MAP_PLATFORM_PREPARATION_ESTIMATE_MODEL_PATH`: optional path to a reviewed
  profile. The default is the checked-in
  `config/preparation-estimate-profile-v1.json`; model/profile changes do not
  enter map IDs, cache keys, manifests, signatures, or artifact bytes.
  Renderer format 4 has a low-confidence shadow baseline that includes the
  paired topography-generation stage. Its initial range was checked against
  the only two successful development format-4 builds recorded by 2026-09-25:
  3.79 km2 in 25 seconds and 420.12 km2 in 1,287 seconds. These observations
  set the baseline; they are not independent validation. Keep format-4 ranges
  private until additional small, medium, dense, and sparse builds establish
  coverage and range width under the shadow-validation gates in
  [the historical implementation plan](https://github.com/seichris/open-bike-computer/blob/d43ef487db3a85691d186067fb78f1d0952ca877/docs/plans/offline-map-preparation-time-estimates-implementation-plan.md).
- `MAP_PLATFORM_MAINTENANCE_INTERVAL_SECONDS`: maintenance-service cleanup interval,
  default `3600`.
- `MAP_PLATFORM_MAINTENANCE_MAX_GC_ITEMS`: maximum content objects attempted
  per maintenance cycle, default `100`.
- `MAP_PLATFORM_CATALOG_PUBLICATION_RETRY_BATCH`: maximum catalog publication
  retries per maintenance cycle, default and hard maximum `4`. A local
  preflight failure alone cannot initiate publication after expiry. Pending
  sends and ambiguous failures keep objects protected across expiry and retry
  with the original publication ID. Local downloads remain expired. Resolve
  channel or delivery policy conflicts before retrying an older publication.
- `MAP_PLATFORM_CATALOG_RETENTION_BATCH`: maximum catalog retention objects per
  maintenance cycle, default and hard maximum `5`. Together the defaults use
  at most 15 catalog mutation calls per channel and leave half of the
  30/minute service limiter available for immediate publication and promotion.
- `MAP_PLATFORM_WORKER_HEALTH_MAX_AGE_SECONDS`: maximum age of the real worker
  heartbeat, default `120`. Idle polls and the active job-lease thread refresh
  it, so queue-lock stalls become unhealthy without misclassifying long builds.
- `MAP_PLATFORM_ARTIFACT_STORE`: `filesystem` (default), `mirror`, or `s3`.
  `mirror` keeps the filesystem as the read/download primary while writing and
  deleting both stores, which supports a measured R2 migration. Filesystem
  objects live on the persistent data volume and are written immutably by
  content key. Use `s3` for multi-host production durability.
- `MAP_PLATFORM_ARTIFACT_ROOT`: filesystem object root, default
  `$MAP_PLATFORM_DATA_ROOT/artifacts`.
- `MAP_PLATFORM_S3_BUCKET`, `MAP_PLATFORM_S3_PREFIX`, and optional
  `MAP_PLATFORM_S3_ENDPOINT_URL`: S3-compatible storage destination. Standard
  `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, and `AWS_REGION` configure the
  client. Grant only object read/write/delete within the configured prefix.
- `MAP_PLATFORM_S3_CHECKSUM_MODE`: `sha256` (default), `md5`, or
  `metadata-only`. Prove the selected R2 mode with
  `tools/check_r2_compatibility.py` before rollout; prefer SHA-256 and use MD5
  only when the endpoint rejects SDK SHA-256 checksum headers.
- `MAP_PLATFORM_PREPARATION_STORE=contabo-s3` enables a separate worker-only
  Contabo object cache for pinned topography indexes and DEM tiles. Configure
  `MAP_PLATFORM_PREPARATION_S3_ENDPOINT_URL`,
  `MAP_PLATFORM_PREPARATION_S3_BUCKET`,
  `MAP_PLATFORM_PREPARATION_S3_ACCESS_KEY_ID`, and
  `MAP_PLATFORM_PREPARATION_S3_SECRET_ACCESS_KEY` with a dedicated Contabo user
  restricted to the preparation bucket by bucket policy. The worker writes
  below the `map-preparation-v1` prefix. The default is `disabled`; final map
  artifacts remain in their existing store. Run the isolated compatibility check below
  against the selected Contabo bucket before enabling the worker. It writes and
  deletes only random disposable objects. Both local and restored tiles are
  rehashed against immutable receipts before use. OSM source shards are a
  separate later rollout and are not claimed by this setting.

  ```sh
  MAP_PLATFORM_PREPARATION_SPIKE_CONFIRM=delete-disposable-object \
    python tools/check_contabo_preparation_compatibility.py
  ```
- Prepared OSM source snapshots use the same worker-only Contabo store. Run the
  offline preparer against one **pinned, checksum-verified** source PBF on a host
  with measured scratch capacity and the intended shared cache root. It builds
  and validates the complete source index and calibration generation. On the
  existing VPS, omit `--publish-contabo` to use its local `/data/building-cache`
  without purchasing Object Storage. Add the flag only after a separate
  preparation bucket is configured; it publishes chunked immutable files for
  cross-host restore:

  ```sh
  python tools/OSM_Extract/scripts/precompute_building_source.py \
    --source-pbf /path/to/pinned-source.osm.pbf \
    --source-sha256 EXACT_64_HEX_SHA256 \
    --rules tools/OSM_Extract/conf/building_height_rules.yaml \
    --cache-root /data/building-cache \
    --publish-contabo
  ```

  The ready-only index and calibration readers do not reread the source PBF;
  they bind the requested source SHA-256 to the sealed cache manifests. The
  existing source/calibration readers validate restored artifacts before
  use. Set `MAP_PLATFORM_PREPARED_SOURCE_SNAPSHOTS` to comma-separated exact
  PBF SHA-256 values to require ready preparation for those snapshots only;
  a missing or corrupt generation fails closed without starting a full-source
  scan in a user job. `MAP_PLATFORM_SOURCE_PREPARATION_MODE=prepared-only`
  applies the rule to every snapshot; its default is `demand`. The restore
  admission limit is `MAP_PLATFORM_SOURCE_PREPARATION_MAX_RESTORE_BYTES`
  (default 64 GiB per file) plus a 2 GiB free-space reserve. Do not enable a
  snapshot until its cold restore, source-index validation, calibration
  validation and regional output comparison have passed. This path reuses
  one complete regional snapshot. For selected ready snapshots, building
  closure is exported from the verified index and merged with the clipped PBF
  without `osmium getid` over the country source. To avoid the initial country
  `osmium extract` for a measured region, prepare a complete one-degree grid
  from the same pinned PBF before enabling the separate shard gate:

  ```sh
  python -m map_platform.source_shards \
    --source-pbf /path/to/pinned-source.osm.pbf \
    --source-sha256 EXACT_64_HEX_SHA256 \
    --cache-root /data/building-cache \
    --west INTEGER --south INTEGER --east INTEGER --north INTEGER
  ```

  The bounds are integer longitude/latitude edges, with east and north
  exclusive; choose a grid that covers the full source rectangles of pilot
  jobs, including their building buffer. One generation is capped at 256
  cells and one request at 64 cells or 8 GiB of shard input. Preparation runs
  one `osmium extract` multi-output scan, verifies each shard and publishes
  the complete generation atomically. After an equivalent-output and disk
  comparison, set `MAP_PLATFORM_SOURCE_SHARD_MODE=prefer-prepared` on the worker.
  Extraction for standard and topo maps uses verified local shards wherever a
  sealed generation covers the complete request. Outside prepared coverage it
  reads the pinned source PBF, so map creation remains available in every
  supported area. A corrupt shard or manifest fails closed; only absent coverage
  uses the source PBF. `prepared-only` remains available for a deliberately
  restricted region and rejects missing coverage for snapshots in
  `MAP_PLATFORM_PREPARED_SOURCE_SNAPSHOTS`. The preferred regional path does not yet avoid the
  source-cache validation of the original PBF or establish a planet generation;
  global capacity, incremental publication and cross-region seams remain
  separate gates. Preparation and request assembly retain at least 16 GiB
  of free local disk in addition to their estimated shard input.
- `MAP_PLATFORM_S3_API_ACCESS_KEY_ID`,
  `MAP_PLATFORM_S3_API_SECRET_ACCESS_KEY`, and optional
  `MAP_PLATFORM_S3_API_SESSION_TOKEN`: separate short-lived API credentials
  restricted to presigning/reading objects. Worker credentials use the normal
  AWS variables, including `AWS_SESSION_TOKEN` when present. Workload-identity
  deployments may instead set
  `MAP_PLATFORM_S3_API_USE_DEFAULT_CREDENTIAL_CHAIN=1`; API S3 startup otherwise
  fails closed rather than silently inheriting worker credentials.
- `MAP_PLATFORM_CATALOG_URL`, `MAP_PLATFORM_CATALOG_CHANNEL`,
  `MAP_PLATFORM_CATALOG_SERVICE_KEY_ID`, and
  `MAP_PLATFORM_CATALOG_SERVICE_SECRET`: opt into authenticated publication of
  verified READY artifacts to the shared Cloudflare map catalog. Catalog
  failure is recorded but never demotes a locally READY map.
- Optional complete `MAP_PLATFORM_CATALOG_REQUIRED_FIRMWARE_*` tuples bind a
  catalog stream to an exact reviewed firmware identity. iOS compatibility is
  instead an immutable `readerRequirements` contract (stream and manifest
  schema, renderer format, and required features) matched against the app's
  discrete `readerCapabilities`; app build identity remains audit context and
  never expires otherwise compatible map bytes.
- `MAP_PLATFORM_DYNAMIC_SOURCE_DISCOVERY`: enable Geofabrik catalog discovery,
  default `1`.
- `MAP_PLATFORM_GEOFABRIK_INDEX_URL`: provider catalog URL, default
  `https://download.geofabrik.de/index-v1.json`.
- `MAP_PLATFORM_GEOFABRIK_INDEX_CACHE`: catalog cache path, default
  `$MAP_PLATFORM_DATA_ROOT/source-catalogs/geofabrik-index-v1.json`.
- `MAP_PLATFORM_GEOFABRIK_SOURCE_FALLBACKS`: tracked source-fallback policy
  path, default `config/geofabrik-source-fallbacks.json`.
- `MAP_PLATFORM_GEOFABRIK_INDEX_TTL_SECONDS`: catalog cache TTL, default
  `86400`.
- `MAP_PLATFORM_GEOFABRIK_FAILURE_COOLDOWN_SECONDS`: fail-fast interval shared
  by concurrent catalog callers after an upstream failure, default `30`.
- `MAP_PLATFORM_SOURCE_CACHE_REVALIDATE_SECONDS`: maximum age of upstream
  validation for checksum-less source PBFs, default `86400` (24 hours). `0`
  revalidates on every cache use; invalid or negative values fail startup.

Completed jobs expose an `artifacts` array. A client refreshes the immutable
stream URL with:

```text
POST /v1/map-packs/{mapId}/artifacts/bike-map-stream-v1/download-url
  ?jobId={jobId}
  &clientInstallationId={installationId}
  &signedManifestReceipt={receipt}
```

Before creating v2 jobs, the app calls `POST /v1/installations` and stores
the returned installation ID and high-entropy token in the Keychain. Requests
for that registered installation send the token as `X-Installation-Token`.
Existing credentials periodically call the same endpoint with their installation
ID and token so the server can refresh them onto the current installation secret
before a previous secret is retired.
An app build with production stream keys also sends `X-Map-Stream-Trust` as a
comma-separated set of exact `keyId=SHA256(X9.63 public key)` capabilities.
It sends its `CFBundleVersion` as `X-Map-Stream-App-Build`. Without both
capabilities, or when a promoted build differs from the approval, the API keeps
returning only the ZIP artifact even if the installation is in the rollout
cohort.
Artifact URL refresh always requires this installation-bound credential; the
bundled app API token and a caller-supplied installation ID are not sufficient.
Issuance is stateless: the server writes no per-installation file, so repeated
bootstrap calls cannot consume the map data volume. New issuance is protected
by the persistent IP quota; authenticated refreshes remain subject to the
general public API quota.

The receipt is required for stream URL refresh, so an expired URL can be
replaced without changing artifact identity. Filesystem storage returns a
short-lived application-signed download route; S3 storage returns a short-lived
presigned GET URL.

For signing-key rotation, first ship the new public key in both trust stores,
then change the backend key ID/private key, retain the previous verification key
through the artifact-retention window, and remove it only after old artifacts no
longer need transfer. Object keys include the key ID, exact public-key
fingerprint, producer build SHA-256, and signed manifest receipt, so rotations
and candidate builds never overwrite one another.

Publication leases, superseded retry objects, terminal failures, and expired
artifacts feed a durable garbage-collection queue in job metadata. Maintenance
deletes each object outside the global job lock under a bounded striped fenced lock;
transient deletion failures remain queued and cannot stop normal worker jobs.
The production Compose shape runs this bounded work in a separate maintenance
service with its own heartbeat; the map-build worker never waits for S3 GC.
The durable round-robin cursor prevents one undeletable object from starving
later cleanup work.
The maintenance heartbeat allowance is derived from its configured interval, so
long but intentional sleep intervals do not trigger restart loops.

Tailscale SSH can still be used for bootstrap and incident response when browser
authorization has been completed, but normal deploys should go through Coolify.

### Komoot route imports

In the iPhone app, open **Saved Routes → Import from Komoot** and paste the full
tour link. The app stages the GPX in its existing route preview. Saving adds
the route to the phone library.

An operator can distribute a specific GPX before partner credentials are
available. On macOS, run the following command against the intended API data
volume. Enter the full Komoot share URL at the private prompt. Chrome opens
the tour using its normal profile. Choose **Download GPX** on Komoot. The
publisher picks up the new tour-specific file from Downloads. Pass
`--downloads DIR` if Chrome saves elsewhere.

```sh
python -m map_platform.komoot --data-root /path/to/api-data publish --chrome
```

For a containerized API, provide the exported GPX inside the container and
run `python -m map_platform.komoot --data-root /data publish --gpx /path/to/route.gpx`.
Run `python -m map_platform.komoot --data-root /data unpublish` to withdraw
a publication. Republishing the tour replaces the GPX and its accepted link
atomically. Locale and referral parameters may vary. A private publication
requires the original share token. Use `--public` with a bare tour URL only
when intentionally publishing to anyone with the tour ID.

Publications are independent snapshots. Withdrawing sharing on Komoot also
requires withdrawing the Bicino publication to stop new imports. Riders who
already saved a GPX keep their copy. The API volume stores route bytes and a
hash of the share token. Chrome manages its own account session.

Each installation can request 30 Komoot route imports per hour by default. Set
`MAP_PLATFORM_KOMOOT_ROUTE_IMPORT_LIMIT_PER_HOUR` to adjust the limit.

For partner-authorized imports, configure the API service's `KOMOOT_CLIENT_ID`,
`KOMOOT_CLIENT_SECRET`, and `KOMOOT_TOKEN_KEY` (a stable Fernet key). Leave
all three unset to serve publications only. An unpublished link prompts the
rider to connect using Komoot's OAuth device-code flow with the `profile`
scope. Bicino sends the rider's bearer token and the supplied share token to
Komoot's partner GPX endpoint. Komoot decides export eligibility. The API
stores grants encrypted per Bicino installation on its persistent volume.
**Disconnect Komoot** deletes the locally held grant. Riders can also revoke
access in their Komoot account.

[Komoot OAuth](https://static.komoot.de/doc/auth/oauth2.html) ·
[Partner GPX endpoint](https://static.komoot.de/doc/external-api/v007/index.html)
