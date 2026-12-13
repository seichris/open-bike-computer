# Device strings

Every text the Bicino draws itself lives in one file,
[`esp32/i18n/device-strings.json`](../esp32/i18n/device-strings.json). Screen
and presenter code looks text up by name:

```cpp
#include "../../i18n/i18n.hpp"   // relative, for the PlatformIO LDF
lv_label_set_text(label, i18n::tr(i18n::Text::NearbyShowButton));
```

This is step 1 of the [localization plan](firmware-localization-plan.md):
English only, and nothing a rider sees changes. Step 2 adds the language
setting behind `i18n::activeLanguage()`; call sites stay as they are.

## The file

- `languages`: the languages built into the firmware, English first. Today
  `["en"]`.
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
3. Use `i18n::tr(i18n::Text::Name)` in the code. A buffer that receives
   translated text is sized for about 1.67 times the English.
4. Run the tests below.

## Instruction templates

Turn instructions are not drawn from `strings`: the app writes them and sends
the sentence. Their wording lives in the same file, in the separate
`instructionTemplates` section (localization plan, step 2), so one table
serves the Bicino, the iPhone and the Watch.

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
and Watch show and speak the app's language, the whole sentence; the Bicino
gets English from the same templates until the firmware reports a language of
its own, fitted to the packet (the street and place give way before the
maneuver, the exit and a walk notice). These texts are not in `glyphs.json`
yet: that comes with the device language setting.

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
reproduces the archived bytes. The archive schema is unchanged. This change
keeps the existing single-field Bluetooth format.

## Tests

| Test | Where | Checks |
| --- | --- | --- |
| `test_device_strings.py` | fast suite (`esp32-host-gui-layout-host-tests`) | the file validates; generated files are fresh; every language has every string; placeholders match English in kind and order; every character is in the font that draws it (`BASE_RANGE` today); the English equals the literals the code drew before the table (`fixtures/device-strings-english-2fa04a5f.json`); every entry is used and every `Text::` name exists; no string literal with a word (two or more letters) anywhere in display code: all of `lib/gui/src`, `social_riders_view.cpp`, `mapNearbyLayout.hpp`, and the display functions and `setDestinationPickerStatus` calls in `maps.cpp`, `main.cpp` and `ble_navigation.cpp`. Log and assert arguments, comments and include paths are skipped; units, GPS fix codes and a few never-drawn literals are allowlisted with a reason; every instruction template exists in every language with English's named placeholders, each turn has a form with and without a street, the exit and compass words are complete, broken templates are rejected and the Swift table is fresh |
| `NavigationInstructionWriterTests.swift` | Swift navigation tests (`navigation-5`) | every kind in every language; stored sentences read back to exactly the same data, also for names holding the templates' words and punctuation; earlier Apple Maps steps in every language become data or stay as saved, on the phone, the Watch and the Bicino; walks stored in metres and shown in the rider's units; Apple Maps and route-service English keep their meaning; placeholder stops are localized; the phone shows whole sentences; the Bicino's and the Watch's packets keep the maneuver, exit and walk within the write length; archives of `main` and this code read with each other's rules |
| `test_lvgl_format_strings.py` | fast suite | a `tr(Text::X)` passed to an LVGL formatter is an `lvgl` entry, and no language of it has a float conversion |
| `measure_device_strings.py` | full level, `device-strings-measure` | every string, language and board in its box, measured with `lv_text_get_size`, the firmware's Montserrat fonts and the production `lv_conf.h`; on the 1.75 the text must also stay inside the circle |
| `render_device_screens.py` | full level, `device-screens-render` | every screen in the list below rendered on all three panels from the firmware's own screen files, fonts and production `lv_conf.h`; each frame's pixel hash must equal `esp32/i18n/renders/baseline-en.json`, and four checks run on every frame: no lit pixel outside the 1.75 circle, no label whose text is larger than its box, no two labels whose drawn text overlaps, no shown label clipped entirely out of view by its parents or the panel. A self-check frame with labels pushed out of view must be flagged on every run |

The measuring check needs the pinned LVGL checkout, as the e-paper replay
does:

```sh
EPAPER_LVGL_SOURCE=/path/to/lvgl-7f07a129 tools/dev-env tools/dev-check --check device-strings-measure
python3 esp32/tools/measure_device_strings.py --lvgl-source /path/to/lvgl --report /tmp/widths.json
```

It fails on any overflow that is not recorded, and on a recorded overflow
that no longer happens. The English overflows recorded when the table was
built (all pre-existing, none changed by the move):

| String | Board | What happens |
| --- | --- | --- |
| `RideStatusGpsStale` | 1.75 | 164 px in the 132 px status band; clipped |
| `NavigationNoSavedDestinations` | 1.75 | the 308 px line reaches 2 px past the circle at its top row |
| `NearbyCategoryRestaurants`, `NearbyCategoryToilets`, `NearbyCategoryGasStations` | 2.06 | the tile label is 106 px wide, so these wrap to one line more than the tile was laid out for |
| `WorldRadioNext` | 1.75 | the button sits outside the circle (developer image) |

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

