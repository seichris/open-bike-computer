# Device strings

Every text the Bicino draws itself lives in one file,
[`esp32/i18n/device-strings.json`](../esp32/i18n/device-strings.json). Screen
and presenter code looks text up by name:

```cpp
#include "../../i18n/i18n.hpp"   // relative, for the PlatformIO LDF
lv_label_set_text(label, i18n::tr(i18n::Text::NearbyShowButton));
```

The AMOLED firmware contains English, German, Spanish, French, Italian,
Simplified Chinese and Traditional Chinese. E-paper offers the five Latin
languages. English is the initial language, the fallback for unsupported
settings and the reset value when the owner is removed. The phone chooses
the language after capability negotiation. The UI task refreshes existing
labels on a change. Wire IDs and table indexes are mapped by code.

## The active language

`i18n.hpp` also holds the device's language, header-only and free of Arduino:

```cpp
enum class LanguageId : uint8_t { English, German, Spanish, French, Italian,
                                  ChineseSimplified, ChineseTraditional };
constexpr bool languageIdFromCode(const char *code, LanguageId *out); // "de", "zh-Hant"
constexpr bool tableForLanguageId(LanguageId id, Language *out);      // false: no table
constexpr uint16_t availableLanguageMask();  // bit 1 << LanguageId, English always
LanguageId activeLanguageId();
Language activeLanguage();
bool setActiveLanguage(LanguageId id);  // false, and English, when there is no table
inline constexpr uint8_t kFontLetterSet; // 0 ASCII, 1 Western, 2 Central European
```

`LanguageId` numbers travel over Bluetooth (map setting `42`, CAP2 record `7`,
see `docs/ble-protocol.md`) and are stored in NVS, so they never change.
`Language` numbers the tables compiled into the image, English first; a
language maps to its table through the generated `kLanguageCodes`. The active
id and table are one atomic value, so a screen never reads one without the
other. The font generator declares `i18n::kFontLetterSet` in
`lib/i18n/font_letter_set.generated.hpp`; without that file the image has the
ASCII set. `tools/tests/test_i18n_language.py` runs the API against the real
table and against a simulated three-language table set.

## The file

- `languages`: the languages built into the firmware, English first.
- `boards`: the three panels a box can be measured on (`round466` for the
  1.75 and its GNSS variant, `rect410x502` for the 2.06, `epaper480x800`).
- `labels`: where text is drawn. Each label has, per board, one box or a list
  of boxes: the smallest Montserrat `font` it draws in (and `preferredFont`
  when the code tries a larger one first), `x`, `y`, `width`, `lines`,
  `align`, `centerX` for centred text, and `confidence`/`assumption`/`source`
  saying how the box was derived from the code. A board the label is never
  drawn on is left out.
- `strings`: one entry per text.
  - `name`: stable UpperCamelCase; becomes `i18n::Text::Name`. Never reuse
    a name for different text.
  - `en`: the English text, exactly as drawn.
  - `note`: for translators: where it appears and what each placeholder is.
  - `format`: `"c"` for a format the firmware fills with `snprintf`, `"lvgl"`
    for one passed to `lv_label_set_text_fmt`. LVGL's printf has no floating
    point (`LV_USE_FLOAT 0`), so `lvgl` formats may not use `%f`/`%g`/`%e`.
  - `label` (the box it is drawn in), or `partOf` (the format it is drawn
    inside, such as the weekday names inside `ClockDate`).
  - `measure`: sample arguments for a format, so the measuring test can draw
    the longest realistic text. `@Name` stands for another entry's text in
    the same language; `{"format": "@Name", "args": [...]}` nests a format.
  - `englishOnly`: World Radio's developer-image strings (plan decision 8).
  - `knownOverflow`: board → reason, for English that already overflows its
    box (see below).
  - `translations`: language → text, for every language after English.

Units (km/h, bpm, rpm, W, kcal, m, km), AM/PM, UTC, GPS fix codes and `--`
are not strings: they stay literals in the code.

## Changing text

1. Edit `device-strings.json` (add or change the entry; give new text a box).
2. Run `python3 esp32/tools/generate_device_strings.py`. It validates the file
   and writes `esp32/lib/i18n/device_strings.generated.hpp` (the `Text` enum
   and one table per language) and `esp32/i18n/generated/glyphs.json` (the
   characters each font size needs). `--check` fails when either is stale.
