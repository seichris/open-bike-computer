# Firmware build profiles

The AMOLED firmware has five intentional profile classes for each display
target. The experimental e-paper profiles are described below.

- `WAVESHARE_AMOLED_175` and `WAVESHARE_AMOLED_206` are developer/diagnostic
  builds. They keep USB CDC active, emit low-rate diagnostics, and pause for up
  to two seconds during boot so a serial monitor can attach. After authenticated
  CAP2 bit `18` negotiation they also provide the bounded, session-scoped BLE
  renderer snapshot and ordinary-profile confirmation described in
  [Renderer building benchmark](renderer-benchmark.md).
- `*_POWER_METRICS` adds the structured `PWRMET` stream and optional timing
  pulse to the corresponding diagnostic build.
- `*_REMOTE_DEBUG` extends the ordinary developer build with
  `DEVICE_REMOTE_DEBUG=1`. It adds the authenticated, session-scoped real-device
  framebuffer and synthetic-pointer service described in
  [Remote device debugging](remote-device-debugging.md). It is built in CI but
  never selected by a release workflow. Ordinary developer and production
  firmware do not advertise CAP2 bit `16` and cannot enter `debug` transfer
  mode.
- `*_LIGHT_SLEEP` is the opt-in Phase 7B validation image. It inherits power
  metrics, enables tickless idle and automatic light sleep, and activates the
  application-managed display, map, storage, transfer, audio, and I2C locks.
  It also enables an ESP-IDF light-sleep exit callback that hands active-low
  touch/BOOT GPIO wake events to the UI task before the wake cause can be
  replaced by a later sleep cycle. On 1.75-inch hardware, the CST9217 interrupt
  is only a transient hint, so the profile also uses throttled, PM-locked frame
  sampling from tickless task deadlines. On 2.06-inch hardware, GPIO interrupt
  control remains in IRAM so each low-level live interrupt can mask itself
  until its source is released. The profile is built by the weekly,
  release-validation, and manual **Firmware Diagnostic Builds** workflow but is
  never selected by the release workflow.
- `*_PRODUCTION` compiles with `CORE_DEBUG_LEVEL=0`, leaves `DEBUG` undefined,
  and sets `FIRMWARE_DIAGNOSTICS=0`. It does not start USB CDC at application
  boot and does not wait for a serial host. It does, however, include the
  bounded RAUT detector/control path for Watch-GPS Ask-to-Start and automatic
  pause/resume; it omits the developer-only one-Hz normalized RAUT trace to
  remain within the dual-OTA image budget. It also enables the stable map camera
  and advertises independent map orientation. The separate automatic-start
  rollout remains disabled by default. GitHub firmware releases use these
  profiles. World Radio remains development-only.

AMOLED production and ordinary builds use Balanced with route depth and
mapped trees. Each board size also has seven nonshipping comparison profiles.
`*_MAP_CLASSIC` restores the original colors. `*_MAP_ENHANCED`,
`*_MAP_BALANCED` and `*_MAP_FULL` each have a corresponding `_DAY` profile.
Plain Balanced keeps the foreground route and omits trees. CI and release
workflows skip comparison images. See [Map visual styles](map-visual-style.md).

Production keeps native USB hardware support (`ARDUINO_USB_MODE=1`) but sets
`ARDUINO_USB_CDC_ON_BOOT=0`. The application therefore avoids the steady USB
CDC cost, while the ESP32-S3 ROM download mode remains available for recovery:
hold BOOT (GPIO0) while reconnecting USB, then flash the correct board target.

Developer and diagnostic profiles use one 8 MiB application partition because
their renderer, automation, and instrumentation code is not constrained by the
release OTA slot. Production uses two 4 MiB OTA application partitions. Both
layouts keep a 7 MiB FFat at `0x810000`, so USB-flashing between current
profiles does not relocate or format fallback diagnostics and device data. (FFat
no longer serves maps; files an older firmware left there are kept but not
read.) The numbers come from `esp32/partition_layouts.json`; the locked build
helper rejects any table that is not a current registered layout. Flashing a
current image onto a board with the older 3 MiB/6 MiB generation does move FFat;
see [partition layouts](partition-layout-migration.md) before doing so. OTA
release artifacts continue to use only the production layout. Production builds
must retain at least 64 KiB in each application slot; the locked build helper
rejects an image that merely fits but leaves less reserve. The embedded horn
recordings were removed in November 2026, after the unused rotating-bell
recording; sound IDs `2`, `3` and `5` remain reserved so older clients and
persisted settings fail closed.

