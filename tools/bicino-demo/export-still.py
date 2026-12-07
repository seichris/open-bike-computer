import importlib.util
from pathlib import Path
import re
import serial
import struct
import subprocess
import sys
import time
import zlib

def module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    value = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(value)
    return value

if len(sys.argv) != 4 or not re.fullmatch(r"[a-f0-9]{40}", sys.argv[2]):
    raise SystemExit("Usage: export-still.py RUN_DIRECTORY FIRMWARE_COMMIT USB_SERIAL")
r = Path(__file__).parent
take = Path(sys.argv[1])
expected_commit = sys.argv[2].encode()
wire = module('wire', r / 'record-panel.py')
encoder = module('encoder', r / 'encode-panel.py')
boot = (take / 'board.log').read_bytes()
assert re.search(rb'BOOT_META .*git=' + expected_commit + b' ', boot)
match = re.search(rb'BCVIDEO SD_DONE path=/sdcard/(BV[0-9A-F]{6}\.BCV) offered=(\d+)', boot)
assert match and b'BCLOSS slot=0 ring=0 literal=0' in boot
recording, count = match[1], int(match[2])
assert 1 <= count <= 35
path = wire.find_port(sys.argv[3])
if not path:
    raise RuntimeError('Bicino One is absent on USB')
frames = {}
lines = bytearray()
log_done = False
last_uptime = 0
with serial.Serial(baudrate=115200, timeout=.02, write_timeout=1) as port:
    port.dtr = False
    port.rts = False
    port.port = path
    port.open()

    def logs(data):
        global log_done
        lines.extend(data)
        for index in iter(lambda: lines.find(b'\n'), -1):
            line = bytes(lines[:index]).strip()
            del lines[:index+1]
            if line.startswith(b'BCVIDEO ERROR '):
                raise RuntimeError(line.decode('ascii', 'replace'))
            match = re.search(rb'BCVIDEO DONE sent=(\d+)', line)
            if match:
                if int(match[1]) != len(frames) or len(frames) != count:
                    raise RuntimeError('Incomplete screen recording export')
                log_done = True

    def frame(packet, serial_seq):
        global last_uptime
        magic, size, seq, shown, checksum, base = wire.HEADER.unpack_from(packet)
        pixels = packet[wire.HEADER.size:]
        assert magic == b'BCV3' and seq == serial_seq == len(frames) + 1
        assert size == len(pixels) and zlib.crc32(pixels) == checksum and shown > last_uptime
        frames[seq] = encoder.decode(pixels, frames.get(base))
        last_uptime = shown

    def acknowledge(seq, offset):
        port.write(struct.pack('<BII', 0xa1, seq, offset))

    stream = wire.Stream(logs, frame, acknowledge)
    port.write(b'\nBCVIDEO EXPORT ' + recording + b'\n')
    end = time.monotonic() + 65
    while time.monotonic() < end and not log_done:
        data = port.read(max(1, min(16384, port.in_waiting)))
        if data:
            stream.feed(data)
        else:
            stream.finish_text()
assert log_done and len(frames) == count, f'Verified {len(frames)} packets, expected {count}; firmware confirmed export: {log_done}'
subprocess.run(['ffmpeg', '-v', 'error', '-nostdin', '-y', '-f', 'rawvideo', '-pixel_format',
                'rgb565le', '-video_size', '466x466', '-i', 'pipe:0', '-vf', 'transpose=cclock',
                '-frames:v', '1', str(take / 'standalone.png')], input=frames[count], check=True)
print(f'Verified {count} LCD frames from {recording.decode()}.')