3. Run the following commands from the repository root. Use the pinned
   LVGL 9.2.2 source and lv_font_conv 1.5.3. The generator takes Montserrat
   and the symbols from LVGL and the Chinese subset from its
   `tests/src/test_files/fonts/noto/NotoSansSC-Regular.ttf`.
   See the [font license](licenses/NotoSansSC-OFL.txt). Regenerate the
   numeric fonts too so decimal commas use the same sizes as periods.

```sh
tools/dev-env python3 esp32/tools/generate_montserrat_fonts.py --lvgl-dir /path/to/lvgl
tools/dev-env python3 tools/generate_ride_stats_preview.py --lvgl-source /path/to/lvgl
```

4. Size text buffers in UTF-8 bytes. The tests check the app catalog,
   product glossary and supported glyphs for each size. Use 16 px or larger
   for Chinese. Names use the advertised Latin repertoire.
5. Review and regenerate the screen baseline as described below.

## Street names on offline maps

When a connected Bicino reports its languages, new map jobs put the
Bicino’s selected language first, including the English fallback if needed.
The phone keeps a matching regional spelling such as fr-CA. For Chinese it
requests zh-Hans or zh-Hant explicitly so the extractor can find that script
before falling back to a generic Chinese name. Other iPhone preferences fill
the remaining places in order, up to three languages. Without a language
record, the phone uses its own list. English remains the international fallback.

Each map stores the available spellings and glyphs when it is built. Changing
the Bicino language leaves existing maps intact. To change the street names
on the active map, use the map language update in Settings. Local, Preferred
and Local + Preferred choose among the installed spellings independently
on Map and Map + Navigation. Availability depends on the source map data.

## Song and artist names

Apple Media Service sends title, artist and album directly to the firmware.
Keep supported Latin letters intact. For Greek, Cyrillic, Arabic and Han
characters the Music screen uses a compact table of Latin spellings. Chinese
uses one Mandarin reading per character. This cannot infer personal names,
Japanese readings, contextual pronunciation or unwritten Arabic vowels.
Unmapped characters are skipped and an entirely unsupported title gets the
localized Now Playing label. Fixed Chinese labels never use this table.

The generated header has no runtime dependency on ICU. To reproduce it,
use ICU 79.1 and its [license](licenses/ICU-79.1.txt).

```sh
tools/dev-env python3 esp32/tools/generate_media_spellings.py --uconv /opt/homebrew/opt/icu4c@79/bin/uconv --check
```

## Instruction templates

The iPhone and Watch render turns from `instructionTemplates` in the same
file as the device strings. Both send the action and street as separate fields
when there is a street. The firmware can still display a single field.

A fork that keeps the rider on the current road uses `StayOnStreet` for the
phone and Watch (“Keep left to stay on Main Street”). The bike uses
`StayOnRoad` (“Keep left to stay on this road”) with the street on its own
line. A turn onto a different road still uses the corresponding `Onto`
form. The saved English sentence preserves this distinction in a V1 route
without adding a new archive field.

- `languages`: `en` first, then the app's six other languages.
- `templates`: one entry per sentence form, with `name`, `en`, `note` and
  `translations` like a string. Placeholders are named, not printf:
  `{street}`, `{exit}`, `{place}`, `{heading}`, `{toward}`, `{distance}`,
  `{instruction}`, `{first}`, `{second}`, `{number}`. Each appears at most
  once and may move within the sentence. Every turn has a form without a
  street (`TurnLeft`) and one with it (`TurnLeftOnto`). Street and place names
  are inserted as the route gives them; in Chinese the app sets a Latin name
  off with a space ("右转进入 Zhongshan Lu").
- `exitOrdinals`: the ten roundabout exit words per language ("second",
  "zweite", "2").
