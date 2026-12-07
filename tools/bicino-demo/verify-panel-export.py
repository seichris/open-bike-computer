"""Reconcile the finalized byte tally with the panel counters and CRC frames."""
import importlib.util
from pathlib import Path
import re
import sys

spec = importlib.util.spec_from_file_location("encoder", Path(__file__).with_name("encode-panel.py"))
encoder = importlib.util.module_from_spec(spec)
spec.loader.exec_module(encoder)
take = Path(sys.argv[1])
log = (take / "device.log").read_text(errors="replace")
tally = (take / "device-sd-tally").read_text(errors="replace")
stored_bytes = int(re.search(r"\bbytes=(\d+)", tally)[1])
panels = int(re.search(r"^PANELWIN mode=follow full=(\d+)", log, re.M)[1])
assert re.search(r"^BCLOSS slot=0 ring=0 literal=0", log, re.M), "Capture reports loss"
if m := re.search(r"offered=(\d+) recorded=(\d+)", tally):
    assert all(int(x) == panels for x in m.groups())
total_wire_bytes = 0
count = 0
last_time = 0
seen = {0}
for _, seq, shown, base, payload in encoder.packets(take / "panel.bcv"):
    count += 1
    assert seq == count and shown > last_time and base in seen
    total_wire_bytes += encoder.HEADER.size - 8 + len(payload)
    seen.add(seq)
    last_time = shown
assert total_wire_bytes == stored_bytes and count == panels, (total_wire_bytes, stored_bytes, count, panels)
if (take / "device-tally").is_file():
    exported = re.search(r"sent=(\d+)", (take / "device-tally").read_text(errors="replace"))
    if exported:
        assert int(exported[1]) == count
print(f"Verified all {count} contiguous panel frames and CRCs. Exported {total_wire_bytes} bytes match the finalized SD tally.")
