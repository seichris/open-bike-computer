#!/usr/bin/env python3
"""Encode the recorded panel scanouts in their device-clock order."""
import hashlib
import json
from pathlib import Path
import re
import statistics
import struct
import subprocess
import sys
import zlib

HEADER = struct.Struct("<Q4sIIIII")
FPS = 30
WIDTH = HEIGHT = 466
MAX_PAYLOAD = (466 * 466 + (466 * 466 + 16383) // 16384) * 2


def packets(path):
    with path.open("rb") as source:
        while header := source.read(HEADER.size):
            arrived, magic, size, order, shown, checksum, base = HEADER.unpack(header)
            if magic != b"BCV3" or not 0 < size <= MAX_PAYLOAD:
                raise ValueError("Invalid live panel stream")
            payload = source.read(size)
            if len(payload) != size or zlib.crc32(payload) != checksum:
                raise ValueError("Invalid live panel payload")
            yield arrived / 1e6, order, shown, base, payload


def decode(payload, previous):
    count = WIDTH * HEIGHT * 2
    pixels = bytearray(previous) if previous is not None else bytearray(count)
    source = memoryview(payload)
    value = struct.Struct("<H")
    offset = 0
    target = 0
    while offset < len(source):
        word, = value.unpack_from(source, offset)
        offset += value.size
        width = ((word & 0x3fff) + 1) * value.size
        end = target + width
        operation = word >> 14
        if end > count or operation == 3:
            raise ValueError("Invalid display run")
        if operation == 0:
            if previous is None:
                raise ValueError("Display stream started with a delta")
        elif operation == 1:
            if offset + value.size > len(source):
                raise ValueError("Truncated repeated pixel")
            pixels[target:end] = bytes(source[offset:offset+value.size]) * (width // value.size)
            offset += value.size
        elif operation == 2:
            if offset + width > len(source):
                raise ValueError("Truncated literal pixels")
            pixels[target:end] = source[offset:offset+width]
            offset += width
        target = end
    if target != count:
        raise ValueError("Display packet left pixels unrecorded")
    return pixels


def ride_times(progress_file):
    log = progress_file.read_text()
    values = []
    for event in ("started", "ended"):
        match = re.search(rf"^Panel video ride {event} ms=(\d+)$", log, re.M)
        if not match:
            raise ValueError(f"Missing ride {event} timestamp")
        values.append(int(match[1]))
    return values


def encode(directory, output):
    path = directory / "panel.bcv"
    start, end = ride_times(directory / "progress.txt")
    arrivals = [(arrived, order, shown) for arrived, order, shown, _, _ in packets(path)]
    offset = min(json.loads((directory / "clock.json").read_text()))
    requested_duration_ms = 30000
    first_time = max(arrivals[0][2], min(start - offset, arrivals[-1][2] - requested_duration_ms))
    last_time = first_time + requested_duration_ms
    if arrivals[-1][2] < last_time:
        raise ValueError("The panel recording is shorter than 30 seconds")
    enc = [
        "ffmpeg", "-hide_banner", "-loglevel", "error", "-nostdin", "-y",
        "-f", "rawvideo", "-pixel_format", "rgb565le", "-video_size", f"{WIDTH}x{HEIGHT}",
        "-framerate", str(FPS), "-i", "pipe:0",
        "-vf", "transpose=cclock,format=yuv420p",
        "-c:v", "libx264", "-preset", "fast", "-crf", "15", "-movflags", "+faststart",
        str(output),
    ]
    previous = None
    decoded_frames = {}
    next_slot = 0
    native_frames = 0
    native_hashes = set()
    gaps = []
    previous_shown = None
    native_slots = []
    with subprocess.Popen(enc, stdin=subprocess.PIPE) as encoder:
        assert encoder.stdin is not None
        for _, sequence, shown, base, payload in packets(path):
            if previous is not None:
                while next_slot < FPS * 30 and first_time + next_slot * (1000 / FPS) < min(shown, last_time):
                    encoder.stdin.write(previous)
                    next_slot += 1
            if shown >= last_time:
                break
            if base != 0 and base not in decoded_frames:
                raise ValueError(f"Panel frame {sequence} referenced missing frame {base}")
            previous = decode(payload, decoded_frames.get(base))
            decoded_frames[sequence] = previous
            if shown >= first_time:
                native_frames += 1
                native_slots.append(sequence)
                native_hashes.add(hashlib.blake2s(previous).hexdigest())
                if previous_shown is not None:
                    gaps.append(shown - previous_shown)
                previous_shown = shown
        encoder.stdin.close()
        if encoder.wait() != 0:
            raise RuntimeError("FFmpeg failed to encode the recorded scanouts.")
    if next_slot != FPS * 30:
        raise ValueError(f"Expected exactly 900 video frames, got {next_slot}")
    report = {
        "duration_s": next_slot / FPS,
        "native_frames": native_frames,
        "distinct_native_frames": len(native_hashes),
        "native_capture_fps": native_frames / (next_slot / FPS),
        "median_native_frame_interval_ms": statistics.median(gaps),
        "max_native_frame_interval_ms": max(gaps),
        "missed_flushes_within_clip": native_slots[-1] - native_slots[0] + 1 - len(native_slots),
        "output_fps": FPS,
        "playback_speed": 1,
    }
    (directory / "video-stats.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report), flush=True)
    if len(native_hashes) < 20:
        raise ValueError("The physical display did not deliver enough visibly distinct frames.")


if __name__ == "__main__":
    encode(Path(sys.argv[1]), Path(sys.argv[2]))