- `compassHeadings`: the eight compass words per language, north first and
  clockwise, for a start or a walk that sets off in a direction ("Head
  north on Main Street").

The generator also writes
`ios-app/BikeComputer/RideShared/InstructionTemplates.generated.swift`, shared
by the iPhone and Watch targets: `NavigationInstructionLanguageV1`,
`NavigationInstructionTemplateV1` and `NavigationInstructionTemplatesV1.text`.
`NavigationInstructionWriterV1` (in `NavigationInstructionWriter.swift`) turns
a step's data (`NavigationTurnV1`: kind, street, exit, place, heading, a
sign's destination, a crossing and walk lengths) into a sentence. The iPhone
and Watch show and speak the app's language. Their shared packet encoder
renders the structured turn in the language reported by the device. Names
use the advertised Latin letter set. The template wording uses the firmware
fonts directly, including the Chinese glyphs generated for the turn labels.
The action has priority over the separate street when a write is short.
The app stores its override per paired Bicino and removes it on forget or
deregistration. The default follows the app, falling back to English when
the connected image lacks that language.

### How a route stores its steps

When MapKit supplies no steps, both adapters pass the route name as a
fallback. Even a name like "Turn left" is a road in that case. A single
provider step keeps its maneuver in the language MapKit used. In "At Left
Bank Road, turn right onto Main Street", the junction names the location
and the command supplies the direction.

Walk notices below 10 m use the nearest whole metre or foot, with a minimum
of one displayed unit. A 4 m walk is saved as 4 m and shown as 13 ft in US
units. Older "0 m" and "0 ft" notices lost their precise length and read as
one of the original units. An invalid distance leaves the saved sentence
intact. These rules leave the original archive bytes unchanged.

A route step stores no data beside its English sentence: the step format, the
route archive and its content hash are unchanged, so every app version, the
Watch, the route library and the server's archive check read routes the new
app writes, and the new app reads theirs. The sentence is written from the
English templates (`storedSentence`), with walks always in metres so it does
not depend on the phone that saved it, and `NavigationTurnReaderV1` reads
every field back from it exactly. When a name would make the plain sentence
read otherwise (a name ending in a period such as "Hauptstr.", one containing
" toward ", a stop the rider named "Dropped Pin" or "Destination"), the step's
names are stored in quotation marks, a quotation mark inside a name doubled:
`Turn left onto "Hauptstr."`. Ordinary names store the plain sentence; an
earlier app version shows a quoted one as it is. A sentence an earlier app
version or the route service wrote (ending with a period) or Apple Maps'
English is read as well as it can be, and Apple Maps' wording in another
language, saved by an earlier app version, is read by `MapKitStepLanguageV1`.
A saved sentence no reader understands, or one with a name the reader cannot
place, is kept as it is (`NavigationTurnV1.verbatim`): the iPhone, the Watch,
spoken directions and the Bicino show and say it as saved.

The saved-route tests run `ios-app/scripts/check-route-archive-compatibility.py`
against this tree and the commit in `protocol/fixtures/route-archive-v1/SOURCE`.
Each reader must accept both versions of the GPX and saved-route archives.
A shallow checkout fetches that exact commit when needed. Refreshing fixtures
only writes `new-*.json` after both readers pass and the original writer
reproduces the archived bytes. The archive schema is unchanged. The device
language protocol still requires the firmware rollout before the companion.

When navigation starts on an older Bicino, the iPhone waits for a
capability reply before displaying **Check for Firmware Update**. Tapping
it opens the regular update and storage migration controls for that
Bicino. The rider confirms installation separately. Dismissing the
warning keeps navigation on the phone. If another device connects,
the original shortcut cannot install an update on the new device.

## Tests

| Test | Where | Checks |
| --- | --- | --- |
| `test_device_strings.py` | fast suite (`esp32-host-gui-layout-host-tests`) | the file validates; generated files are fresh; every language has every string; placeholders match English in kind and order; every character is in the font that draws it at each size. Except for the five shortened labels, the English equals the literals the code drew before the table (`fixtures/device-strings-english-2fa04a5f.json`); every entry is used and every `Text::` name exists; no string literal with words reaches an LVGL text setter or a screen's own text wrapper; every instruction template exists in every language with English's named placeholders, each turn has a form with and without a street, the exit and compass words are complete, broken templates are rejected and the Swift table is fresh |
| `NavigationInstructionWriterTests.swift` | Swift navigation tests (`navigation-5`) | every kind in every language; stored sentences read back to exactly the same data, also for names holding the templates' words and punctuation; earlier Apple Maps steps in every language become data or stay as saved, on the phone, the Watch and the Bicino; walks stored in metres and shown in the rider's units; Apple Maps and route-service English keep their meaning; placeholder stops are localized; the phone shows whole sentences; the Bicino's and the Watch's packets keep the maneuver, exit and walk within the write length; archives of `main` and this code read with each other's rules |
| `test_lvgl_format_strings.py` | fast suite | a `tr(Text::X)` passed to an LVGL formatter is an `lvgl` entry, and no language of it has a float conversion |
| `measure_device_strings.py` | full level, `device-strings-measure` | every string, language and board in its box, measured with `lv_text_get_size`, the firmware's Montserrat fonts and the production `lv_conf.h`; on the 1.75 the text must also stay inside the circle |
| `test_ride_zone_rendering.cpp` | full level, `epaper-workout-lvgl` | on both AMOLED layouts, the visible zone text matches the active number in every slot, language and heart rate or power configuration with three to nine zones. The real tabular font must fit the label with its insets. |
| `render_device_screens.py` | full level, `device-screens-render` | every screen in the list below rendered on all three panels from the firmware's own screen files, fonts and production `lv_conf.h`; each frame's pixel hash must equal `esp32/i18n/renders/baseline.json`, and every frame is checked for lit pixels outside the 1.75 circle, overflowing text, overlapping text and labels clipped entirely out of view |

The measuring check and workout tests use the pinned LVGL checkout.
The Chinese zone label needs an 18 px line for its 16 px font. The tabular
digit brings the longest label to 43 px. A missing label can still match a
pixel baseline, so the workout test also reads back the text after layout.

```sh
EPAPER_LVGL_SOURCE=/path/to/lvgl-7f07a129 tools/dev-env tools/dev-check --check device-strings-measure --check epaper-workout-lvgl
python3 esp32/tools/measure_device_strings.py --lvgl-source /path/to/lvgl --report /tmp/widths.json
```

The layout check has no outstanding exceptions. The round GPS status and
destination prompt and three rectangular Nearby categories use shorter
English text. The round World Radio button is centred.

## Screen renders

`esp32/tools/render_device_screens.py` builds the firmware's screen files
against the pinned LVGL 9.2.2 for each panel (`round466` for the 1.75 and its
GNSS variant, `rect410x502` for the 2.06, `epaper480x800`) and renders each
screen in a list of states. The screen code is the production file; what it
calls in the rest of the firmware (BLE, ride detection, GPS, battery, the
e-paper driver) is answered by host stand-ins in
`esp32/tools/device_screen_render/` that report the state a scene sets. No
production file is changed for the harness.

```sh
EPAPER_LVGL_SOURCE=/path/to/lvgl-7f07a129 tools/dev-env tools/dev-check --check device-screens-render
tools/dev-env python esp32/tools/render_device_screens.py --lvgl-source /path/to/lvgl --sheets /tmp/renders
```

`--sheets DIR` writes every frame as a PNG and one contact sheet per supported language and panel
(needs Pillow); sheets are not committed. `--update` rewrites the baseline
after an intended change, and refuses while a check fails.

The original English baseline (`esp32/i18n/renders/baseline-en.json`) was captured from
the English-only build. The active baseline is `esp32/i18n/renders/baseline.json`.
It contains hashes for every supported panel and language. Each render runs in
a separate process per panel and language. Ride Stats, the map notices and the
friends' orientation label switch languages after creation in English.
The harness rejects missing glyphs in the actual font chosen for each label.
A self-test runs for every supported panel and language. It must detect
one label off the panel
and one outside its parent while ignoring an intentionally hidden label.

| Screen | States |
| --- | --- |
| Speed gauge, Power and Cadence gauge | no data, live, no sensor, stale |
| Clock | 24 h, 12 h, UTC without a position, no time |
| Music | no phone, needs pairing, pairing, connecting, unavailable, no touch, ready, playing, paused |
| Navigation | continue, turn onto a street, long street name, roundabout exit, U-turn, arrive, long sign and full 120-byte street |
| Destination list | none saved, three, eight with long names, starting, three failures, list changed |
| Map availability | outside map coverage, missing microSD card, with a line behind the message |
| Map + Navigation overlay | turn panel sizes 1 to 6 with and without the street, each instruction at the default size (map drawn black) |
| Pairing and waiting | welcome, pairing code, pairing confirmed, waiting for iPhone, connecting, getting location, low battery charging |
| Ride Stats | idle (start workout, start on Apple Watch, unavailable, GPS stale, phone totals, navigating), each ride-detection step and error, workout starting, live, no heart rate, stale, paused, ending, ended, failed, and four phone-configured layouts |
| Route Elevation (AMOLED) | no phone, app update needed, no route, loading, each unavailable reason, a profile before the start and while riding, with each quality footer |
| Map operations | activation start, midpoint, completion and deferred shutdown after a language switch |
| Nearby (POI-enabled AMOLED) | category picker, live search, partial coverage, group chooser, cached results, GPS loss, recovery, and empty results with partial or complete coverage |
| Battery Status | both known, both charging, phone unknown, device unknown |
| Friends | badges and a cluster at two sizes, no-map orientation (course up, north up) |
| E-paper status line and key menu (e-paper) | each status line state, the screen and map menus, screen controls |

E-paper frames get the firmware's own `epaper_ui` pass (status line, then
black on white) before each capture. The current baseline contains 2,467
frames. Each AMOLED renders 133 states in seven languages and e-paper
renders 121 states in five languages.

