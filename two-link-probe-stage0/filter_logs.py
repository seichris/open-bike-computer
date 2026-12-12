#!/usr/bin/env python3
"""Makes the copy of the probe logs that is attached to the findings PR.

Keeps only line kinds the findings quote (an allowlist), and removes text
that carries a place, a network name, an address, a device identifier, a
map name or a person's name. A peer's address tag becomes an alias (p1, p2,
...) that is the same in every file of one run. Everything else is dropped. The unfiltered
logs stay on the capture Mac.

usage: filter_logs.py OUTDIR FILE...
"""
import os
import re
import sys

outdir, files = sys.argv[1], sys.argv[2:]
os.makedirs(outdir, exist_ok=True)

KEEP_PREFIX = (
    "PROBE ", "BOOT_META", "BOOT_PREVIOUS", "BOOT_FAILURE", "BOOT_PMIC",
    "SYS: ", "DisplayPower: ", "DEVICE_TRANSFER_HTTP: ", "MAP_ACTIVATION_TIMING",
    "SDIO: summary", "rst:", "ESP-ROM", "BLE: Deferred notification queue",
    "FIRMWARE_UPLOAD_PROVENANCE", "FIRMWARE_BUILD_PROVENANCE", "Hash of data verified",
    "Wrote ", "MAC ", "AMS: ", "MAP_TRANSFER: activeMapId",
    "BLE: Owner proof", "old session and the link",
    "BLE: Disconnecting unauthenticated client", "BLE: iOS client",
    "BLE: Restarting advertising", "BLE: Scoped controller session",
    "Power: app not connected", "# upload", "upload rc=", "build rc=",
)
REDACT = [
    (re.compile(r"\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b"), "<address>"),
    (re.compile(r"\b[0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5}\b"), "<id>"),
    (re.compile(r"/Users/[^/\s\"]+"), "~"),
    (re.compile(r"\b0000[0-9A-Fa-f]{4}-[0-9A-Fa-f]{16}\b"), "<phone>"),
    (re.compile(r"Dubai|Singapore|Orchard and River Valley|Orchard|River Valley|Malaysia|Brunei|"
                r"GCC States|gcc-states[-\w]*|Shanghai|Jiangsu|China|Bras Basah", re.I), "<place>"),
    (re.compile(r"Spotify", re.I), "a third-party player"),
    (re.compile(r"\bsg\b|-sg\b"), "<place>"),
    (re.compile(r"My bike"), "<Bicino name>"),
    (re.compile(r"\b[0-9A-Fa-f]*[bB][fF]27\b"), "<id>"),
    (re.compile(r"\b28:84:85:\S+"), "<id>"),
]
PEER = re.compile(r"\bpeer=(\S+)")
ALIASES = {}


def alias(match):
    key = match.group(1)
    if key not in ALIASES:
        ALIASES[key] = f"p{len(ALIASES) + 1}"
    return "peer=<" + ALIASES[key] + ">"
STAMP = re.compile(r"^(\S+) ([|#]) ?(.*)$")


def clean(text):
    for pattern, replacement in REDACT:
        text = pattern.sub(replacement, text)
    return PEER.sub(alias, text)


for path in files:
    kept = dropped = 0
    out = os.path.join(outdir, os.path.basename(path))
    with open(path, errors="replace") as src, open(out, "w") as dst:
        for raw in src:
            raw = raw.rstrip("\n")
            m = STAMP.match(raw)
            if m:
                stamp, kind, body = m.groups()
            elif " MAC " in raw[:45]:
                stamp, body = raw.split(" ", 1)
                kind = "|"
            else:
                stamp, kind, body = "", "|", raw
            if kind == "#":
                ok = True
            else:
                ok = body.startswith(KEEP_PREFIX)
            if not ok:
                dropped += 1
                continue
            kept += 1
            dst.write((f"{stamp} {kind} " if stamp else "") + clean(body) + "\n")
    print(f"{os.path.basename(path)}: kept {kept}, dropped {dropped}")
