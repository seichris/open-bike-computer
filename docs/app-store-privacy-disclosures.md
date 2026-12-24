# App Store privacy disclosures

Updated for the optional Strava ride upload on December 24, 2026.

This file is the source-of-truth answer sheet for App Store Connect. It does not
publish or change App Store Connect. Reconfirm the production configuration and
third-party dependencies immediately before submission.

Apple defines data as collected when it is transmitted off the device in a way
that lets the developer or a third party access it for longer than needed to
service a real-time request. Apple also says data processed only on device does
not need to be disclosed. App-level answers must cover every included platform.

References:

- [App privacy details](https://developer.apple.com/app-store/app-privacy-details/)
- [Manage app privacy in App Store Connect](https://developer.apple.com/help/app-store-connect/manage-app-information/manage-app-privacy)
- [Privacy manifest files](https://developer.apple.com/documentation/bundleresources/privacy-manifest-files)

Use this public URL for both the App Store Connect privacy-policy field and the
in-app privacy links:

`https://github.com/seichris/open-bike-computer/blob/main/ios-app/PRIVACY_POLICY.md`

Verify that the URL resolves after this release branch is merged and before
submitting the build.

## App Store Connect answers

Select **Yes, we collect data from this app** because the optional offline-map
service stores map request geometry, an installation identifier, map-job and
download history, and any custom saved-map name the rider chooses to sync. If
the rider connects Strava, the service also stores an encrypted Strava athlete
ID and token bundle linked to authorized installations. The private library
stores eligible signed-in route saves under the Bicino account shared with
bicino.com, independently of public sharing and group rides.

| Data type | Collected | Purpose | Linked to identity | Tracking | Reason |
| --- | --- | --- | --- | --- | --- |
| Precise Location | Yes | App Functionality | Yes | No | The private library stores exact route geometry and derived previews. Group rides and explicit per-friend toggles share fresh location with their selected audience, and optional route sharing and invitation previews contain route geometry. An offline-map bounds, polygon, or route-corridor request contains precise coordinates and is stored with the requesting app installation ID so the service can build, recover, and deliver the map. |
| Device ID | Yes | App Functionality | Yes | No | The app creates a random installation ID used to authenticate and scope map jobs. It is not an advertising ID or hardware identifier. |
| User ID | Yes | App Functionality | Yes | No | The private library and optional social features use a stable Firebase account ID, username, friendships and invitations. When the rider optionally connects Strava, Bicino stores the Strava athlete ID and OAuth token bundle encrypted at rest and bound to the random app-installation ID so it can import that rider's routes. |
| Other User Content | Yes | App Functionality | Yes | No | Saved route archives include names, directions and source references. A custom saved-map display name is free-form text that can be synced to the map job so the rider sees the same name when the app recovers that job. |
| Product Interaction | Yes | App Functionality | Yes | No | The service retains installation-linked map-job state, request/status timestamps, and download receipts so the app can list, recover, retry, and explain offline-map requests. Strava may also monitor API usage for a connected athlete under its API Policy. |
| Name | Yes | App Functionality | Yes | No | The optional profile stores the chosen rider name; the sign-in provider can supply an account name. |
| Email Address | Yes | App Functionality | Yes | No | Firebase Authentication stores the email or private relay address supplied by the selected sign-in provider. |
| Photos or Videos | Yes | App Functionality | Yes | No | The optional profile photo is sanitized and stored privately; group invitations can expose route-map preview images through an unguessable public preview URL. |
| Contacts | Yes | App Functionality | Yes | No | The optional friends feature stores the rider’s accepted friendships, which form the account’s social graph. The app does not read the phone address book. |
| Health | Review before release | App Functionality | Yes | No | The iPhone sends the selected workout file directly to the rider’s Strava account. Bicino receives the workout ID, start and end times and upload status. |
| Fitness | Yes | App Functionality | Yes | No | Creating or joining a group ride, or enabling a friend’s live sharing toggle, shares GPS-derived speed, distance, moving time, and elapsed time with that audience. Optional Strava uploads also use workout identifiers and timestamps for duplicate detection. |
| Crash Data / Performance Data | No | — | — | — | The app contains no developer or third-party crash-reporting or performance SDK. Apple-operated diagnostics are not developer collection unless exported to the developer. |

For all ten selected types, choose **App Functionality**, **Data Linked to the
User**, and **Not Used for Tracking**. Apple treats linkage through a device or
other identifier as linked even when the app has no account or real-world name.

**Confirm before submission** whether the workout identifiers and times
retained by Bicino and the optional direct export to Strava require updates
to the Health and Fitness disclosures. Reconcile the privacy manifest,
release asset tests, public policy and App Store answers before release.

## Production checks before publishing answers

- Confirm the release build still has no analytics, advertising, crash-report,
  or diagnostic-upload SDK.
- Confirm HealthKit measurements and raw workout tracks are absent from backend
  requests and logs. Social Group Rides and direct friend sharing send only the disclosed live GPS and
  basic statistics; user-owned shared routes and invite images follow their
  explicit sharing actions.
- Confirm Watch online-routing origin/destination and returned MapKit route are
  used only for the rider's real-time request, remain absent from Bicino backend
  traffic and logs, and are not written to the offline route store.
- Confirm saved-route bicycle detours (`POST /v1/bicycle-detours`) are asked
  only after MapKit had no cycling route, carry exactly the rider position and
  one rejoin point (also when relayed from a Watch-owned ride through the
  iPhone), require an App Attest-enrolled installation, are served by Bicino's
  own Valhalla server, and leave no coordinates in storage or logs. On a Watch
  ride they stop, including any request in flight, as soon as online routing
  is turned off.
- Confirm Create a Route's Road, Gravel and Everyday modes (`POST
  /v1/bicycle-routes`) send one request per leg carrying only that leg's two
  end points, the chosen profile and the locale, require the installation
  credential, are served by Bicino's own Valhalla server, and leave no
  coordinates in routing storage or logs. Saved Bicino plans can sync privately,
  while Watch transfer and social sharing remain excluded for those plans.
- Verify paired favorites and eligible Watch transfers separately from account
  sync. Signed-in GPX, Bicino plan and Strava saves can upload archives and
  private card data to bicino.com. Apple Maps routes are excluded from this
  library. Verify a signed-out save needs an explicit account choice and that
  switching accounts cannot publish another account's copy.
- Confirm the Strava import relay uses private, no-store responses. The phone
  and Watch cache lasts at most seven days per import or reload. The separate
  private library keeps Strava archives indefinitely until deletion, including
  coordinates, directions, provider, title, preview and source URL. Check the
  retention decision in docs/social-riding-operations.md before release.
- Check that viewing a recorded ride reads only the workout and its route.
  MapKit supplies the basemap for the displayed area. Bicino draws the track
  in memory. Confirm no workout geometry or image enters the saved route
  cache, the synced library or a Strava upload as a result of previewing.
- Verify that Strava upload starts only with explicit rider action. Confirm
  that the ride file goes directly to Strava and the service receives the
  workout UUID, start and end times, grant requests, outcome codes and
  provider identifiers. Test disconnect during a pending send and verify
  the local history is removed. Check 180-day retention for settled rides.
- Confirm the authenticated athlete route catalog returns only allow-listed
  summary fields, remains in iPhone memory only while the import page is open,
  and never exposes athlete IDs or OAuth tokens to the app.
- Confirm device expiry removes cached route fields and queues Watch removal,
  leaving only the user/local reload bookmark on iPhone, and that its one-tap
  reload starts a fresh seven-day window.
- Confirm connected iPhones revalidate eligible Strava routes after 24 hours,
  authoritative unavailability purges route data immediately, and transient
  failures preserve an otherwise unexpired offline route.
- Test linked route and bookmark deletion, delayed account sync and removal
  on bicino.com. Verify disconnect with basic read permission, independent
  cleanup after local or network failure, exact Watch acknowledgement and
  protection of a different authorization. A phone can disconnect while other
  phones retain access. Last-phone removal requests provider revocation.
- Confirm inactive Strava connections are revoked and deleted after at most 30
  days without an authenticated integration request, and pending revocations
  retain encrypted credentials only for retry and are deleted after success or
  no later than 30 days after disconnection.
- Confirm the backend uses Strava's current Basic-authenticated `/oauth/revoke`
  flow with the encrypted refresh token and does not regress to the legacy
  deauthorization endpoint before its announced retirement.
- Reconfirm that the approved route provider permits every shipped persistence,
  attribution, and non-Apple accessory-display use. The maintainer explicitly
  enabled transient Apple Maps route elevation lookup on 23 October 2026; see
  `docs/reviews/mapkit-route-storage-2026-09-15.md` for the implementation-policy
  record and the separate licensing-review status.
- Confirm `maps.8o.vc` stores map geometry only for requested map jobs and does
  not repurpose it for analytics, advertising, or tracking.
- Confirm route elevation requests (`POST /v1/route-elevation-profiles`) are
  served in real time only: the geometry is neither stored nor logged, the
  in-memory replay cache holds no coordinates and expires within 10 minutes, the
  Geoapify request carries only sample coordinates from the server, and the
  credit ledger keeps only installation pseudonyms with day-scoped counts that
  expire within 48 hours. Imported GPX and selected active or saved Apple Maps
  routes may reach this endpoint, and so may direct Strava imports whose own
  heights are missing or unusable (approved 2026-11-21, tagged `strava`). This adds
  Apple Maps route coordinates to the same real-time-only elevation processing
  described above; recheck these retention guarantees against the Precise
  Location answer before publishing.
- Confirm custom map names, job/status timestamps, and download receipts remain
  limited to installation-scoped map listing, recovery, and delivery.
- Confirm reverse-proxy and infrastructure access-log retention. The app
  backend pseudonymizes addresses in its own rate-limit database, but any
  separately retained raw IP address must be evaluated under Apple's current
  guidance and disclosed if required.
- Confirm the production map-job and artifact retention configuration and make
  the public privacy policy match it. The release policy anchors ready-map
  artifact expiry to the immutable completion time at 30 days, begins bounded
  deletion batches during hourly maintenance, and retains installation-scoped
  job records until verified deletion or service decommissioning.
- Confirm scheduled maintenance runs at least hourly, processes the documented
  artifact-deletion batches, and independently deletes expired rate-limit
  pseudonyms even when the API receives no later request.
- Confirm each infrastructure provider processing app data is bound to use it
  only on our instructions and provide the same or equivalent protection stated
  in the public policy.
- Open the privacy-policy link from both iPhone Settings and Watch Settings,
  and confirm the same URL is entered in App Store Connect metadata.
- Review the App Store product-page preview before selecting **Publish**.

## Bundled privacy manifests

`BikeComputer/PrivacyInfo.xcprivacy` declares the precise-location, device-ID,
user-ID, other-user-content, product-interaction, name, email-address, photo,
social-graph contacts, and GPS-derived fitness collection above, no
tracking, and the iOS app's required-reason API use.
`BikeComputerWatch/PrivacyInfo.xcprivacy` declares no developer collection or
tracking. HealthKit access itself remains controlled by the entitlement,
permission strings, and system authorization rather than being misrepresented
as server collection.

Apple can change privacy definitions and allowed required-reason API codes.
Validate these files with the shipping Xcode version and Apple's current
documentation for every release.

## Optional paired-Mac diagnostics handoff

The optional Mac handoff uses the local network in the foreground. Confirm
the schema-3 one-use enrollment file expires within 24 hours. The independent
phone credential and exact certificate pin stay in device-only Keychain.
A confirmed pairing lasts until phone unpair or Mac revocation. Verify delivery
the next day, rejection of unused expired enrollment, and the original expiry
for legacy schema-2 pairings. Unpairing stops local delivery. When offline,
revoke on the Mac separately. Verify local evidence, pending recipient outboxes
and the Mac inbox survive unpairing. No arbitrary commands,
remote UI actions, credentials, exact GPS, route text or raw health/sensor streams
are exposed. Durable recipient-scoped outboxes retry after foreground/network
restoration. Review the final App Store privacy answers and local-network usage
description against this optional transfer, rather than claiming the app never
transmits diagnostics under any circumstance.