The AMOLED harness enables the development-only Nearby UI. Its map worker
returns two places in one group. The test switches languages while the
search is running and again while the chooser is open. The same results
must remain available without another request. Live POI index and viewport
checks still run separately on a map card.

Map activation shows the start, midpoint and end of the progress bar. The
round screen keeps the entire bar inside the circle. Deferred shutdown
uses a preallocated system-layer panel. The UI takes a fresh language
snapshot before teardown, even when the device has stayed on another
screen since the language changed. The fallback only reveals the panel.
The render test starts the panel in another language and checks the
switched text, including the 16 px Chinese font.

A missing map or microSD card shows a notice above the route. Its opaque
background keeps the line from crossing the text. The notice stays fixed on
the screen during a pan. The UI task refreshes it on a language change even
when the rider is stationary. This needs no new map tiles or GPS fix.

The long navigation case goes beyond the available height on both AMOLED
panels. The screen uses LVGL’s line breaks to keep only complete lines above
the distance. Limiting label height alone leaves the tops of extra letters
visible in LVGL’s drawing margin. The full message remains available to the
map overlay and a later instruction is measured against the original input.

### Screens the render check does not draw

Also listed in the baseline (`notRendered`).

| Screen | Why not | Covered by |
| --- | --- | --- |
| The map tiles, actual route line, rider arrow, POI and street labels | the tile renderer reads the SD card and draws these into canvases. The host uses a test line for map notices and a black background for guidance and friends. | esp32sim with a preloaded microSD image and the per-board map check |
| Main screen composition: tile order, swipes, indicator, transitions, the notification bar (`notifyBar.cpp`) | `mainScr.cpp` needs the whole runtime; the scenes call the same screen builders on a full-panel tile instead | esp32sim boot and navigation runs; the board check |
| World Radio | developer image only, English only | esp32sim; the developer-image board check |
| Boot, firmware update, map transfer and power-off panels outside map activation and deferred shutdown | drawn from `src/main.cpp` and the update/transfer owners | esp32sim boot runs; the per-board update and transfer checks |
| E-paper 1-bit image | frames are LVGL's output after the black-on-white pass; the driver's 1-bit threshold and partial refresh are not applied | the e-paper board check |
| 1.75 GNSS variant | same panel and screen code as the 1.75 | the `round466` frames |

