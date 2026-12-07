# Bicino demo replay tools

This historical branch preserves the Bicino Dev app used to capture the physical Bicino 1.75 demos. The fixture routes use public paths near the Shanghai Bund and Burj Khalifa. Map data © [OpenStreetMap contributors](https://www.openstreetmap.org/copyright).

The reference firmware is [`b5cfbcf1`](https://github.com/seichris/open-bike-computer/commit/b5cfbcf1f21a127816d79eefd3bf5ab1e64845ea), built with the `WAVESHARE_AMOLED_175_REMOTE_DEBUG` profile. The broader firmware changes are tracked in [PR #1031](https://github.com/seichris/open-bike-computer/pull/1031).

## Landmark ride

1. Connect a paired Bicino 1.75 to the Mac over USB and activate the matching map pack. The fixture records the map ID and manifest receipt.
2. Copy `fixtures/bund.json` or `fixtures/burj.json` into the debug app's Documents directory as `landmark-bund.json` or `landmark-burj.json`.
3. Launch the debug app with `--record-landmark-ride=bund` or `--record-landmark-ride=burj`, and pass `--demo-bike-id=YOUR_ID` with the four hexadecimal characters on your paired Bicino's settings screen. Use the fixture's first coordinate as `--device-map-location=LAT,LON`.
4. Start `python3 tools/bicino-demo/capture.py RUN_DIRECTORY FIRMWARE_COMMIT USB_SERIAL` with `pyserial` installed and an existing empty run directory. Wait for `board-ready` and the app's `Panel video ready` status.
5. Write `["start","clip"]` into the run directory's `command.json`. When `clip/recording` appears, create `landmark-bund-start.request` or `landmark-burj-start.request` in the app's Documents directory. The app records ride timestamps in the corresponding `landmark-*-progress.txt`.
6. After `Panel video ride ended`, use `["stop","clip"]`. Copy the app progress log to `RUN_DIRECTORY/clip/progress.txt`. When `clip/sd.json` appears, use `["export","clip"]`. Wait for `clip/export.json`, then create `RUN_DIRECTORY/stop-board` to close the serial collector.
7. With FFmpeg installed, run `python3 tools/bicino-demo/encode-panel.py RUN_DIRECTORY/clip output.mp4` to encode a 30-second clip using the device timestamps.

For an LCD still, record a short `clip` on the desired screen. After the storage file closes and the collector stops, run `python3 tools/bicino-demo/export-still.py RUN_DIRECTORY FIRMWARE_COMMIT USB_SERIAL`. This uses the recording name in `board.log` and verifies the export before writing `standalone.png`.

`record-panel.py` also supports the original Orchard USB recording workflow in `full`, `arrow` and `follow` modes.

For the 24-second Orchard captures, use `encode-orchard-panel.py`. `frame-registration.py`, `view-motion.py`, and the comparison scripts preserve the Orchard analysis. The optical-flow scripts require NumPy and OpenCV. `verify-panel-export.py` checks the stored SD tally against the recorded frames.
