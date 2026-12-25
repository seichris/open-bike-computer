# World Radio wire fixtures

`world-radio-v1.txt` contains independently specified request/status bytes and
malformed inputs. It is intentionally not generated from either codec.
`test_world_radio_protocol.cpp` checks firmware decoding and encoding;
`WorldRadioTests.swift` checks phone decoding and status encoding against the
same file. Run the tests from the repository root (C++ also supports `esp32/`).
The optional first C++ argument overrides the fixture path.

Coverage includes negative and boundary E7 coordinates, `UInt32.max` request
identity, full UTF-8 byte budgets (48/28/24), NFC accents, reserved bytes,
unknown versions/commands/states, zero IDs and short/overlong packets.
There are no protocol layout or version changes in the reuse refactor.

# Route elevation fixtures

`route-elevation-v1/` is generated from the backend processing reference by
`tools/generate_route_elevation_fixtures.py`; `--check` fails on drift.

- `processing.json`: route geometry, raw or GPX-vertex heights and structure
  spans with the expected canonical samples, statistics, quality, display
  points and progress queries. Python and Swift reprocess every case within the
  listed tolerances; display points and queries are exact.
- `transfer-v1.txt`: `name hex` ELV1 bodies, frames, progress, state and EAK1
  bytes derived from the committed rounded values, plus malformed bodies.
  `RouteElevationTests.swift` checks the phone encoder and
  `test_route_elevation_protocol.cpp` the firmware decoder against them.
- `service-response-v1.json`: a ready `POST /v1/route-elevation-profiles`
  answer the Swift decoder validates.

Terrain values are synthetic; no case claims measured accuracy.

# Map reader capability fixture

`map-reader-capabilities-v1.txt` holds the exact `mapReader` objects that
firmware reports in its authenticated map transfer status: `production` for
profiles without the POI reader and `map_pois` for profiles with it.
`test_map_compatibility_corpus.cpp` requires the firmware string to match for
both builds; `MapCompatibilityContractTests.swift` decodes both lines and
installs the frozen durable map corpus against them. See
[durable map compatibility](../../docs/map-compatibility-contract.md).

# Strava upload answers

`strava-upload-outcomes-v1.json` holds answers from Strava's uploads endpoint
and what each means to Bicino, once for the answer to the post (read by the
app) and once for an upload status read (read by the map server). The table
itself is described in `map-platform/backend/map_platform/strava_outcomes.py`;
the first row that fits decides. Every case with Strava's wording appears in
plain form, in upper case, HTML-escaped, with JSON escapes left in the text,
with both, and with the JSON encoder's own escapes. Each case gives the
outcome, the activity number and the upload ID. An answer that is not UTF-8 JSON, is over 64 KiB or
nests arrays and objects more than 32 deep is no answer; the depth is counted
before parsing, outside strings, so every parser gives the same result. Two
cases pin how: an escaped backslash right before a closing quote ends the
string (a reader that looks only at the character before a quote misses the
nesting after it), and a combining mark right after a quote does not hide the
quote. Count over UTF-8 bytes or Unicode scalars, never over grapheme clusters
such as Swift's `Character`, which joins a quote and the mark after it.
Numeric character references are read as Python's `html.unescape` reads them,
with any number of leading zeros: three cases spell the deleted wording and a
duplicate's separator with references padded to more than 12 digits.
Activity and upload IDs exceed 53 bits, so a reader that goes through a double
fails.

`test_strava_outcomes.py` checks the server against every case; the app's
tests must check the same file. `knownFileProblems` is empty: neither
Strava's pages nor the Strava test showed a wording for a file it cannot read,
and an unknown wording counts as unclear. Wording is learned with the probe on
a test account, never from riders' answers.

# Route archive fixtures

`route-archive-v1/` holds route archives written from the same inputs (an
imported GPX route and a saved route-service route, the Dubai answer in
`bicycle-detour-v1/`) by `main`'s code before instruction templates
(`main-*.json`, commit in `SOURCE`) and by the current code (`new-*.json`).
`ios-app/scripts/check-route-archive-compatibility.py` builds both versions'
readers and decodes every archive with each, then compares the checked-in
files with what each version writes. The saved-route suite uses
`--fetch-pinned` to obtain that exact commit if the checkout lacks it.
`--update-fixtures` replaces only `new-*.json` after the compatibility
checks pass. Keep `SOURCE` and the two pre-template archives together.
`NavigationInstructionWriterTests.swift` reads both with the current code and
requires the new archives to have no field the old ones lack.
