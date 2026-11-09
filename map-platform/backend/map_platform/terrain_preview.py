"""Add 32 m hillshade to a local renderer tree with existing FME1 blocks.

Run with the backend's topography dependencies:
  python -m map_platform.terrain_preview DEM.tif RENDERER_DIRECTORY
The FMH1 sidecars are for developer SD images, outside the signed map format.
"""
from __future__ import annotations

import argparse
import struct
import zlib
from pathlib import Path

from .terrain import BLOCK, MAX_BLOCKS, validate_grid

STEP = 32
SIDE = BLOCK // STEP + 1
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


def write_preview_shade(dem: Path, renderer: Path) -> int:
    import numpy as np
    import rasterio
    from rasterio.transform import from_origin
    from rasterio.warp import Resampling, reproject

    # Only add shade to blocks that already have a validated elevation grid.
    blocks = sorted(renderer.glob("*/*.fme"))
    if not 0 < len(blocks) <= MAX_BLOCKS:
        raise ValueError("expected 1–256 FME1 blocks in the renderer directory")
    written = 0
    with rasterio.open(dem) as src:
        for path in blocks:
            bx, by = validate_grid(path.read_bytes())
            height = np.full((SIDE + 2, SIDE + 2), np.nan, dtype=np.float32)
            # Pixel centres are global 32 m nodes. Neighboring files sample the
            # same boundary and derivative halo, so the lighting has no seam.
            affine = from_origin(bx * BLOCK - 1.5 * STEP,
                                 (by + 1) * BLOCK + 1.5 * STEP, STEP, STEP)
            reproject(rasterio.band(src, 1), height, src_crs=src.crs,
                      dst_crs="EPSG:3857", dst_transform=affine, dst_nodata=np.nan,
                      resampling=Resampling.bilinear)
            shade = shade_from_halo(height[::-1], by)
            if np.any(shade != NO_SHADE):
                path.with_suffix(".fmh").write_bytes(encode_shade(bx, by, shade.tobytes()))
                written += 1
    return written


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dem", type=Path)
    parser.add_argument("renderer", type=Path)
    args = parser.parse_args()
    written = write_preview_shade(args.dem, args.renderer)
    if not written:
        parser.error("DEM has no coverage for the renderer blocks")
    print(f"Wrote {written} fine hillshade blocks")


if __name__ == "__main__":
    main()
