"""Fine shade plane for a same-coordinate FME1 terrain block."""
from __future__ import annotations

import base64
import struct
import zlib

from .terrain import BLOCK, sample_block_halo, validate_grid

ALGORITHM = "hillshade-grid-32m-horn-nw45-v1"
READER_FEATURE = "fine-hillshade"

STEP = 32
SIDE = BLOCK // STEP + 1
WIRE_BYTES = 16 + SIDE * SIDE
BASE64_BYTES = ((WIRE_BYTES + 2) // 3) * 4
NO_SHADE = 255


def encode_shade(bx: int, by: int, shade: bytes) -> bytes:
    if not (-4892 <= bx <= 4891 and -4892 <= by <= 4891) or len(shade) != SIDE * SIDE:
        raise ValueError("invalid fine hillshade grid")
    return b"FMH1" + struct.pack("<iiI", bx, by, zlib.crc32(shade)) + shade


def shade_from_halo(height, by: int):
    """Horn illumination from NW at 45 degrees, in south-to-north row order."""
    import numpy as np

    if height.shape != (SIDE + 2, SIDE + 2):
        raise ValueError("fine hillshade requires a one-sample halo")
    latitude = np.arctan(np.sinh((by * BLOCK + np.arange(SIDE) * STEP) / 6378137))
    spacing = 8 * STEP * np.cos(latitude)[:, None]
    gx = ((height[:-2, 2:] + 2 * height[1:-1, 2:] + height[2:, 2:])
          - (height[:-2, :-2] + 2 * height[1:-1, :-2] + height[2:, :-2])) / spacing
    gy = ((height[2:, :-2] + 2 * height[2:, 1:-1] + height[2:, 2:])
          - (height[:-2, :-2] + 2 * height[:-2, 1:-1] + height[:-2, 2:])) / spacing
    valid = np.isfinite(gx) & np.isfinite(gy) & np.isfinite(height[1:-1, 1:-1])
    out = np.full((SIDE, SIDE), NO_SHADE, dtype=np.uint8)
    shade = (gx[valid] * .5 - gy[valid] * .5 + np.sqrt(.5)) / np.sqrt(1 + gx[valid] ** 2 + gy[valid] ** 2)
    out[valid] = np.rint(np.clip(shade, 0, 1) * 254).astype(np.uint8)
    return out


def validate_shade(data: bytes) -> tuple[int, int]:
    if len(data) != WIRE_BYTES or data[:4] != b"FMH1":
        raise ValueError("invalid fine hillshade grid header or length")
    bx, by, crc = struct.unpack_from("<iiI", data, 4)
    if not (-4892 <= bx <= 4891 and -4892 <= by <= 4891):
        raise ValueError("fine hillshade grid outside Mercator world")
    if zlib.crc32(data[16:]) != crc:
        raise ValueError("fine hillshade grid CRC mismatch")
    return bx, by


def grids_from_terrain(mosaic, grid, terrain_grids, cancel):
    for encoded in terrain_grids:
        cancel()
        bx, by = validate_grid(base64.b64decode(encoded, validate=True))
        height = sample_block_halo(mosaic, grid, bx, by, STEP, SIDE)
        yield base64.b64encode(encode_shade(bx, by, shade_from_halo(height, by).tobytes())).decode("ascii")


def clip_shade(data: bytes, region, cancel) -> bytes:
    import numpy as np
    from shapely import intersects_xy

    bx, by = validate_shade(data)
    values = np.frombuffer(data[16:], dtype=np.uint8).reshape(SIDE, SIDE).copy()
    xs = bx * BLOCK + np.arange(SIDE) * STEP
    for y, row in enumerate(values):
        cancel()
        row[~intersects_xy(region.context, xs, by * BLOCK + y * STEP)] = NO_SHADE
    return encode_shade(bx, by, values.tobytes())
