from contextlib import ExitStack
import importlib.util
import json
from pathlib import Path
import re
import struct
import sys
import time
import zlib

import serial

spec = importlib.util.spec_from_file_location(
    "wire", Path(__file__).with_name("record-panel.py"))
wire = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wire)
if len(sys.argv) != 4:
    raise SystemExit("Usage: capture.py RUN_DIRECTORY FIRMWARE_COMMIT USB_SERIAL")
run = Path(sys.argv[1])
expected = sys.argv[2].encode()
actual = wire.find_port(sys.argv[3])
if not actual:
    raise RuntimeError("Bicino One is missing")
current = None
capture = None
tally = None
stats = None
boot_verified = False
buffer = bytearray()
pending_loss = None

with ExitStack() as stack:
    log = stack.enter_context((run / "board.log").open("wb"))
    port = stack.enter_context(serial.Serial(baudrate=115200, timeout=0.01, write_timeout=1))
    port.dtr = False
    port.rts = False
    port.port = actual
    port.open()
    port.rts = True
    time.sleep(0.25)
    port.rts = False

    def finalize():
        global current, capture, stats, tally
        name, offered, recorded, byte_count = tally
        if (stats["count"], stats["bytes"], stats["last_seq"]) != (recorded, byte_count, offered):
            # A dropped last scanout leaves no packet for that sequence.
            if (stats["count"], stats["bytes"]) != (recorded, byte_count):
                raise RuntimeError(f"Incomplete export for {name}: {stats}")
        capture.close()
        (current / "export.json").write_text(json.dumps({
            **stats, "offered": offered, "recorded": recorded,
        }, indent=2))
        current = None
        capture = None

    def on_log(data):
        global boot_verified, pending_loss
        buffer.extend(data)
        while (end := buffer.find(b"\n")) >= 0:
            line = bytes(buffer[:end]).strip()
            del buffer[:end+1]
            log.write(line + b"\n")
            log.flush()
            if b"BOOT_META " in line:
                if boot_verified or b"git=" + expected + b" " not in line:
                    raise RuntimeError("Unexpected Bicino One reboot or firmware identity")
                boot_verified = True
            if boot_verified and re.search(rb"BOOT_STAGE .*event=ready", line):
                (run / "board-ready").touch()
            if line.startswith(b"BCVIDEO READY ") and current is not None:
                match = re.search(rb"uptimeMs=(\d+)", line)
                if match:
                    offset = time.time() * 1000 - int(match[1])
                    (current / "clock.json").write_text(json.dumps([offset]))
                (current / "recording").touch()
            recording_name = re.search(rb"BCVIDEO SD_DONE path=\S*/(BV[0-9A-F]{6}\.BCV) offered=(\d+)", line)
            if recording_name and current is not None:
                (current / "sd-closed").touch()
            match = re.search(rb"BCVIDEO SD_DONE path=\S*/(BV[0-9A-F]{6}\.BCV) offered=(\d+) recorded=(\d+) bytes=(\d+)", line)
            if match and current is not None:
                (current / "sd.json").write_text(json.dumps([match[1].decode(), *map(int, match.groups()[1:])]))
                pending_loss = current
            if pending_loss is not None and line.startswith(b"BCLOSS "):
                (pending_loss / "capture-loss.txt").write_bytes(line + b"\n")
                pending_loss = None
            if line.startswith(b"BCVIDEO ERROR ") and current is not None:
                (current / "error.txt").write_bytes(line + b"\n")
            if capture is not None and line.startswith(b"BCVIDEO DONE "):
                match = re.search(rb"sent=(\d+)", line)
                if not match or int(match[1]) != stats["count"]:
                    raise RuntimeError("Bicino One export count disagreed with the captured stream")
                finalize()
        if len(buffer) > 16384:
            del buffer[:-4096]

    def on_frame(packet, seq):
        if capture is None:
            return
        magic, size, order, shown, checksum, base = wire.HEADER.unpack_from(packet)
        data = packet[wire.HEADER.size:]
        assert magic == b"BCV3" and order == seq and size == len(data)
        assert zlib.crc32(data) == checksum and order > stats["last_seq"] and shown > stats["last_ms"]
        capture.write(wire.STAMP.pack(time.time_ns()))
        capture.write(packet)
        stats["count"] += 1
        stats["bytes"] += len(packet)
        stats["last_ms"] = shown
        stats["last_seq"] = order
        stats["first_ms"] = stats.get("first_ms", shown)

    def ack(seq, offset):
        if capture is not None:
            port.write(struct.pack("<BII", 0xa1, seq, offset))

    stream = wire.Stream(on_log, on_frame, ack)
    command = run / "command.json"
    end = time.monotonic() + 1150
    verified_since = None
    while time.monotonic() < end and not (run / "stop-board").exists():
        if command.is_file():
            action, clip = json.loads(command.read_bytes())
            command.unlink()
            if not boot_verified:
                raise RuntimeError("A command arrived before the exact build was verified")
            current = run / clip
            current.mkdir(exist_ok=True)
            if action == "start":
                port.write(b"\nBCVIDEO START\n")
            elif action == "stop":
                port.write(b"\xa2")
            elif action == "export":
                tally = json.loads((current / "sd.json").read_bytes())
                assert re.fullmatch(r"BV[0-9A-F]{6}\.BCV", tally[0])
                capture = (current / "panel.bcv").open("wb")
                stats = {"count": 0, "bytes": 0, "last_seq": 0, "last_ms": 0}
                verified_since = None
                stream.sequence = None
                port.write(f"\nBCVIDEO EXPORT {tally[0]}\n".encode())
            else:
                raise ValueError(action)
        incoming = port.read(max(1, min(16384, port.in_waiting)))
        if incoming:
            stream.feed(incoming)
        else:
            stream.finish_text()
        if capture is not None and (stats["count"], stats["bytes"]) == (tally[2], tally[3]):
            if verified_since is None:
                verified_since = time.monotonic()
            elif time.monotonic() > verified_since + 2:
                finalize()