Each production profile keeps the canonical hardware target in firmware
metadata (`WAVESHARE_AMOLED_175` or `WAVESHARE_AMOLED_206`). The profile suffix
is intentionally not exposed over BLE, so released manifests and future OTA
updates continue to match the installed device.

Use a diagnostic or power-metrics build for serial capture. Do not compare its
battery runtime directly with a production build because USB and logging state
are deliberately different.

Use `WAVESHARE_AMOLED_175_LIGHT_SLEEP` or
`WAVESHARE_AMOLED_206_LIGHT_SLEEP` only for the dedicated physical validation
matrix. Ordinary and production profiles intentionally keep tickless idle and
automatic light sleep disabled until that matrix passes.

Use `WAVESHARE_AMOLED_175_REMOTE_DEBUG` or
`WAVESHARE_AMOLED_206_REMOTE_DEBUG` only when browser/automation control of the
currently tested firmware is required. Build and flash the profile matching the
physical panel through `esp32/tools/build_firmware.py`; the debug service is
compiled into that complete firmware image rather than installed alongside an
unmodified image.

## Experimental e-paper 3.97

`WAVESHARE_EPAPER_397`, `WAVESHARE_EPAPER_397_DISPLAY_TEST`,
`WAVESHARE_EPAPER_397_POWER_METRICS`,
`WAVESHARE_EPAPER_397_IMU_DIAGNOSTICS`,
`WAVESHARE_EPAPER_397_LIGHT_SLEEP`, and
`WAVESHARE_EPAPER_397_PRODUCTION` share the locked S3 runtime and retain
`WAVESHARE_EPAPER_397` as their canonical target. All diagnostic profiles use
the 6 MiB layout; production uses the existing two 3 MiB OTA slots and disables
USB logging. `POWER_METRICS` records waveform/sleep and system metrics,
`IMU_DIAGNOSTICS` adds bounded QMI8658/SHTC3 sampling, and `LIGHT_SLEEP` enables
tickless automatic light sleep with BOOT and all three contacts as wake sources.
These opt-in features are excluded from ordinary and production firmware.
Production is a compile/size qualification profile, not a publishable release.
Factory/release allowlists deliberately exclude this board.

Automatic pull-request and merge-group CI builds the ordinary and production
profiles whenever a firmware, build or CI change can reach this image, and all
six when e-paper-named sources change. Manual CI hardware selector `397` builds
all six on demand; `all` and release CI remain AMOLED-only. See
[e-paper board notes](../hardware/waveshare-epaper-397.md) for diagnostic
controls, disabled peripherals, candidate refresh limits and physical gates.

## Experimental GNSS 1.75 variant

`WAVESHARE_AMOLED_175_GNSS`, `WAVESHARE_AMOLED_175_GNSS_REMOTE_DEBUG` and
`WAVESHARE_AMOLED_175_GNSS_PRODUCTION` are the 1.75 with the Quectel LC76G
receiver populated. They share the 1.75 runtime, SDK configuration and
electrical policy: the variant defines the 1.75 board macro so every 1.75
gate applies, plus its own macro, which selects its board file, and it
retains `WAVESHARE_AMOLED_175_GNSS` as its canonical target and OTA identity.
The ordinary and remote-debug profiles use the 8 MiB developer layout; the
production profile is a compile and size qualification on the dual 4 MiB
slots and is never packaged. Automatic CI builds the ordinary and production
profiles whenever a firmware, build or CI change can reach the image, and all
three when the variant's board file changes; manual selector `175_gnss` builds
all three on demand; `all`, release and core-warm requests stay AMOLED-only.
See [the variant's board notes](../hardware/waveshare-amoled-175-gnss.md).
