#!/usr/bin/env python3
"""Collect timestamped RGB565 records from a Bicino's native USB CDC stream."""
from pathlib import Path
import json
import re
import struct
import sys
import time
import zlib

import serial
from serial.tools.list_ports import comports

MAGIC = b"BCS3"
CHUNK = struct.Struct("<4sIIIII")
HEADER = struct.Struct("<4sIIIII")
STAMP = struct.Struct("<Q")
SLICE = 2048
MAX_PACKET = HEADER.size + (466 * 466 + (466 * 466 + 16383) // 16384) * 2


class Stream:
    def __init__(self, on_log, on_frame, acknowledge):
        self.on_log = on_log
        self.on_frame = on_frame
        self.acknowledge = acknowledge
        self.buffer = bytearray()
        self.chunks = bytearray()
        self.sequence = None

    def feed(self, data):
        self.buffer.extend(data)
        while self.buffer:
            start = self.buffer.find(MAGIC)
            if start < 0:
                end = max(0, len(self.buffer) - (len(MAGIC) - 1))
                self.on_log(self.buffer[:end])
                del self.buffer[:end]
                break
            if start:
                self.on_log(self.buffer[:start])
                del self.buffer[:start]
            if len(self.buffer) < CHUNK.size:
                break
            _, sequence, offset, total, size, checksum = CHUNK.unpack_from(self.buffer)
            if not (
                HEADER.size < total <= MAX_PACKET
                and offset < total and offset % SLICE == 0
                and size == min(SLICE, total - offset)
            ):
                del self.buffer[0]
                continue
            span = CHUNK.size + size
            if len(self.buffer) < span:
                break
            payload = self.buffer[CHUNK.size:span]
            if zlib.crc32(payload) != checksum:
                # A short serial write can be followed by a complete retry.
                del self.buffer[0]
                continue
            del self.buffer[:span]
            self.acknowledge(sequence, offset)
            if sequence != self.sequence:
                if offset != 0:
                    continue
                self.sequence = sequence
                self.chunks.clear()
            if offset != len(self.chunks):
                continue
            self.chunks.extend(payload)
            if len(self.chunks) == total:
                self.on_frame(bytes(self.chunks), sequence)

    def finish_text(self):
        if 0 < len(self.buffer) < len(MAGIC) and not MAGIC.startswith(self.buffer):
            self.on_log(self.buffer)
            self.buffer.clear()


def find_port(board):
    return next((entry.device for entry in comports()
                 if (entry.serial_number or "").casefold() == board.casefold()), None)


def record(board, directory, commit, mode):
    elapsed_limit = time.monotonic() + 440
    actual = find_port(board)
    if not actual:
        raise RuntimeError("Bicino One's USB port is missing.")
    with (serial.Serial(baudrate=115200, timeout=0.005, write_timeout=1) as port,
          (directory / "panel.bcv").open("wb") as capture,
          (directory / "device.log").open("wb") as log,
          (directory / "usb-wire.bin").open("wb") as wire):
        port.dtr = False
        port.rts = False
        port.port = actual
        port.open()
        port.rts = True
        time.sleep(0.25)
        port.rts = False
        text = bytearray()
        boot_commit = False
        started = False
        ready = False
        stopped = False
        exporting = False
        count = 0
        file_bytes = 0
        final_received_at = None
        clock_offsets = []
        previous_sequence = 0
        previous_time = 0

        def consume_log(data):
            nonlocal boot_commit, ready
            text.extend(data)
            pos = text.find(b"\n")
            while pos >= 0:
                line = bytes(text[:pos]).strip()
                del text[:pos + 1]
                log.write(line + b"\n")
                log.flush()
                if b"BOOT_META " in line:
                    if ready:
                        raise RuntimeError("Bicino One rebooted during the recording.")
                    boot_commit = f"git={commit} ".encode() in line
                if boot_commit and re.search(rb"BOOT_STAGE .*event=ready", line):
                    (directory / "boot-verified").touch()
                if started and boot_commit and b"BCVIDEO READY " in line:
                    uptime = re.search(rb"uptimeMs=(\d+)", line)
                    if not uptime:
                        raise ValueError("Missing device start clock.")
                    clock_offsets.append(time.time_ns() / 1e6 - int(uptime[1]))
                    ready = True
                    (directory / "capture-ready").touch()
                if started and b"BCVIDEO ERROR " in line:
                    raise RuntimeError(line.decode(errors="replace"))
                if ready and (line.startswith(b"BCVIDEO SD_DONE ") or
                              re.search(rb"\bbytes=\d+ peakEncodeUs=\d+ peakWriteUs=\d+ uptimeMs=\d+$", line)):
                    uptime = re.search(rb"(?:uptime)?Ms=(\d+)$", line)
                    if uptime:
                        clock_offsets.append(time.time_ns() / 1e6 - int(uptime[1]))
                    (directory / "clock.json").write_text(json.dumps(clock_offsets))
                    (directory / "device-sd-tally").write_bytes(line + b"\n")
                if exporting and line.startswith(b"BCVIDEO DONE "):
                    (directory / "device-tally").write_bytes(line + b"\n")
                pos = text.find(b"\n")
            if len(text) > 16384:
                del text[:-4096]

        def consume_frame(packet, outer_sequence):
            nonlocal previous_sequence, previous_time, count, file_bytes
            if not exporting:
                return
            magic, size, sequence, shown_at, checksum, base = HEADER.unpack_from(packet)
            payload = packet[HEADER.size:]
            if (magic != b"BCV3" or size != len(payload) or base >= sequence
                    or sequence != outer_sequence or zlib.crc32(payload) != checksum):
                raise ValueError("Panel frame identity or checksum mismatch.")
            if sequence <= previous_sequence or shown_at <= previous_time:
                raise ValueError("Panel frame sequence or clock ran backward.")
            capture.write(STAMP.pack(time.time_ns()))
            capture.write(packet)
            capture.flush()
            previous_sequence = sequence
            previous_time = shown_at
            count += 1
            file_bytes += len(packet)
            if count == 1:
                (directory / "first-video-frame").touch()

        def acknowledge(sequence, offset):
            if exporting:
                port.write(struct.pack("<BII", 0xa1, sequence, offset))

        stream = Stream(consume_log, consume_frame, acknowledge)
        while time.monotonic() < elapsed_limit:
            if (directory / "start-capture").exists() and not started:
                command = {
                    "full": b"BCVIDEO START",
                    "arrow": b"BCVIDEO START PARTIAL",
                    "follow": b"BCVIDEO START FOLLOW",
                }[mode]
                port.write(b"\n" + command + b"\n")
                started = True
            if (directory / "stop-capture").exists() and not stopped:
                port.write(b"\xa2")
                stopped = True
            if (directory / "export-capture").exists() and not exporting:
                port.write(b"\nBCVIDEO EXPORT\n")
                exporting = True
            data = port.read(max(1, min(16384, port.in_waiting)))
            if data:
                wire.write(data)
                wire.flush()
                stream.feed(data)
            else:
                stream.finish_text()
            if (directory / "device-tally").exists():
                break
            if exporting and count and (directory / "device-sd-tally").exists():
                tally = (directory / "device-sd-tally").read_text()
                counts = re.search(r"offered=(\d+) recorded=(\d+) bytes=(\d+) peakEncodeUs=", tally)
                if not counts:
                    tail = (directory / "device.log").read_text(errors="replace")
                    frames = re.search(r"^PANELWIN mode=follow full=(\d+)", tail, re.M)
                    size = re.search(r"\bbytes=(\d+) peakEncodeUs=", tally)
                    if frames and size and re.search(r"^BCLOSS slot=0 ring=0 literal=0", tail, re.M):
                        counts = (frames[1], frames[1], size[1])
                else:
                    counts = counts.groups()
                if counts:
                    if (previous_sequence, count, file_bytes) == tuple(map(int, counts)):
                        # Both exact counts and every packet CRC match the finalized
                        # SD file. Give the optional final USB text line a moment.
                        if not final_received_at:
                            final_received_at = time.monotonic()
                        elif time.monotonic() - final_received_at >= 2:
                            (directory / "device-tally").write_text(f"Verified SD export count, sent={count}\n")
                            break
        if not (directory / "device-tally").exists() or count < 2:
            raise RuntimeError(f"USB panel capture did not finish cleanly ({count} frames).")
        tally = (directory / "device-sd-tally").read_text()
        written = re.search(r"recorded=(\d+) ", tally)
        written_bytes = re.search(r"bytes=(\d+) peakEncodeUs=", tally)
        exported = re.search(r"sent=(\d+)\s*$", (directory / "device-tally").read_text())
        if not exported or int(exported[1]) != count:
            raise ValueError("USB export did not reproduce the finalized SD recording.")
        if written and int(written[1]) != count:
            raise ValueError("USB export count differs from the SD recording.")
        if written_bytes and int(written_bytes[1]) != file_bytes:
            raise ValueError("USB export byte count differs from the SD recording.")
        if not written_bytes:
            print("SD byte tally was truncated over USB; verified export count and packet CRCs.", flush=True)
        print(f"Verified all {count} native frames ({file_bytes} bytes) exported from microSD.", flush=True)


if __name__ == "__main__":
    record(sys.argv[1], Path(sys.argv[2]), sys.argv[3], sys.argv[4])