`--sheets DIR` writes every frame as a PNG and one contact sheet per panel
(needs Pillow); sheets are not committed. `--update` rewrites the baseline
after an intended change, and refuses while a check fails.

The baseline (`esp32/i18n/renders/baseline-en.json`) was captured from
today's English with today's fonts, before step 2 changes a font or a
layout, so every later step shows exactly which frames it changes. It holds
the SHA-256 of each frame's pixels (screen, state, panel, language), the
violations each frame has, and the list of screens not rendered.

| Screen | States |
| --- | --- |
| Speed gauge, Power and Cadence gauge | no data, live, no sensor, stale |
| Clock | 24 h, 12 h, UTC without a position, no time |
| Music | no phone, needs pairing, pairing, connecting, unavailable, no touch, ready, playing, paused |
| Navigation | continue, turn onto a street, long street name, roundabout exit, U-turn, arrive |
| Destination list | none saved, three, eight with long names, starting, three failures, list changed |
| Map + Navigation overlay | turn panel sizes 1 to 6 with and without the street, each instruction at the default size (map drawn black) |
| Pairing and waiting | welcome, pairing code, pairing confirmed, waiting for iPhone, connecting, getting location, low battery charging |
| Ride Stats | idle (start workout, start on Apple Watch, unavailable, GPS stale, phone totals, navigating), each ride-detection step and error, workout starting, live, no heart rate, stale, paused, ending, ended, failed, and four phone-configured layouts |
| Route Elevation (AMOLED) | no phone, app update needed, no route, loading, each unavailable reason, a profile before the start and while riding, with each quality footer |
| Battery Status | both known, both charging, phone unknown, device unknown |
| Friends | badges and a cluster at two sizes, no-map orientation (course up, north up) |
| E-paper status line and key menu (e-paper) | each status line state, the screen and map menus, screen controls |

E-paper frames get the firmware's own `epaper_ui` pass (status line, then
black on white) before each capture. 348 frames: 117 on each AMOLED panel,
114 on the e-paper.

### Screens the render check does not draw

Also listed in the baseline (`notRendered`).

| Screen | Why not | Covered by |
| --- | --- | --- |
| The map: tiles, route line, rider arrow, POI and street labels, and its messages ("No map data", `Maps::showNoMap`) | drawn by `lib/maps` from the SD card into canvases, not by LVGL widgets; the overlays above it are rendered over a black map | esp32sim with a preloaded microSD image; the per-board map check |
| Main screen composition: tile order, swipes, indicator, transitions, the notification bar (`notifyBar.cpp`) | `mainScr.cpp` needs the whole runtime; the scenes call the same screen builders on a full-panel tile instead | esp32sim boot and navigation runs; the board check |
| Nearby | only in `MAP_POIS_RUNTIME_ENABLED` images (remote-debug and POI qualification), drawn from the map's POI index | esp32sim with a map card; POI lifecycle qualification |
| World Radio | developer image only, English only | esp32sim; the developer-image board check |
| Boot, firmware update, map transfer and power-off panels | drawn from `src/main.cpp` and the update/transfer owners | esp32sim boot runs; the per-board update and transfer checks |
| E-paper 1-bit image | frames are LVGL's output after the black-on-white pass; the driver's 1-bit threshold and partial refresh are not applied | the e-paper board check |
| 1.75 GNSS variant | same panel and screen code as the 1.75 | the `round466` frames |

### Known violations

Recorded with a reason in `esp32/i18n/renders/known-violations.json` (37
entries); a new violation fails, and so does a recorded one that no longer
happens. All are in today's English and none comes from the string table:

| Where | What |
| --- | --- |
| Ride Stats ride-detection panel, 1.75 (12 states) | the panel is a rectangle (page width - 28 by 190 px); its corners and border reach past the circle |
| Ride Stats idle, GPS stale, 1.75 | `RideStatusGpsStale` clipped in its 132 px band (as measured above) |
| Route Elevation with a profile, 1.75 (4 states) | "214 m" in Montserrat 48 is 142 px in a 140 px CLIP box; longer values clip visibly |
| Map + Navigation U-turn, 1.75 | five dim edge pixels of the arrow outside the circle |
| Destination list with eight long names, 1.75 and 2.06 | the row at the bottom of the scrolling list is cut by the list, and the rows below it are scrolled out of view (reported as hidden); on the 1.75 the list also reaches past the circle |
| Waiting for iPhone, all panels | the Wi-Fi symbol's box ends 1 px past its 112 px icon box (no ink lost) |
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
- "onto" in a navigation instruction is drawn from `NavigationInstructionOnto`;
  the phone's English " onto " is still what the firmware splits on (plan
  section 4).
- The absent-category sentence on Nearby is one format,
  `NearbyAbsentCategories`, filled with the translated names joined by
  `NearbyAbsentListSeparator`.
- The destination-status messages the firmware stores for the phone and the
  screen (`ble_navigation.cpp`) are looked up when stored; World Radio's
  runtime status messages are protocol data and not drawn.
- The destination list moved from `mainScr.cpp` to `destinationPicker.cpp`
  and Nearby to `nearbyScr.cpp`, without behaviour change.
- `ride_metric_typography::supportsText()` now checks whole UTF-8 code points
  (it used to ask the font for each byte).
