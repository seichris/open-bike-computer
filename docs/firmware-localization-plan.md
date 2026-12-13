# Plan: the Bicino's own text in the rider's language

## Implementation status, 2026-12-12

The firmware and companion changes ship separately. The string table and the
route service's street and exit fields are already on main. This companion
branch includes the firmware and the iPhone and Watch changes. Hold the
companion release until the new firmware reaches all supported boards.

- AMOLED offers English, German, Spanish, French, Italian and both forms
  of Chinese. E-paper advertises only the five Latin languages.
- The iPhone stores “Same as app” or an override per paired device. The
  Watch uses the device record. Both send localized turns with a separate
  street. Route V1 archives retain the English sentence and original schema.
  See [device strings](device-strings.md) and the
  [BLE contract](ble-protocol.md#device-language).
- The active host baseline covers 2,467 frames. The original 348 English
  frames remain available for comparison.

**Release evidence** — for each candidate, record each target’s binary size
and slot headroom, seven fresh pairing and ride scenarios in the esp32sim
fork, and the physical display, frame-time and speech checks in section 8.
The simulator’s `tools/bicino_scenario.py --language CODE` sends setting 42,
checks CAP2 again after reconnect and exercises short, legacy and long
turns at MTU 185. The long turn uses both 120-byte fields and a protected
269-byte write with response. The simulator checks both decoded fields
against the original input. Add `--language-lifecycle` to capture the
waiting screen before a phone reconnects after a restart, check fallback
to English and verify that a second simulated owner starts in English.
These runs cover the simulated link only.

## Original estimates and decisions

The following plan describes the starting point on main at `1665c08a`.
Its sizes, glyph estimates and descriptions of the old protocol are historical.
Use the files linked above for current behavior.

- The device shows **204 translatable strings**. 137 of them are in today's
  production AMOLED images; the rest are in the e-paper image, in screens not
  yet in production (Music, Nearby) and in a diagnostics-only screen (World
  Radio).
- The fonts hold **ASCII, the degree sign and the bullet**, 97 text glyphs at
  ten sizes, 126,812 bytes in the image. An accented letter cannot be drawn
  today, in any language.
- There is room. The largest production image is 2.71 MB against a 4 MiB slot
  limit of 4,128,768 bytes: **1.41 MB free**. Every board will be on this
  layout, so the old 3 MiB slot is no constraint.
- **Spanish, French, German and Italian are cheap**: 226 KB for the Central
  European letters, which also cover Polish, Czech, Turkish and Romanian
  names (measured), and about 20 KB of text (estimate), all inside the
  firmware image.
- **Chinese costs about 250 KB** for both variants (estimate): the device's
  own strings need about 325 characters per variant. Street and place names
  stay in Latin letters in Chinese ("右转进入 Zhongshan Lu"), as Chris chose, so
  no open character set is needed.
- My recommendation: keep **all fixed text and its glyphs inside the
  firmware**, for all six languages, so the device never depends on a
  download to show its own screens. Let the **phone write every turn
  instruction**, English included, in the device's language from one set of
  templates. Do not render text on the phone.
- Four steps. Each builds part of the final design, with no stopgap to
  remove later, and ships on its own. Step 1 changes nothing a rider sees.
  Step 2 changes what an English rider reads in four ways: names keep their
  marks ("Straße", "Champs-Élysées", "Łódź"), turn instructions come from the
  app's templates instead of the route service's and Apple Maps' sentences,
  device status texts are chosen by state, and a Bicino on older firmware is
  asked to update before it navigates. Its checks cover all four.

## Decisions for Chris

Each decision has my recommendation first. Detail follows in the numbered
sections.

| # | Decision | Recommendation | Alternative |
| --- | --- | --- | --- |
| 1 | Which languages, in what order | German, French, Spanish and Italian together first. Traditional and Simplified Chinese together afterwards. | Chinese first, or one European language as a pilot. The four European languages share one glyph set, so splitting them saves nothing. |
| 2 | Where text and fonts live | Fixed text and its glyphs in the firmware image. No downloaded text, no glyph file on the SD card. | Language packs on FFat or SD for everything; or text drawn on the phone. Both rejected in section 2. |
| 3 | How many Latin letters | Western and Central European letters (211 glyphs, +225,618 bytes, measured), so names such as "Łódź", "Şişli" and "Dvořák" are drawn as written. | Western European only (71 glyphs, +83,632 bytes, measured): covers the four languages but spells Central European names without their marks. |
| 4 | How the language is chosen | The device follows the app's language. The app has one extra choice, "Bicino language", defaulting to "Same as app". The device remembers it. | A setting on the device (it has no settings screen, and the e-paper board has three keys), or no override at all. |
| 5 | First pairing | English on the Welcome and code screens the first time. | Send the language in the first pairing message so the code screen is already in the rider's language. That changes the ownership handshake, a high-risk area. |
| 6 | Turn instructions and speech | The app writes every instruction, English included, from its own templates in the device's language. The route service adds the street and the exit number to each maneuver. Spoken directions follow the app's language. | Pass through the route service's and Apple Maps' own text. Simpler for European languages, but it cannot give Chinese a closed character set, and English would keep a second code path. |
| 7 | Numbers and dates | Each language's own formats from the first translated release: weekday and month names, date order, and the decimal comma ("12,5 km") for German, French, Spanish and Italian. | Keep the decimal point everywhere. Saves touching every number formatter and adding a comma to the three digit fonts. |
| 8 | Experimental and unreleased screens | Translate Music and Nearby with the rest (they are headed for production). E-paper gets the European languages, no Chinese yet. World Radio stays English. | Translate only what is in production today (137 strings). |

**Settled by Chris on 2026-12-12:**

- No backward compatibility. Every board moves to the 4 MiB layout, so the
  old 3 MiB slot sets no limit, and the app keeps no path for older firmware.
- The best long-term design, not a minimal first version.
- Chinese text with street and place names in Latin letters
  ("右转进入 Zhongshan Lu") is what is wanted.
- The inherited IceNav screens go: deleted in [PR 1101](https://github.com/seichris/open-bike-computer/pull/1101), together with the
  GPX library and the device's own "Mark diagnostic issue" control.

## Survey

### Text compiled into the firmware

Counted from the string literals in the screen sources, then checked against
the four production images and one developer image from CI run 48738751581
(PR 1078, the last firmware change on `main`). A string is counted once; units
and abbreviations that stay as they are (`km/h`, `bpm`, `rpm`, `W`, `kcal`,
`m`, `km`, `AM`, `PM`, `UTC`, GPS fix codes) are not counted.

| Group | Strings | English characters | Where | In which images |
| --- | --- | --- | --- | --- |
| Pairing and waiting | 13 | 346 | `lib/gui/src/preConnectionPresentation.hpp`, `waitingScr.cpp` | All. One of the 13 is the e-paper wording of the code screen ("click the center key"). |
| Ride Stats | 61 | 967 | `rideTelemetryScr.cpp`, `rideTelemetryPresenter.hpp`, `ride_stats_widget.hpp` | All. 25 tile titles, 10 status words, 4 buttons, 21 ride-detection lines, 1 unit phrase. |
| Speed, Power and Cadence gauges | 4 | 27 | `rideGaugeScr.cpp` | All |
| Clock | 20 | 73 | `clockFacePresenter.hpp` | All. 7 weekdays, 12 months, "Waiting for time". |
| Elevation | 22 | 407 | `elevationPresentation.hpp`, `elevationScr.cpp` | 1.75, 2.06, GNSS. Not e-paper. |
| Navigation and destination list | 10 | 230 | `mainScr.cpp`, `navScr.cpp`, `lib/ble_navigation/ble_navigation.cpp` | All. Includes the word "onto" (see below). |
| Map messages | 8 | 212 | `lib/maps/src/maps.cpp`, `src/main.cpp`, `lib/social_riders/social_riders_view.cpp` | All. "No map for this area", "No microSD card", map upload progress, shutdown notice, friends orientation. |
| **In production AMOLED images** | **137** | **2,262** | | 12 pairing strings, not 13 |
| E-paper keys and status line | 16 | 394 | `epaper_ui.cpp` | E-paper only |
| Music | 13 | 206 | `musicPresenter.hpp`, `musicScr.cpp` | Developer images only (PR 1079 is on hold) |
| Nearby | 32 | 688 | `mainScr.cpp` | POI profiles only, not production |
| World Radio | 5 | 67 | `worldRadioScr.cpp`, `lib/world_radio/world_radio_runtime.cpp` | Diagnostics builds only |
| **Total** | **204** | **3,617** | | |

Notes on the survey:

- **By board.** The 1.75 and 2.06 share every string; their difference is
  layout (466 px round against 410 x 502). The GNSS variant is a 1.75 with the
  same strings. E-paper shares the Ride Stats, gauge, Clock, navigation, map
  and pairing strings, has no Elevation screen, and adds its own 16.
- **Dead text.** Seven source labels ("PHONE GPS", "WATCH / LIVE", and so on),
  the "Course Up / North Up" toast, the satellite screen's "GLONASS" and the
  splash lines are in the sources but in no image. They are not counted.
- **Removed screens.** The inherited IceNav settings, GPX and
  satellite-search screens held 27 more strings (415 characters). They were
  built into every image, reachable only through an undrawn touch target in
  the bottom-right corner, and are deleted in [PR 1101](https://github.com/seichris/open-bike-computer/pull/1101).
- **The app already has some of these words.** About 35 of the 204 strings
  are also keys in the app's `Localizable.xcstrings`, ignoring case and line
  breaks ("Heart rate", "Distance", "Calories"), so their translations exist.
  The other 169 need new ones.
- **English is parsed in two places.** `navScr.cpp` and
  `mapGuidanceLayout.hpp` look for the text `" onto "` in the instruction to
  split the action from the street. A translated instruction has no "onto".
- **Text is set on a widget in 163 places** in 25 files outside LVGL (labels,
  text areas, dropdowns, lists, checkboxes and table cells); `mainScr.cpp`
  alone has 37.

### Text sent to the device

| Text | From | Limit | Today |
| --- | --- | --- | --- |
| Turn instruction | iPhone or Watch, navigation characteristic `2A6E`, as `Icon\|Distance\|Instruction` | 63 bytes | English. Apple Maps steps in another language are rewritten to English from 13 templates (`RideShared/MapKitStepLanguage.swift`); route-service text is asked for in `en_<region>` (`RouteInstructionLanguage.swift`). Spelled in ASCII by `DeviceText.drawable` before the cut. |
| Street line on Map + Navigation | Taken from the instruction on the device | same | The part after " onto " |
| Favorite names (up to three) | iPhone, destination catalog | 64 bytes each | Spelled in ASCII; an emoji-only name becomes "Favorite 2" |
| Destination status message | iPhone, `DNST` | 64 bytes | English, spelled in ASCII. The device also has seven status texts of its own. |
| Track title, artist, player | iOS itself (Apple Media Service), not our app | none of ours | Accents folded to the base letter on the device; other scripts cannot be drawn and show "Now playing" |
| Radio station and country code | iPhone | short | Diagnostics builds only |
| Friend initials | iPhone | up to 4 bytes | ASCII |
| Street names on the map itself | Inside each map file on the SD card | | **Already in the local script.** Each map carries its own signed glyph file (`docs/fma1-font-asset.md`): up to 8,192 glyphs at 18, 22 and 26 px, shaped on the server, with a "local / preferred / both" language setting (map settings 28 and 32). |

There are no notifications from the phone, and the device shows no
phone-written text other than the rows above. Screen names such as
"Ride Stats" travel in the screen configuration but are shown only on the
phone.

Three English dependencies sit in the app, not the firmware:
`ManeuverV1.infer` picks the turn arrow from English keywords in the
instruction; `SavedRouteDetour` recognises a stop by the prefix
`"Arrive at "`; and `SpokenDirectionsController` always picks an English
voice.

### Fonts in the image

From the linker maps of the same CI run. The ten Montserrat fonts are
compressed, 4 bits per pixel; the three digit fonts are not compressed.

| Font | Glyphs | Bytes in image |
| --- | --- | --- |
| Montserrat 8 / 10 / 12 | 97 text + 26 symbols each | 7,119 / 7,900 / 8,970 |
| Montserrat 14 / 16 / 18 | 97 text + 26 symbols each | 9,781 / 10,642 / 11,747 |
| Montserrat 24 | 97 text + 26 symbols | 14,750 |
| Montserrat 32 | 97 text + 3 symbols | 15,370 |
| Montserrat 38 | 97 text + 1 symbol | 17,844 |
| Montserrat 48 | 97 text + 1 symbol | 22,689 |
| **Ten Montserrat fonts** | | **126,812** |
| Ride value 56 / 64, ride speed 84 | 17 / 18 / 12 (digits, `-`, `.`, `:`, `k`, `m`, `Z`) | 8,502 / 12,075 / 13,825 |
| **All fonts** | | **161,214** (6.0% of the 1.75 production image) |

The 97 text glyphs are U+0020 to U+007E, the degree sign and the bullet
(`esp32/tools/generate_montserrat_fonts.py`). The symbols are FontAwesome
icons. Words are drawn at 12, 14, 16, 18, 24, 32, 38 and 48 px; 8 and 10 px
draw only the GPS fix label and the heart-rate zone digits. Each glyph
costs 16 bytes of table on top of its bitmap because `LV_FONT_FMT_TXT_LARGE`
is on. A missing glyph draws a box (`LV_USE_FONT_PLACEHOLDER 1`). [PR 1101](https://github.com/seichris/open-bike-computer/pull/1101) drops 13 of the 26 symbols, which only the
removed screens drew, from the seven sizes that had them; in the 1.75
developer build that is 7,284 bytes less font.

### Space

| Image (CI run 48738751581) | `firmware.bin` | Free in a 4 MiB slot (limit 4,128,768) |
| --- | --- | --- |
| `WAVESHARE_AMOLED_175_PRODUCTION` | 2,694,032 | 1,434,736 |
| `WAVESHARE_AMOLED_206_PRODUCTION` | 2,671,792 | 1,456,976 |
| `WAVESHARE_AMOLED_175_GNSS_PRODUCTION` | 2,714,176 | 1,414,592 |
| `WAVESHARE_EPAPER_397_PRODUCTION` | 2,633,680 | 1,495,088 |
| `WAVESHARE_AMOLED_175` (developer, 8 MiB slot) | 2,967,872 | not limited by this plan |

The limit includes the 64 KiB reserve from `esp32/partition_layouts.json`.
These sizes still contain the inherited screens. [PR 1101](https://github.com/seichris/open-bike-computer/pull/1101) removes them: in the
1.75 developer build the loaded sections fall by about 71 KB (2,990,853 to
2,919,705 bytes, measured against an earlier main build, so approximate).

- **LVGL pool:** 192 KiB in PSRAM, and a failed allocation restarts the device
  (`lib/lvgl/lv_conf.h`). Fonts compiled into the image are read from flash
  and use none of it. Label text is copied into the pool: a German label is
  about a quarter longer than the English one, a Chinese label about the same
  number of bytes. Drawing a compressed glyph allocates one or two line
  buffers as wide as the glyph, at most 96 bytes for a 48 px character. None
  of this is a concern. Nothing measures the pool at run time, so there is no
  number for how full it is today.
- **FFat:** 7 MiB (7,340,032 bytes). It holds diagnostics (1 MiB kept, 2 MiB
  free floor) and no maps. How full it is across real devices has never been
  measured.
- **SD card:** holds the maps. A device without a card shows "No microSD
  card" and has no map. Card sizes are in gigabytes, so megabytes of glyphs
  are small there.

### What the new glyphs cost (measured)

Generated with `lv_font_conv` 1.5.3, the tool and options that produce the
shipped fonts, and checked against the image: the same script reproduces
today's ten fonts to within 4 bytes each of their size in the linker map.

**Accented Latin letters, Montserrat Medium, added to today's fonts:**

| Size | Western European, 71 glyphs | Western + Central European, 211 glyphs |
| --- | --- | --- |
| 8 | +3,184 | +8,876 |
| 10 | +3,633 | +10,073 |
| 12 | +4,491 | +12,358 |
| 14 | +5,019 | +13,725 |
| 16 | +5,646 | +15,380 |
| 18 | +6,348 | +17,334 |
| 24 | +8,663 | +23,349 |
| 32 | +12,213 | +32,769 |
| 38 | +14,763 | +39,463 |
| 48 | +19,672 | +52,291 |
| **All ten** | **+83,632** | **+225,618** |

"Western European" is `¡ « » ¿`, U+00C0 to U+00FF, `Œ œ Ÿ`. It covers every
non-ASCII letter the app's Spanish, French, German and Italian catalogs use.
Typographic quotes, long dashes and the one-character ellipsis are not in it;
the device's strings use the ASCII forms, as they do today.
"Central European" adds Latin Extended-A, the Romanian comma letters and
typographic quotes and dashes.

**Chinese, Noto Sans SC Regular, compressed, per glyph:**

| Size | 4 bits per pixel | 2 bits per pixel |
| --- | --- | --- |
| 14 | 88 bytes | 51 bytes |
| 16 | 106 | 61 |
| 18 | 126 | 73 |
| 24 | 186 | 109 |
| 32 | 269 | 157 |
| 38 | 334 | 197 |
| 48 | 444 | 264 |

Add about 10 bytes per glyph of tables when the font is compiled into the
image. Whole sets at 4 bits per pixel, as font files:

| Size | Simplified everyday set (GB 2312 level 1, 3,755) | Traditional everyday set (Big5 level 1, 5,401) | Both together (6,722) |
| --- | --- | --- | --- |
| 14 | 330 KB | 489 KB | 607 KB |
| 16 | 399 KB | 593 KB | 735 KB |
| 18 | 474 KB | 708 KB | 877 KB |
| 24 | 703 KB | 1,062 KB | 1,314 KB |
| 32 | 1,015 KB | 1,541 KB | 1,907 KB |
| 38 | 1,259 KB | 1,910 KB | 2,367 KB |
| 48 | 1,672 KB | 2,536 KB | 3,146 KB |
| 16 to 48, six sizes | 5.5 MB | 8.4 MB | 10.3 MB |

KB here is 1,000 bytes. So one everyday set at one size takes a quarter to
more than all of the free space in the image, and the four sizes the turn
instruction uses (24 to 48 px) come to 4.6 MB for Simplified alone. Open
Chinese text cannot live in the firmware.

**The device's own Chinese strings (estimate).** Nobody has translated them
yet, so I drew random groups of strings from the app's Chinese catalog with
the same total English length as the device's strings, 300 times. All 204
strings need about 325 distinct characters per variant (287 to 376 across
the draws) and about 470 for both variants together (418 to 545). The app
itself uses 801 in Simplified and 826 in Traditional across 2,581 keys, 1,174
together. Costs then follow from the per-glyph table:

| What | Assumption | Bytes |
| --- | --- | --- |
| One variant, every character at 16 and 18 px, 150 of them at 24 px, 30 at 38 px | Each font holds only the characters drawn at its size | about 122 KB |
| The words of turn instructions at 24, 32, 38 and 48 px | About 40 characters | about 51 KB |
| **One Chinese variant** | | **about 170 KB** |
| **Both variants** | 470 instead of 325 characters | **about 250 KB** |
| Both variants at 2 bits per pixel | | about 150 KB |
| Both variants if every character were in every size from 16 to 48 px | The lazy way | about 720 KB |

The split by size is my guess from which screens use which fonts. The real
number comes out of the font generator in step 4.

**The translated text itself (estimate):** the app's translations run 21% to
26% longer than English at the median for the four European languages, and
Chinese takes about as many bytes as English. The six new languages of 204
strings add about 27 KB including a lookup table.

## 1. Languages and order

German, French, Spanish and Italian go first and together. They need one
glyph set (the Western and Central European letters), no new line-breaking
rules and no new font. Splitting them would repeat the same board checks four times.
The layout work is driven by the longest of the four, which is usually French
or German, so doing one alone would not find the limits.

Traditional and Simplified Chinese come second, together. They share the
font, the generator and the line-breaking check, more than half of each
variant's characters are also in the other (453 of about 800 in the app's
catalog), and the app already ships both. Doing one alone saves about 80 KB.

What a usable Chinese glyph set costs at each size the UI uses is in the
tables above. In short: the device's own strings, about 170 KB for one
variant; anything a rider or a map can name, 0.4 to 3.1 MB per size, which
is why names stay in Latin letters.

## 2. Where translations and fonts live

| | Inside the firmware image | Pack on FFat or SD, sent by the app | Text drawn on the phone |
| --- | --- | --- | --- |
| Size limit | 1.41 MB free in a 4 MiB slot | FFat: a few MB at best, shared with diagnostics, fullness unknown. SD: no practical limit. | None on the device |
| Works before pairing and with no phone | Yes | Only after a first transfer; not after a card swap or an FFat erase | No. Nothing can be shown without the phone. |
| Update | With the firmware. Text and code can never disagree. | Separately. A new string in firmware has no translation until the pack is updated, so every string needs an English fallback and a version check. | With the app |
| New code on the device | A lookup table | Transfer, signature check, storage, a font that reads from a file, a cache, recovery when the file is missing or damaged | A bitmap channel and a draw path on every screen that shows phone text |
| Ways to fail | Image grows | Missing or stale pack, card removed, damaged file, card read during drawing | Several KB over Bluetooth for each change of text; late text at a turn; the phone must know each board's layout |
| Scripts | Whatever is compiled in | Any, if shaping is not needed | Any, including Arabic and Thai |

Recommendation:

1. **All fixed text and exactly the glyphs it uses go in the image**, for all
   six languages. It is 137 to 204 short strings. A build step collects the
   characters each font size needs, so Chinese costs hundreds of glyphs, not
   thousands. The device's own screens then never depend on a download, the
   pairing screen works on a board fresh from the factory, and a release is
   one file as it is today.
2. **No downloaded text.** A text pack buys about 27 KB of image space and
   costs a transfer flow, a version rule and a fallback path for every
   string.
3. **No glyph file for names.** Street, place and song names stay in Latin
   letters in Chinese, as Chris chose. Drawing them in characters would need
   an open set of thousands of glyphs (6,722 characters at four sizes is about
   6.5 MB), which only an SD-card file or glyphs sent by the phone could hold.
   Neither is planned.

Drawing on the phone is rejected. Its one real advantage, scripts that need
shaping, is not needed for these six languages, and it would move the
device's layout decisions (the font-size fit on the Navigation screen, the
round panel's chord) onto the phone for three different screens.

## 3. How the language is chosen

- **The device follows the app.** After the capability exchange the app sends
  the language it is running in. The device stores it and uses it from then
  on, also with no phone connected and after a restart.
- **One choice in the app**, under the device's settings: "Bicino language",
  with "Same as app" (default), then English, Deutsch, Español, Français,
  Italiano, 简体中文, 繁體中文. Some riders will want English on the handlebar
  whatever their phone says, and it is the switch testers need. Languages the
  connected firmware does not have are not offered.
- **A language the firmware lacks** falls back to English on the device, and
  the app is told which languages the device has, so it never sends text the
  device cannot draw.
- **Before the first pairing** the device shows English: "Welcome" and the
  code screen. The code itself is digits, and the app shows the same step in
  the rider's language beside it. See decision 5 for the alternative.
- **Removing the owner** sets the language back to English, so a second owner
  does not meet the first owner's language on the code screen.
- **No setting on the device.** The AMOLED boards have no settings screen,
  and the e-paper board has three keys.

The Watch does not choose. It reads the device's language from the same
capability record and writes instructions accordingly when it navigates
directly.

## 4. Text from the phone

**Turn instructions.** Recommendation: the app keeps each step as data (the
kind of turn, the street, the roundabout exit number, and the special cases
"arrive at a stop", "walk your bike", "ferry") and writes the sentence at the
last moment from its own templates, in whichever language the reader needs.

- For the device: in the device's language, in the characters the device
  says it can draw.
- For the phone's and Watch's own screens: in the app's language.
- For speech: in the app's language, with a voice of that language.

`MapKitStepLanguage.englishInstruction` already is such a template writer for
English, with 13 sentence forms. It becomes one writer with seven languages.
The reasons to prefer this over passing through Apple Maps' or the route
service's own sentences:

- It works the same for both route sources. Apple Maps writes in the phone's
  system language and cannot be asked for another.
- It gives Chinese a closed set of characters for everything except the
  street name, about 40 characters, so the sentence can be drawn from the
  image with no SD file.
- It removes the three places that read English: the arrow picked from
  keywords, the "Arrive at " prefix, and the " onto " split on the device.
- The wording matches the app's catalog.

What it costs: the route service gives a turn type and a sentence today, not
the street as a field. The service adds `street` to each maneuver that names
the street it turns onto and `exit` to each roundabout entry (a small backend
change; see [The turn as data](bicycle-routes.md#the-turn-as-data)). Apple Maps has no such fields, so for its steps the
app keeps reading the street out of the sentence as it does today. The same
reader is the fallback for any route-service maneuver without the fields: a
route saved before the deploy, an app that reaches an older server, or a
server rolled back. The service deploys first, and the app's step-2 release
follows only once the fields are live; a test feeds the app a maneuver without
them and expects the street read from the sentence. English
comes from the same templates as the other languages, so there is one code
path, and its wording is checked against today's on the same routes.

**The street line and the split.** The app sends the action and the street as
two parts with a separator, and the device stops looking for " onto ". A
packet with no separator is an action with an empty street, which the device
draws whole. Arrivals and roundabouts without a name use that form anyway, so
a packet from an older client, such as a Watch app that updates after the
iPhone app, still shows its whole English sentence instead of nothing. The
host tests cover both forms, and `docs/ble-protocol.md` states it.

**The 63 bytes.** A German or French sentence is about a quarter longer than
the English one, and a Chinese character is three bytes. With the street sent
separately the limit applies to each part, and it rises to 120 bytes.

**Names.** Favorite names, the street, song titles and friend initials are
spelled only as far as the device needs. With the Central European letters
in the fonts, "Straße", "Rua António" and "Łódź" are drawn as written, for
English riders too. A Russian, Greek, Arabic or Chinese name is spelled in
Latin letters, as today.

**Destination status.** The app sends a state (calculating, started, failed,
stale) and an English sentence today. The device should show its own
translated sentence for the state and ignore the phone's sentence.

**Spoken directions** follow the app's language: the same template writer,
and `AVSpeechSynthesisVoice` for that language instead of the fixed English
one. This is app-only and does not depend on the firmware.

**What stays English:**

- Diagnostics, logs, support bundles and everything a developer reads.
- Names on the wire: screen names in the screen configuration, the Wi-Fi name
  "Bicino-Transfer", Bluetooth names.
- Brand names: Bicino, iPhone, Apple Watch.
- Units: km/h, km, m, bpm, rpm, W, kcal.
- World Radio (decision 8).

## 5. Bluetooth contract

`docs/ble-protocol.md` is the source of truth, and
`protocol/ride-ble-contract-v1.json` generates the constants for both sides.
Step 2's Bluetooth part took the numbers below: client version `43`, extended
bit `14`, CAP2 record `7`, map setting `42`, separator byte `0x1F`. Firmware
stores the language in the existing `mapSettings` NVS namespace (there is no
`lib/settings`); the language API is in `lib/i18n/i18n.hpp` (see
`docs/device-strings.md`, "The active language").

| Change | What | Firmware | iPhone and Watch |
| --- | --- | --- | --- |
| Capability | Client version `43`, CAP2 extended bit `14`, `device_language_v1`: the record, the setting and the two-part instructions below, all in step 2. | `ride_ble_protocol.generated.hpp`, `device_capabilities_protocol.hpp`, `ble_navigation.cpp` | `RideBLEProtocol.generated.swift`, `BLEManager.swift`; the Watch reads the same record |
| What the device has | A new CAP2 record (type `7`): the languages in this image as a bit set, the active language, the letter set its fonts hold (`0` ASCII as today, `1` Western European, `2` Central European), | `ble_navigation.cpp`, new `lib/i18n` | `NavigationProtocol.swift` (`DeviceText.drawable` takes the letter set), device settings screen |
| Set the language | Map setting `42` on `2A73`: one number per language, `0` English. Stored in NVS. Sent after negotiation and when the app's language or the override changes. Reset to `0` when the owner is removed. | `map_setting_packet.hpp`, `lib/settings`, `device_ownership.cpp` (reset only) | `BLEManager.swift`, settings model |
| Instructions | Action and street as two parts, each up to 120 bytes, in the device's language | `ble_navigation.cpp`, `navScr.cpp`, `mapGuidanceLayout.hpp`, `mapGuidanceOverlay.cpp` | `NavigationProtocol.swift` (`NavigationPacketBuilder`), `RideShared/MapKitStepLanguage.swift`, `RouteInstructionLanguage.swift`, `NavigationRouteContract.swift`, `WatchNavigationManager.swift` |
| Destination status | Device text chosen by state; the message field is ignored by new firmware | `ble_navigation.cpp`, `mainScr.cpp` | none needed |
| Favorite names | Same field; spelled to the device's letter set, not to ASCII | none | `NavigationProtocol.swift` |

Tests that move with these: the generated-contract tests on both sides, the
capability and settings host tests under `esp32/tools/tests`, the Swift
navigation tests (`ios-app/scripts/run-navigation-tests.sh`), and the pinned
hashes that earlier contract changes had to update (the Ride Stats preview's
is one).

**No compatibility path.** The app from step 2 on speaks only the new form
and keeps no writer for today's one-part English packet. A Bicino whose
firmware does not advertise bit `14` is asked to update through the app's
existing firmware-update flow before it navigates; the firmware and the app
of each step are released together. The minimum client version is recorded
in `docs/ble-protocol.md` as usual.

**Release order and recovery.** Recovery from a bad step-2 release is a
forward fix: an App Store release cannot be rolled back, and with no writer
for older firmware, putting a board back on step-1 firmware would stop it
navigating with the new app. So the order is fixed. The route service deploys
first. Step-2 firmware for every shipped target (1.75, 2.06 and the 1.75 GNSS
variant) passes its own physical gate and is published. Only then does the
app go out. If a target's firmware has to be withdrawn after that, the fix is
a new firmware release for that target, not a downgrade.

**The Ride Stats preview in the app** is rendered from the firmware's own
screen code into an image atlas (`tools/ride_stats_preview`). Once the tile
titles are translated, the atlas needs one set per language, or the preview
stays English. This is app-side work in step 3.

## 6. Layout

German and French run about a quarter longer than English at the median and
half as long again for one string in ten (1.5 to 1.67 times, measured on the
app's catalog). Chinese is about 0.4 times the character count, but each
character is as wide as it is tall, so the width is about 0.7 to 0.8 of the
English, and the small sizes are the issue: a Chinese character needs about
16 px to be read, and the UI uses 12 and 14 px for labels.

The 1.75 panel is a 466 px circle. A line near the top or bottom is much
narrower than the screen: about 346 px at row 77. The 2.06 is rectangular but
only 410 px wide, so it is the tighter board for lines in the middle of the
screen.

| Screen | What is tight | Likely work |
| --- | --- | --- |
| Ride Stats | Tile titles at 14 and 18 px in a grid ("Heart rate" becomes "Fréquence cardiaque"); the status word; the Start Workout button; two buttons side by side in the ride-detection panel; two-line details | Short forms per language, as the Watch already does ("Tempo"); let titles shrink one size |
| Speed, Power and Cadence | Five small labels at fixed offsets on a round face | Short forms |
| Elevation | Four titles at 14 px over big numbers ("ROUTE ELEV", "TO CLIMB"); two-line messages | Short forms; check both lines |
| Pairing and waiting | Headline at 38 px ("Waiting for iPhone" becomes "En attente de l'iPhone") against the circle; the copy has hand-placed line breaks | Smaller headline when it does not fit; let the copy wrap instead of fixed breaks |
| Navigation | The instruction picks the largest of 48, 38, 32 and 24 px that fits and refuses to split a word; long German words push it to 24 px or cut it | Check with real sentences per language; hyphenation is not planned |
| Map + Navigation | Only the street line and the distance | None expected |
| Destination list | Heading and status line | Check |
| Map messages | "No map for this area" on one line at 24 px; the hint must stay at two lines or it sits under the rider marker; the upload progress panel | Check both boards |
| Clock | Date line: order and abbreviations differ ("Fri 11 Dec", "ven. 11 déc.", "12月11日 周五") | A date pattern per language |
| Friends | One small label | Check |
| E-paper | One status line of up to 44 characters at 480 px; the key menu | Shorter wording; check the 1-bit rendering of accents |
| Music, Nearby | Status lines; category names in a grid | With those screens |

**How to check every screen in every language without a board.** Two tools
exist and a third is the simulator.

1. *Measure every string.* The string file (section 7) records, for each
   string, the font and the box it is drawn in on each board: width, number
   of lines, and for the round panel the row, from which the chord follows. A
   host test loads the real generated fonts into LVGL 9.2.2 and calls
   `lv_text_get_size` for every string in every language on every board:
   204 strings x 7 languages x 3 panels, about 4,300 measurements, in
   seconds. It fails on any text wider or taller than its box. This is the
   test that stops an over-long translation, and it runs in CI.
2. *Render every screen.* The host render harness (built for PR 1068, kept
   with a README outside the repo, and the same idea as the checked-in
   `tools/generate_ride_stats_preview.py`) compiles the firmware's own screen
   file, `lv_conf.h` and fonts on the Mac and writes the frame buffer. Its
   frames have matched frames read back from a 1.75 board pixel for pixel. It
   renders 466 x 466, 410 x 502 and the e-paper's 480 x 800. For this plan it
   gets a list of states per screen (for Ride Stats: live, paused, ended, no
   sensor, each ride-detection step) and loops over the languages. Three
   checks run on every frame without a person: no lit pixel outside the
   circle, no label whose content is larger than its object, no two labels
   whose lit areas overlap. The frames are also laid out as one contact
   sheet per language and board, attached to the pull request, for a reader
   of that language to look through.
   Step 1 captured 348 English frames in
   `esp32/i18n/renders/baseline-en.json`. The full-level
   `device-screens-render` check now compares each supported combination
   with `esp32/i18n/renders/baseline.json`. There are 931 frames for each
   AMOLED (including 63 with Nearby) and 605 for e-paper. The
   screens covered, the ones the host cannot draw yet (the map itself, the
   main screen's composition and notification bar, World Radio, the
   boot and update panels) with how each is covered instead, and the English
   violations recorded today are listed in
   [device strings](device-strings.md#screen-renders). Contact sheets are
   written on request (`--sheets`) and not committed.
3. *Run the real firmware.* The esp32sim simulator runs an ordinary 1.75
   build with scripted pairing, route and GPS input. One scripted pass per
   language covers what the harness cannot build on the host: the pairing
   flow from Welcome to the map, and a ride with a route.

One gap: `mainScr.cpp` is too tangled to compile on the host. Step 1 moves
the text-bearing parts that are still in it (destination list, Nearby, the
map messages) into files of their own, as PR 1070 did for the Map +
Navigation overlay. Done: the destination list is in `destinationPicker.cpp`
and Nearby in `nearbyScr.cpp`. Missing-map and missing-card messages now live in
`mapAvailabilityMessage.hpp` so the host can also draw them above a route.

A host render is not light from the panel. Each step still gets one look at
each real board, for what a render cannot show: whether accents at 12 and
14 px and Chinese at 16 px are readable on the AMOLED, and how they survive
the e-paper's 1-bit threshold.

## 7. Translation workflow

**One file holds the device's strings:** `esp32/i18n/device-strings.json`.
Each entry has a stable name, the English text, a note for the translator
(where it appears, what the placeholder is), the font and box per board, and
the six translations. A generator, run like the BLE contract generator,
writes:

- the firmware's string tables and an enum of names (`lib/i18n`), so screen
  code says `tr(Text::RideHeartRate)` instead of `"Heart rate"`;
- the list of characters each font size needs, which
  `generate_montserrat_fonts.py` and a new Chinese font generator read;
- a Swift table of the instruction templates, shared by the iPhone and the
  Watch. A generated table, not catalog lookups, because the portable Swift
  tests run without an app bundle.

**Staying in step with the app's wording.**

- *Same English, same translation.* Where a device string's English equals a
  key in the app's `Localizable.xcstrings` (about 35 of 204 today), the translation
  must be the app's, character for character, unless the entry carries an
  explicit short form with a reason ("no room on the tile").
- *A glossary for the product's words:* ride, group ride ("uscita di gruppo",
  團體騎行), workout, auto-pause, heart rate, cadence, route, saved
  destination. It is filled from the app's catalog once. A test fails when a
  device translation of a string that contains a glossary word does not
  contain the glossary's translation.
- *New strings* are added in English with their box. The build then fails
  until all six translations exist, as the app's catalog test does today.

**Tests that stop a bad translation,** all host tests in the fast suite:

| Test | Stops |
| --- | --- |
| Every string has every language, none empty | A missing translation |
| Placeholders (`%u`, `%s`) match the English in kind and order | A crash or a wrong number |
| Every character of every translation is in the font that draws it | A box on the screen |
| Every string fits its box on every board (section 6, tool 1) | An over-long translation |
| App-equal strings and glossary words match the app | Two words for one thing |
| Generated files equal a fresh generation | An edit to a generated file, or a forgotten run |
| No string literal is passed to a label outside the table | English creeping back in |

The first translations can come from the same process as the app's, followed
by one read-through per language on the contact sheets.

## 8. Steps

Step 1 is built: [device strings](device-strings.md) describes the table,
the generator, the tests and what the measuring test found.

Four steps. Each one builds part of the final design and ships on its own;
none adds a stopgap that a later step removes. Sizes are for the 1.75
production image.

| Step | Delivers | Size | Board check | Rides on |
| --- | --- | --- | --- | --- |
| **1. String table, English only** | Every device string moved into the string file and looked up by name. The generator, the tests of section 7, the measuring test and the render check with its English baseline (`esp32/i18n/renders/baseline-en.json`, 348 frames) exist, for English. Text-bearing parts moved out of `mainScr.cpp`. | About +5 KB (estimate) | None beyond the release's usual start-up check. The render baseline was captured after the string table, so it shows the table's English, not a before-and-after comparison of the move. | Any firmware release. No app change. |
| **2. Letters, language plumbing and instructions** | Starts from the English render baseline: the new letters must leave every English frame identical unless a change is intended and the baseline is updated in the same pull request. The 211 Western and Central European letters in all fonts. Capability bit `14`, the device record, the language setting (English the only language in the image). The app's template writer for all seven languages, English included; action and street sent as two parts of up to 120 bytes; device status texts chosen by state; speech in the app's language. The route service returns `street` and `exit`. Names keep their marks. | +225,618 bytes of letters (measured), about +2 KB of code (estimate) | 1.75, 2.06 and the 1.75 GNSS variant, each its own gate: sample names at every font size; a simulated route on the Navigation and Map + Navigation screens; a one-part packet still drawn whole. E-paper: names on its panel. A spoken ride on a phone per language. | A route-service deploy, then firmware for every shipped target after its gate, then the app (section 5, "Release order and recovery"). The app asks older firmware to update. |
| **3. German, French, Spanish, Italian** | The device's own screens in four languages. The app's "Bicino language" choice, each language's dates and decimal comma, layout fixes, the Ride Stats preview per language. | About +20 KB (estimate) | 1.75 and 2.06: one pass through every screen in the longest language, plus the screens the measuring test flagged, in each language. GNSS: start-up and one screen. E-paper: its own strings. | One firmware release and one app release. |
| **4. Chinese, both variants** | The device's screens and instruction wording in Traditional and Simplified Chinese from fonts in the image, with 16 px as the smallest Chinese size. Street and place names in Latin letters. | About +250 KB (estimate) | 1.75 and 2.06: every screen, with attention to 16 px text and line breaks. A ride with moving numbers for frame time. Not e-paper. | One firmware release and one app release. |

After all four steps the 1.75 production image is about 3.20 MB (estimate,
before the roughly 71 KB that [PR 1101](https://github.com/seichris/open-bike-computer/pull/1101) gives back), leaving about 0.9 MB of the
4 MiB slot.

Physical checks follow the project's rule: a change on the display path keeps
a visible gate per board in its pull request, the 1.75 and the 2.06 are
checked separately, and a developer-image look does not close a production
gate.

## 9. Risks and unknowns recorded during planning

**Risks**

- **Layout on small labels.** Some French and German labels will not fit even
  shortened, and the answer will be an abbreviation a rider has to learn. The
  measuring test finds them; it does not make them pretty.
- **Chinese at small sizes.** The UI's 12 and 14 px labels have to become
  16 px for Chinese, which changes those layouts for Chinese only.
- **One font, two weights.** The Chinese measurements used Noto Sans SC
  Regular; next to Montserrat Medium it will look light, and Medium was not
  measured. Sizes should be close. Noto Sans SC is under the Open Font
  License, like Montserrat, and its licence text has to be added to
  `docs/licenses`.
- **Switching language while running.** Screens are built once at start-up
  with their titles. A language change has to rebuild them or wait for a
  restart. I did not check whether the rebuild that a screen-layout change
  already triggers can be reused.
- **Protocol numbers.** Explicit leases took client version `41`/bit `12` and
  the Music pairing lifecycle took client version `42`/bit `13`; device
  language uses client version `43`, bit `14`, record `7` and setting `42`.
- **A Bicino that misses the update.** With no compatibility path, a board
  whose firmware predates step 2 gets no turn instructions until it is
  updated. The app's update flow has to make that one tap. Recovery is a
  forward fix only, which is why the firmware for every target passes its
  gate before the app ships (section 5).
- **Clients that update late.** A Watch app older than the iPhone app still
  sends today's one-part packet; step-2 firmware draws it whole as the action
  (section 4), in English, until the Watch app updates.
- **Missing street fields.** Routes saved before the route-service deploy,
  or a rolled-back server, have no `street` or `exit`; the app reads the
  street from the sentence, as it does for Apple Maps (section 4).
- **English wording moves to templates.** Today's English comes from the
  route service and Apple Maps. Step 2 replaces it with the app's own
  sentences; a comparison over saved routes has to show nothing got worse.
- **Pinned text.** Tests pin exact UI copy and preview hashes; moving 204
  strings will trip several. That is expected work in step 1, not a defect.

**At the time of the original survey**

- Nothing was flashed for this plan. The layout table comes from string
  lengths and from reading the layout code, not from frames; the English
  render baseline (step 1) exists, but no translation has been rendered.
- The Chinese character counts. They are a sampling estimate; no device
  string has been translated.
- The split of Chinese characters across font sizes, and so the 170 and
  250 KB figures.
- How LVGL 9.2.2 breaks Chinese lines in our layouts. Its line breaker treats
  each Chinese character as a word (`lv_text_is_a_word`), so lines should
  wrap between characters, but I did not render it, and it knows no rule
  against a line starting with a full stop or comma.
- Drawing time for compressed Chinese glyphs. The only ride check of
  compressed fonts was digits on a 1.75; the 2.06 has never been checked with
  compressed fonts at all.
- Which languages the deployed route service can write. An earlier check
  found `zh-CN` answered in English. The template approach does not depend on
  it. Neither did I check how much work `street` and `exit` fields are in the
  route service.
- Answered in step 2: a whole packet is at most 256 bytes. The iPhone and the
  Watch write it with response, which CoreBluetooth carries as a long write
  (512 bytes less the 22-byte protected frame), and both budget the two parts
  against their write length, so a smaller link shortens the parts instead of
  failing. Not yet measured on hardware.
- How full FFat is on real devices, and how full the LVGL pool runs. Neither
  is measured anywhere.
- Resolved for new maps. The [street-name profile](device-strings.md#street-names-on-offline-maps)
  puts the negotiated device language first. Changing the language leaves
  installed maps intact until the rider chooses to update them.

## How the numbers were measured

- **Image sizes and font bytes:** `firmware-build-evidence-*` artifacts of CI
  run 48738751581 (`build-manifest.json` for `firmware.bin`, `firmware.map`
  for the per-object font sections). The run built PR 1078's merge ref; no
  file under `esp32/` has changed on `main` since.
- **Which strings are in which image:** each literal searched in the loadable
  segments of the five `firmware.elf` files. A string can be present without
  being reachable, because the linker keeps a source file's strings together,
  so presence was used only to rule strings out.
- **Latin glyph cost:**
  `npx lv_font_conv@1.5.3 --bpp 4 --size N --font Montserrat-Medium.ttf -r <range> --font FontAwesome5-Solid+Brands+Regular.woff -r <symbols> --format lvgl --force-fast-kern-format`,
  with the ranges of `generate_montserrat_fonts.py` plus the new letters, the
  array sizes summed from the generated C, 16 bytes per glyph descriptor.
- **Chinese glyph cost:** the same tool with `NotoSansSC-Regular.ttf`,
  `--format bin --no-kerning`, at 4 and 2 bits per pixel. The Simplified set
  is rows 0xB0 to 0xD7 of GB 2312; the Traditional set is rows 0xA4 to 0xC6
  of Big5. The font holds every character of both.
- **App catalog figures:** all three `Localizable.xcstrings` files (2,581
  keys), translations compared with their English by character count.
