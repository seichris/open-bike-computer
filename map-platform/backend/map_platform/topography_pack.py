"""Assemble development FMB5/companion pairs without modifying vector inputs.

No signing, catalog publication or production source approval happens here.
The output receipt is written last; incomplete output is never a ready pack.
"""
from __future__ import annotations

import hashlib
import base64
from .terrain import validate_grid, clip_grid, prepare_selection, ALGORITHM
import os
import re
import struct
import tempfile
from pathlib import Path
from typing import Callable

from .map_artifact_validation import validate_fma1, validate_fmb5, validate_fmb6, validate_fmd1
from .reuse import MapBlock, block_from_pack_path
from .topography_artifacts import (
    TOPOGRAPHY_PROFILE_VERSION, ContourSection, empty_fmb5, upgrade_fmb4,
    empty_fmb6, replace_fmb6_contours,
)
from .topography_cache import _sync_directory
from .topography_companion import write_companion
from .topography_geometry import CompiledTopography, MAX_BLOCKS
from .topography_pipeline import canonical_bytes


def assemble_topographic_pack(vector_root: Path, output: Path, map_id: str,
                              compiled: CompiledTopography, sample: dict, attribution: bytes,
                              *, cancel: Callable[[], None] = lambda: None,
                              renderer_format_version: int = 4,
                              output_blocks: set[tuple[int, int]] | None = None) -> dict:
    if type(renderer_format_version) is not int or renderer_format_version not in {4, 5}:
        raise ValueError("unsupported contour map target")
    combined = renderer_format_version == 5
    if output_blocks is not None and (not combined or not output_blocks):
        raise ValueError("output blocks require a nonempty combined POI target")
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", map_id):
        raise ValueError("invalid topographic map ID")
    if output.exists() or output.is_symlink():
        raise FileExistsError(output)
    if not 1 <= len(attribution) <= 256 * 1024:
        raise ValueError("complete source notices are required and bounded")
    attribution.decode("utf-8", errors="strict")
    # The caller supplies the exact contributing-source notices. Their digest
    # binds both output outcomes; a digest alone is not legal approval.
    sample_sha = hashlib.sha256(canonical_bytes(sample)).hexdigest()
    if sample_sha != compiled.sample_sha256:
        raise ValueError("compiled contours do not belong to this source sample")
    source = vector_root / "VECTMAP" / map_id
    if source.is_symlink() or not source.is_dir():
        raise ValueError("vector input map folder is missing")
    font = source / "assets/street-labels.fma"
    if font.is_symlink() or not font.is_file():
        raise ValueError("vector input label font is missing")
    profile = validate_fma1(font)
    blocks = {}
    for path in sorted(source.rglob("*.fmb")):
        cancel()
        relative_parts = path.relative_to(vector_root).parts
        if path.is_symlink() or any(vector_root.joinpath(*relative_parts[:index]).is_symlink() for index in range(len(relative_parts))):
            raise ValueError("vector input must not contain symlinks")
        key = block_from_pack_path(path.relative_to(vector_root).as_posix())
        if key is None or (key.x, key.y) in blocks:
            raise ValueError("invalid or duplicate vector block path")
        blocks[key.x, key.y] = path
    if output_blocks is not None and not set(blocks).issubset(output_blocks):
        raise ValueError("vector blocks lie outside the target-5 output blocks")
    # FMD1 building pages travel unchanged beside their block (the block's own
    # building section is then empty); contours never touch them.
    building_pages = {}
    for path in sorted(source.rglob("*.fmd")):
        cancel()
        if path.is_symlink():
            raise ValueError("vector input must not contain symlinks")
        key = block_from_pack_path(path.relative_to(vector_root).as_posix())
        if key is None or (key.x, key.y) not in blocks or (key.x, key.y) in building_pages:
            raise ValueError("building pages have no unique vector block")
        building_pages[key.x, key.y] = path
    terrain_grids = {}
    terrain_keys = set()
    encoded_grids = sample.get("terrainGrids", [])
    if not isinstance(encoded_grids, list) or len(encoded_grids) > MAX_BLOCKS:
        raise ValueError("terrain grid count exceeds bound")
    if encoded_grids and sample.get("terrainAlgorithm") != ALGORITHM:
        raise ValueError("unsupported terrain algorithm")
    terrain_selection = prepare_selection(compiled.terrain_selection) if compiled.terrain_selection else None
    for encoded in encoded_grids:
        cancel()
        if not isinstance(encoded, str) or len(encoded) > 6000:
            raise ValueError("terrain grid encoding exceeds bound")
        data = base64.b64decode(encoded, validate=True)
        key = validate_grid(data)
        if key in terrain_keys:
            raise ValueError("duplicate terrain grid")
        terrain_keys.add(key)
        clipped = clip_grid(data, terrain_selection, cancel) if terrain_selection is not None else data
        if any(height != -32768 for height, _, _ in struct.iter_unpack("<hBB", clipped[16:])):
            terrain_grids[key] = clipped
    fine_shade = {}
    if "hillshadeGrids" in sample or "hillshadeAlgorithm" in sample:
        from .fine_hillshade import ALGORITHM as SHADE_ALGORITHM, BASE64_BYTES, clip_shade, validate_shade
        encoded_shades = sample.get("hillshadeGrids")
        if (combined or sample.get("hillshadeAlgorithm") != SHADE_ALGORITHM
                or not isinstance(encoded_shades, list) or len(encoded_shades) > MAX_BLOCKS):
            raise ValueError("unsupported fine hillshade grids")
        shade_keys = set()
        for encoded in encoded_shades:
            cancel()
            if not isinstance(encoded, str) or len(encoded) > BASE64_BYTES:
                raise ValueError("fine hillshade grid encoding exceeds bound")
            data = base64.b64decode(encoded, validate=True)
            key = validate_shade(data)
            if key in shade_keys or key not in terrain_keys:
                raise ValueError("fine hillshade requires a unique matching terrain grid")
            shade_keys.add(key)
            if key not in terrain_grids:
                continue
            fine_shade[key] = clip_shade(data, terrain_selection, cancel) if terrain_selection is not None else data
        # Every shipped terrain block carries its shade plane. An area with no
        # valid terrain node (offshore, a DEM void) ships neither, as with
        # profile 1; readers derive fine-hillshade from the .fmh files.
        if fine_shade.keys() != terrain_grids.keys():
            raise ValueError("fine hillshade requires terrain coverage")
    # Device coverage is clipped by the same selection as vector/contour data.
    keys = sorted(set(blocks) | set(compiled.sections) | set(terrain_grids))
    if output_blocks is not None:
        # Signed Nearby coverage bounds every device block. Contours beyond it
        # remain only in the iPhone companion; terrain grids follow ``keys``.
        keys = [key for key in keys if key in output_blocks]
    if not keys or len(keys) > MAX_BLOCKS:
        raise ValueError("topographic map exceeds block budget or has no device coverage")
    empty = ContourSection(sample["minorIntervalM"], sample["indexIntervalM"], ())
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="topography-pack-", dir=output.parent) as tmp:
        staged = Path(tmp)
        device = staged / "device"
        font_output = device / "VECTMAP" / map_id / "assets/street-labels.fma"
        font_output.parent.mkdir(parents=True)
        font_output.write_bytes(font.read_bytes())
        files = []
        totals = {"recordCount": 0, "pointCount": 0, "buildingCount": 0}
        for bx, by in keys:
            cancel()
            section = compiled.sections.get((bx, by), empty)
            upgrade = replace_fmb6_contours if combined else upgrade_fmb4
            empty_block = empty_fmb6 if combined else empty_fmb5
            data = upgrade(blocks[bx, by], section) if (bx, by) in blocks else empty_block(profile.profile_fingerprint, section)
            block = MapBlock(bx, by)
            relative = f"VECTMAP/{map_id}/{block.folder_name}/{bx & 15}_{by & 15}.fmb"
            destination = device / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(data)
            if (bx, by) in terrain_grids:
                terrain_data = terrain_grids[bx, by]
                terrain_relative = relative[:-4] + ".fme"
                (device / terrain_relative).write_bytes(terrain_data)
                files.append({"path": terrain_relative, "bytes": len(terrain_data), "sha256": hashlib.sha256(terrain_data).hexdigest()})
            if (bx, by) in fine_shade:
                shade_data = fine_shade[bx, by]
                shade_relative = relative[:-4] + ".fmh"
                destination.with_suffix(".fmh").write_bytes(shade_data)
                files.append({"path": shade_relative, "bytes": len(shade_data),
                              "sha256": hashlib.sha256(shade_data).hexdigest()})
            if (bx, by) in building_pages:
                page_data = building_pages[bx, by].read_bytes()
                page_metadata = validate_fmd1(page_data)
                page_relative = relative[:-4] + ".fmd"
                (device / page_relative).write_bytes(page_data)
                files.append({"path": page_relative, "bytes": len(page_data),
                              "sha256": hashlib.sha256(page_data).hexdigest()})
                totals["buildingCount"] += page_metadata.building_records
            metadata = (validate_fmb6 if combined else validate_fmb5)(destination)
            if (metadata.profile_fingerprint != profile.profile_fingerprint
                    or metadata.maximum_glyph_id > profile.glyph_count
                    or metadata.maximum_language_id > profile.language_count):
                raise ValueError("topographic block/font identity differs")
            totals["recordCount"] += metadata.contour_records
            totals["pointCount"] += metadata.contour_points
            totals["buildingCount"] += metadata.building_records
            files.append({"path": relative, "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()})
        font_data = font_output.read_bytes()
        files.append({"path": font_output.relative_to(device).as_posix(), "bytes": len(font_data), "sha256": hashlib.sha256(font_data).hexdigest()})
        if combined:
            from .poi_index import build_index, index_path
            index_bytes = build_index(device, map_id, files, cancel=cancel)
            relative_index = index_path(map_id)
            (device / relative_index).write_bytes(index_bytes)
            files.append({"path": relative_index, "bytes": len(index_bytes), "sha256": hashlib.sha256(index_bytes).hexdigest()})
        notice_sha = hashlib.sha256(attribution).hexdigest()
        companion = staged / f"{map_id}.btopo"
        companion_metadata = write_companion(companion, compiled, map_id=map_id,
                                            source_policy_sha256=sample["sourcePolicySha256"],
                                            attribution_sha256=notice_sha, bounds_e7=sample["boundsE7"], cancel=cancel, terrain_grids={k:v for k,v in terrain_grids.items() if k in keys} if "terrainGrids" in sample else None)
        (staged / "ATTRIBUTION.txt").write_bytes(attribution)
        receipt = {"schemaVersion": 1, "kind": "bicino-topography-development-pair-v1", "productionEligible": False,
                   "mapId": map_id, "rendererFormatVersion": renderer_format_version, "blockFormatVersion": renderer_format_version + 1,
                   "profileVersion": TOPOGRAPHY_PROFILE_VERSION, "sourcePolicySha256": sample["sourcePolicySha256"],
                   "sampleSha256": sample_sha, "selectionSha256": compiled.selection_sha256,
                   "intermediateSha256": compiled.intermediate_sha256, "attributionSha256": notice_sha,
                   "qualityMode": sample["qualityMode"], "minorIntervalM": empty.minor_interval_m,
                   "indexIntervalM": empty.index_interval_m, "noDataMillionths": sample["noDataMillionths"],
                   "surfaceModel": sample["surfaceModel"], "horizontalCrs": "EPSG:4326",
                   "verticalDatum": sample["verticalDatum"], "sourcePixels": sample["sourcePixels"],
                   "gridSize": sample["gridSize"], "sources": sample["sources"],
                   "inputs": sample["inputs"], **totals,
                   "files": sorted(files, key=lambda value: value["path"]),
                   "companion": {"format": "topography-ios-v1", "filename": companion.name,
                                 "bytes": companion.stat().st_size, "sha256": hashlib.sha256(companion.read_bytes()).hexdigest(),
                                 "tileCount": companion_metadata["tileCount"]}}
        cancel()
        # Reserve the destination exclusively, publish only new files, and put
        # the completion receipt last. Existing user output is never replaced.
        output.mkdir()
        for path in sorted(staged.rglob("*")):
            if path.is_file():
                destination = output / path.relative_to(staged)
                destination.parent.mkdir(parents=True, exist_ok=True)
                with path.open("rb") as file:
                    os.fsync(file.fileno())
                os.link(path, destination)
        for directory in sorted((p for p in output.rglob("*") if p.is_dir()), reverse=True):
            _sync_directory(directory)
        data = canonical_bytes(receipt)
        with (output / "topography-receipt.json").open("xb") as file:
            file.write(data)
            file.flush()
            os.fsync(file.fileno())
        _sync_directory(output)
        _sync_directory(output.parent)
    return receipt
