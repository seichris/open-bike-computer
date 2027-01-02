# Display transfer (1.75-inch)

LVGL draws a full 466 x 466 frame in PSRAM. The 1.75-inch panel is mounted a
quarter turn from it, and takes the high byte of each pixel first. This page
describes how a frame gets from one to the other, and why.

## How it works

`panel_strip_sender` sends the frame in strips of panel rows:

1. A strip is turned and byte-swapped straight from the PSRAM frame into one of
   two small internal buffers.
2. It goes to the panel by DMA at 40 MHz, the panel's rated clock, while the next
   strip is prepared.
3. The first strip waits for a moment at which the panel's own scan crosses none
   of them. The panel reports its scans on `LCD_TE` (GPIO 13).

`panel_strip.hpp` holds the arithmetic without hardware, and
`test_panel_strip.cpp` checks it on the host.

- **CPU speed:** the CPU stays at 240 MHz while strips go out. Otherwise it drops
  to 80 MHz during each short wait, and the strips fall behind.
- **Map drawing waits:** the map renderer pauses at its next checkpoint while a
  frame is on its way (`panel_send_gate.hpp`). Both use PSRAM, and drawing new map
  pieces made some frames late enough to tear.
- **Margin:** a frame starts at least 500 us away from the edge of the time window
  the arithmetic allows, because one frame can take a little longer than the last.
- **During a map upload:** the display lends 8 KiB of its 14.6 KiB block to the
  upload, which needs that much internal memory for fast SD card writes
  (`map_stream_write_buffer.hpp`). Frames go out in pieces of two rows meanwhile and
  can tear. The block itself is never freed.
- **No signal:** frames are sent without waiting, so they can tear, and the
  signal is tried again after 30 seconds.
- **DMA too slow:** a strip for which memory fell behind the bus is sent again.
- **Remote debugging:** a reader needs the turned frame as a whole. It is turned
  into a second PSRAM frame only while somebody reads. Other images do not have
  that second frame.
- **2.06-inch board:** its panel is not turned, and it keeps the display library's
  transfer.

## Measurements

Bench comparison on a plain 1.75-inch board, 2026-12-25, two runs, no phone
connected. The old path turned the whole frame in PSRAM and let the display
library send it.

| | Old path | Strips |
| --- | ---: | ---: |
| Sending one frame | 84 ms | 24 ms |
| Full redraws per second (waiting screen) | 9 | 20 |
| Frames the scan crossed | 167 of 167 | 0 of 377 |

That bench screen had nothing else to do. On the live map the strips compete with
map drawing and Bluetooth. Same board and day, map of Dubai, position from the
phone but hardly moving, every frame sent in each of these ways one after the
other:

| Rows per strip | Internal memory | CPU held at 240 MHz | Sending one frame | Torn |
| ---: | ---: | --- | ---: | ---: |
| 4 | 7.3 KiB | no | 32.4 ms | 60 of 133 |
| 4 | 7.3 KiB | yes | 25.5 ms | 4 of 133 |
| 8 | 14.6 KiB | no | 28.7 ms | 4 of 133 |
| **8 (used)** | 14.6 KiB | **yes** | **23.7 ms** | **0 of 133** |

These counts look better than a ride does, because a map that hardly moves needs
few new pieces. While the phone simulated a ride at 18 km/h, 57 of 3249 frames
tore, and none of the 1810 after that ride stopped. So the map renderer now waits.
Same ride, the wait switched on and off every 10 seconds for 7 minutes:

| Map renderer waits | Sending one frame | Redraws per second | Torn |
| --- | ---: | ---: | ---: |
| no | 23.6 ms | 10.5 | 41 of 2003 (2.05%) |
| **yes (used)** | 23.2 ms | 10.5 | **2 of 2105 (0.10%)** |

Later the same day, the final version on the same ride: 6 of 564 frames tore in the
first 70 seconds after a start, probably while map pieces load, and single frames
took up to 39 ms. After that it was 1 of 2406. Dimming the screen made no difference.

Always test with a moving position, and count the first minute after a start or a map
switch separately.

A higher task priority made no difference. On the bench 16 rows were no faster than
8, and 8 rows sent without waiting for the scan tore 87 of 188 frames.

The old 84 ms were 28 ms of turning in PSRAM, 31 ms of reading it back and
swapping bytes, and 24 ms on the wire. The wire alone needs 21.7 ms.

At 80 MHz the frame took 15 ms, but that is above the panel's rated clock, gave
only 25 redraws per second because drawing takes the larger share, and 3 of 460
frames were crossed by the scan. The next gain is drawing while sending.

### Map uploads

The strips take internal memory that an upload used to find free. An upload takes
its 8 KiB only while 32 KiB stay free and a 16 KiB block remains. Installs over the
board's own Wi-Fi, each after a completed start of the board:

| Display memory during an upload | Upload's write buffer | Lowest free internal memory | Largest free block afterwards |
| --- | ---: | ---: | ---: |
| Old path, no strips | 8 KiB | 35.2 KiB | 40.0 KiB |
| Strips keep it all | none | 29.1 KiB | 24.0 KiB |
| Freed, then allocated again | 2 KiB, next upload none | 38.0 KiB, then 32.6 KiB | 12.0 KiB |
| **Lent (used)** | 8 KiB | 33.5 KiB | 24.0 KiB |

Without the buffer one write to the card took 14.4 ms, with 8 KiB in the old path
8.6 ms for twice the data. The map of the last row was only 0.1 MB, so the upload
speed while the display lends its memory still has to be measured.

Compare uploads only after a completed start. After a start that was cut short, the
firmware leaves Wi-Fi's memory for later (`boot_prepare`,
`deferred_unfinished_boot`), and an upload then finds less of it in one piece.

## Checking it on a board

Images with diagnostics print one line about every 30 seconds while frames are
drawn:

```text
DISPLAY_STRIPS schema=1 frames=412 lent=0 torn=0 starved=0 turnUs=... sendUs=... signal=present periodUs=16780 glitches=0
```

`lent` counts frames sent while a map upload had part of the memory. `torn` counts
frames the scan crossed, from the signal and the time each strip went out. It means
nothing while `signal=quiet`. `starved` counts strips where memory fell behind the
bus. While riding, about 1 torn frame in 1000 is normal and `starved` stays at zero.
