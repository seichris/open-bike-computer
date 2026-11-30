"""Add 32 m hillshade to a local renderer tree with existing FME1 blocks.

Run with the backend's topography dependencies:
  python -m map_platform.terrain_preview DEM.tif RENDERER_DIRECTORY
This command writes loose FMH1 sidecars for developer SD images.
"""
from __future__ import annotations

import argparse
from pathlib import Path

from .fine_hillshade import NO_SHADE, SIDE, STEP, encode_shade, shade_from_halo
from .terrain import BLOCK, MAX_BLOCKS, validate_grid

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
