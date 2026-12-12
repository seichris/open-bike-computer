# Two-link probe, Stage 0: logs

Logs behind `docs/plans/two-link-probe-findings.md`, captured on 2026-12-11
and 2026-12-12. Times are local (UTC+4).

These are filtered copies, made with `filter_logs.py` in this folder. The
repository is public and the unfiltered logs carry the phone's position, map
and place names, a network address and device identifiers. The filter

- keeps the line kinds the findings quote (`PROBE`, `BOOT_*`, `SYS:`,
  `AMS:`, the link lines, the transfer and flash lines) and every `# host:`
  note, and drops all other lines;
- replaces addresses, device identifiers, place and map names, the Bicino's
  name and the name of the phone's music player;
- replaces each peer's address tag with an alias that is the same in every
  file: `p1` is the test iPhone, `p2` the Mac test tool, `p3` the outside
  central described in the findings.

The unfiltered originals stay on the capture Mac. The app's console logs are
not here, because they carry the phone's position.

| File | Content |
| --- | --- |
| `serial-01-baseline.log` | One-link baseline `c5695a10`, 2026-12-11 18:54 to 21:52 |
| `serial-02-baseline.log` | One-link baseline `c5695a10`, 2026-12-12 08:33 to 14:03 |
| `serial-03-probe.log` | Two-link probe `d4ab2a3a`, 2026-12-12 14:04 to 15:46 |
| `serial-04-probe-bond.log` | Two-link probe `28b4562e`, 2026-12-12 15:48 to 17:14 |
| `serial-05-restored.log` | Restored build `84395158`, 2026-12-12 17:16 to 17:24 |
| `mac-central-*.log` | The Mac test tool's own lines |
| `upload-*.log` | The four flashes |

Each serial line is `<host time> | <text from the Bicino>`. A line that
starts `<host time> # host:` is a note or a command written by the capture.