### Known violations

The renderer applies each documented exception in
`esp32/i18n/renders/known-violations.json` to every supported language.
Both a new violation and a stale exception fail the check.

| Where | What |
| --- | --- |
| Map + Navigation U-turn, 1.75 | five dim edge pixels of the arrow outside the circle |
| Destination list with eight long names, 1.75 and 2.06 | the bottom row is partly visible and extends past the circle on the 1.75. Scroll to see the remaining rows, four on the 1.75 and three on the 2.06 |
| Friends cluster, 1.75 and 2.06 (6 states) | the "+1" count sits on the badge's corner over the initials' box, by design |

Not verified: whether Linux GCC (CI) produces the same pixel hashes as the
Mac's clang. Nothing in the rendered code paths depends on floating point
beyond whole-pixel placement, but the first CI run is the proof.

## Decisions made when the table was built

- Removed as dead: `sourceFreshnessLabel` and its seven labels (never drawn).
- The ride header status no longer has the unreachable `LEGACY RIDE` and
  `LIVE` words: `statusLabel` returns an empty string whenever
  `shouldShowStatus` is false, which is when those were returned.
- The zone strip's value placeholder `ZONE` and the automation card's default
  title `Ride Detection` were always replaced before being drawn; they are
  now empty. The zone label `ZONE n` / `Zn` is a format (`RideZoneStripLabel`,
  `RideZoneStripLabelShort`).
- A navigation instruction arrives as an action and a street (plan step 2,
  `docs/ble-protocol.md`, "Navigation instruction"); the device draws the
  street on its own line and inserts no word, so `NavigationInstructionOnto`
  is gone and the firmware no longer looks for " onto ".
- The absent-category sentence on Nearby is one format,
  `NearbyAbsentCategories`, filled with the translated names joined by
  `NearbyAbsentListSeparator`.
- The destination-status messages the firmware stores for the screen
  (`ble_navigation.cpp`) are stored as their `Text` key and looked up when
  drawn, so they follow a language change; the phone's DNST sentence is
  ignored. World Radio's runtime status messages are protocol data and not
  drawn.
- The destination list moved from `mainScr.cpp` to `destinationPicker.cpp`
  and Nearby to `nearbyScr.cpp`, without behaviour change.
- `ride_metric_typography::supportsText()` now checks whole UTF-8 code points
  (it used to ask the font for each byte).
