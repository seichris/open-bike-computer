#!/usr/bin/env python
from funcs import (
    BlockFeatureIndex,
    GenericGeometryError,
    clip_lines,
    clip_polygons_to_tile_budget,
    lat2y,
    lon2x,
    merge_geometry_diagnostics,
    order_areas_for_drawing,
    process_features,
    render_map,
    style_features,
)
from feature_types import get_type_id
from map_format import (
    MAX_BLOCK_BUILDINGS,
    MAX_BLOCK_FEATURES,
    MAX_BUILDING_POINTS,
    LIMIT_SUBTYPE_BLOCK_BYTES,
    MapFormatError,
    decode_building_section,
    encode_building_pages,
    encode_building_section,
    write_fmb,
)
from font_asset import FontPackBuilder
from label_pipeline import join_named_roads, normalize_preferred_languages, prepare_road_labels
from block_progress import BlockProgressReporter
from building_pipeline import (
    clip_buildings,
    fit_block_building_records,
    page_building_records,
    collect_building_features,
    load_relation_index,
    load_rules,
    prepare_buildings,
    projected_selection_geometry,
)
from relation_outers import lost_relation_outers, relation_outer_ways
from build_building_closure import output_bounds_e7
from building_source_index import BuildingSourceIndex, BuildingSourceIndexError
from building_calibration_cache import CalibrationCache, CalibrationCacheError, canonical_json
from building_block_cache import (
    BuildingBlockCache,
    BuildingBlockCacheError,
    load_building_block_cache_identity,
)
from poi_pipeline import (
    PoiPipelineError,
    load_poi_config,
    prepare_pois,
    records_by_block,
)
from concurrent.futures import ThreadPoolExecutor, as_completed
from itertools import product
from shapely import box
from shapely.strtree import STRtree
from shapely.geometry import shape
import argparse, hashlib, json, yaml
import os, sys, threading, time
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument("min_lon")
parser.add_argument("min_lat")
parser.add_argument("max_lon")
parser.add_argument("max_lat")
parser.add_argument("geojson_prefix")
parser.add_argument("map_folder", nargs="?", default="../maps/shanghai_v2")
parser.add_argument("--renderer-format", type=int, choices=(1, 2, 3, 5), default=1)
parser.add_argument("--preferred-language", action="append", default=[])
parser.add_argument("--international-fallback", default="en")
parser.add_argument("--selection-geometry")
parser.add_argument("--selection-buffer-m", type=float, default=0.0)
parser.add_argument(
    "--output-blocks",
    help="canonical target-5 output blocks, equal to the signed Nearby coverage",
)
parser.add_argument("--scope-plan")
parser.add_argument("--suppress-scope-marker", action="store_true")
parser.add_argument("--source-index-manifest")
parser.add_argument("--calibration-manifest")
parser.add_argument("--calibration-source-sha256")
parser.add_argument("--building-block-cache-root")
parser.add_argument("--building-block-cache-identity")
parser.add_argument("--building-block-workers", type=int, default=4)
parser.add_argument("--allow-dense-building-blocks", action="store_true")
parser.add_argument(
    "--building-pages",
    action="store_true",
    help="store a block over the standard building limits as FMD1 pages",
)
parser.add_argument(
    "--debug-image-dir",
    help="write explicitly requested block preview PNGs outside the map output",
)
parser.add_argument(
    "--debug-image-limit",
    type=int,
    help="maximum number of explicit block preview PNGs",
)
parser.add_argument(
    "--building-cache-only",
    action="store_true",
    help="fail on any cache miss instead of normalizing buildings",
)
args = parser.parse_args()

if not 1 <= args.building_block_workers <= 16:
    parser.error("--building-block-workers must be between 1 and 16")
if (args.building_block_cache_root is None) != (
    args.building_block_cache_identity is None
):
    parser.error("building block cache root and identity must be supplied together")
if args.building_cache_only and args.building_block_cache_identity is None:
    parser.error("cache-only assembly requires the building block cache")
if (args.debug_image_dir is None) != (args.debug_image_limit is None):
    parser.error("debug image directory and limit must be supplied together")
if args.debug_image_limit is not None and not 1 <= args.debug_image_limit <= 10000:
    parser.error("--debug-image-limit must be between 1 and 10000")
if args.allow_dense_building_blocks and args.renderer_format != 3:
    parser.error("--allow-dense-building-blocks requires renderer format 3")
if args.building_pages and args.renderer_format not in {3, 5}:
    parser.error("--building-pages requires a building renderer format (3 or 5)")
if args.output_blocks is not None and args.renderer_format != 5:
    parser.error("--output-blocks requires renderer format 5")

LINES_INPUT_FILE = "{}_lines.geojson".format(args.geojson_prefix)
POLYGONS_INPUT_FILE = "{}_polygons.geojson".format(args.geojson_prefix)
POINTS_INPUT_FILE = "{}_points.geojson".format(args.geojson_prefix)
RELATION_OUTERS_INPUT_FILE = "{}_relation_outers.geojson".format(args.geojson_prefix)
CONF_FEATURES = '../conf/conf_extract.yaml'
CONF_STYLES = '../conf/conf_styles.yaml'
CONF_POIS = '../conf/poi_categories.yaml'
MAP_FOLDER = args.map_folder
MAP_ROOT = Path(MAP_FOLDER).resolve(strict=False)
DEBUG_IMAGE_ROOT = (
    Path(args.debug_image_dir).resolve(strict=False)
    if args.debug_image_dir is not None
    else None
)
if DEBUG_IMAGE_ROOT is not None:
    try:
        DEBUG_IMAGE_ROOT.relative_to(MAP_ROOT)
    except ValueError:
        pass
    else:
        parser.error("--debug-image-dir must be outside the map output")

MAPBLOCK_SIZE_BITS = 12     # 4096 x 4096 coords (~meters) per block  
MAPFOLDER_SIZE_BITS = 4     # 16 x 16 map blocks per folder
BUILDING_SCOPE_POLICY_VERSION = 5
mapblock_mask  = pow( 2, MAPBLOCK_SIZE_BITS) - 1     # ...00000000111111111111
mapfolder_mask = pow( 2, MAPFOLDER_SIZE_BITS) - 1    # ...00001111
includes_buildings = args.renderer_format >= 3
includes_pois = args.renderer_format == 5


def building_failure_payload(code, message, diagnostic=None):
    payload = {
        "code": code,
        "message": str(message)[:1024],
    }
    if diagnostic is not None:
        payload["diagnostic"] = diagnostic
    return payload


def fail_building_preprocess(code, message, diagnostic=None):
    """Emit a machine-readable target-3 preflight failure before exiting.

    Scope-plan, relation-closure, and calibration validation happens before
    the normal building preparation try/except below.  Keep those failures on
    the same typed protocol so the coordinator can distinguish malformed
    inputs from worker/resource failures instead of reporting a generic
    ``building_chunk_execution_failed``.
    """

    print(
        "BUILDING_PREPROCESS_FAILURE:"
        + json.dumps(
            building_failure_payload(code, message, diagnostic),
            sort_keys=True,
            separators=(",", ":"),
        ),
        flush=True,
    )
    raise SystemExit(2)


def fail_generic_geometry(error):
    print(
        "GENERIC_GEOMETRY_FAILURE:"
        + json.dumps(
            {
                "code": getattr(error, "code", "generic_geometry_invalid"),
                "message": str(error)[:1024],
            },
            sort_keys=True,
            separators=(",", ":"),
        ),
        flush=True,
    )
    raise SystemExit(2)


def fail_poi(error):
    diagnostic = error.diagnostic() if isinstance(error, MapFormatError) else None
    print(
        "POI_FAILURE:"
        + json.dumps(
            building_failure_payload(
                getattr(error, "code", "poi_artifact_validation_failed"),
                error,
                diagnostic,
            ),
            sort_keys=True,
            separators=(",", ":"),
        ),
        flush=True,
    )
    raise SystemExit(2)


# Mirrors the signed Nearby coverage limit enforced by the backend and readers.
MAX_OUTPUT_BLOCKS = 1024


def load_output_blocks(path):
    """Return canonical target-5 output block origins in ascending (x, y) order."""
    with open(path, "rb") as source:
        document = json.load(source)
    if (
        not isinstance(document, dict)
        or set(document) != {"schemaVersion", "blockSizeMeters", "blocks"}
        or type(document["schemaVersion"]) is not int
        or document["schemaVersion"] != 1
        or type(document["blockSizeMeters"]) is not int
        or document["blockSizeMeters"] != 4096
        or not isinstance(document["blocks"], list)
        or not 1 <= len(document["blocks"]) <= MAX_OUTPUT_BLOCKS
    ):
        raise ValueError("target-5 output block set is invalid")
    positions = []
    previous = None
    for block in document["blocks"]:
        if (
            not isinstance(block, list)
            or len(block) != 2
            or any(type(value) is not int for value in block)
            or (previous is not None and tuple(block) <= previous)
        ):
            raise ValueError("target-5 output blocks are not canonical")
        previous = tuple(block)
        positions.append((block[0] * 4096, block[1] * 4096))
    return tuple(positions)


conf = yaml.safe_load( open( CONF_FEATURES, "r"))
styles = yaml.safe_load( open(CONF_STYLES, "r"))

min_lon, min_lat, max_lon, max_lat = args.min_lon, args.min_lat, args.max_lon, args.max_lat
area_min_x, area_min_y = lon2x( float( min_lon)), lat2y( float( min_lat))
area_max_x, area_max_y = lon2x( float( max_lon)), lat2y( float( max_lat))
building_normalization_started = None
building_normalization_seconds = 0.0
if includes_buildings:
    area_min_x &= ~mapblock_mask
    area_min_y &= ~mapblock_mask
    area_max_x = (area_max_x + mapblock_mask) & ~mapblock_mask
    area_max_y = (area_max_y + mapblock_mask) & ~mapblock_mask

scope_plan = None
scope_block_positions = None
selection_policy = None
if args.scope_plan:
    try:
        with open(args.scope_plan, "rb") as scope_file:
            serialized_scope = json.load(scope_file)
    except (OSError, TypeError, ValueError, json.JSONDecodeError) as exc:
        fail_building_preprocess("building_scope_policy_invalid", "scope plan is unavailable or invalid")
    if not isinstance(serialized_scope, dict):
        fail_building_preprocess("building_scope_policy_invalid", "scope plan is not an object")
    scope_hash = serialized_scope.pop("scopePlanSha256", None)
    scope_policy = serialized_scope.get("policy")
    if (
        not isinstance(scope_hash, str)
        or hashlib.sha256(canonical_json(serialized_scope)).hexdigest() != scope_hash
        or serialized_scope.get("schemaVersion") != 1
        or not isinstance(scope_policy, dict)
        or scope_policy.get("policyVersion")
        != BUILDING_SCOPE_POLICY_VERSION
        or scope_policy.get("blockGridVersion") != 1
        or scope_policy.get("blockSizeMeters") != 4096
    ):
        fail_building_preprocess("building_scope_policy_invalid", "scope plan identity or policy is invalid")
    if not includes_buildings:
        fail_building_preprocess("building_scope_policy_invalid", "scope plans require a building-aware renderer format")
    output_blocks = serialized_scope.get("outputBlocks")
    if not isinstance(output_blocks, list) or not output_blocks:
        fail_building_preprocess("building_scope_policy_invalid", "scope plan output blocks are invalid")
    scope_block_positions = []
    previous_block = None
    for block in output_blocks:
        if not isinstance(block, dict) or set(block) != {"x", "y", "boundsMeters"}:
            fail_building_preprocess("building_scope_policy_invalid", "scope plan output block is invalid")
        x, y, bounds = block["x"], block["y"], block["boundsMeters"]
        if (
            isinstance(x, bool) or not isinstance(x, int)
            or isinstance(y, bool) or not isinstance(y, int)
            or bounds != [x * 4096, y * 4096, (x + 1) * 4096, (y + 1) * 4096]
            or (previous_block is not None and (x, y) <= previous_block)
        ):
            fail_building_preprocess("building_scope_policy_invalid", "scope plan output blocks are not canonical")
        previous_block = (x, y)
        scope_block_positions.append((x * 4096, y * 4096))
    scope_plan = serialized_scope
    selection_policy = serialized_scope["policy"].get("selectionSemantics")
    if selection_policy != "complete_blocks_no_selection_edge_clipping":
        fail_building_preprocess("building_scope_policy_invalid", "scope plan selection semantics are unsupported")
    scope_metrics = serialized_scope.get("metrics", {})
    scope_marker = {
        "scopePlanSha256": scope_hash,
        "outputBlockCount": len(output_blocks),
    }
    for key in (
        "requestedApproximateAreaM2",
        "outputAreaM2",
        "sourceAreaM2",
        "sourceToOutputAreaBasisPoints",
        "calibrationCellCount",
        "calibrationSampleCellCount",
    ):
        value = scope_metrics.get(key) if isinstance(scope_metrics, dict) else None
        if isinstance(value, int) and not isinstance(value, bool) and value >= 0:
            scope_marker[key] = value
    geometry_buffer = serialized_scope["policy"].get("geometryBufferMeters")
    if isinstance(geometry_buffer, int) and not isinstance(geometry_buffer, bool):
        scope_marker["geometryBufferMeters"] = geometry_buffer
    source_bounds_e7 = serialized_scope.get("sourceScope", {}).get("boundsE7")
    if (
        isinstance(source_bounds_e7, list)
        and len(source_bounds_e7) == 4
        and all(isinstance(value, int) and not isinstance(value, bool) for value in source_bounds_e7)
    ):
        scope_marker["sourceBoundsE7"] = source_bounds_e7
    if not args.suppress_scope_marker:
        print(
            "BUILDING_SCOPE:" + canonical_json(scope_marker).decode("utf-8"),
            flush=True,
        )

incomplete_building_relations = None
if args.source_index_manifest:
    # The index, not this run's conversion, is what knows them: a chunk assembled
    # from cached blocks never sees the relations again.
    if scope_plan is None:
        fail_building_preprocess("building_scope_policy_invalid", "source index requires a scope plan")
    try:
        incomplete_building_relations = BuildingSourceIndex.from_manifest(
            args.source_index_manifest, validate_database=False
        ).incomplete_relation_report(output_bounds_e7(scope_plan))
    except BuildingSourceIndexError as exc:
        fail_building_preprocess(exc.code, str(exc))

x_positions = range(area_min_x, area_max_x, 4096)
y_positions = range(area_min_y, area_max_y, 4096)
block_positions = tuple(
    scope_block_positions
    if scope_block_positions is not None
    else product(x_positions, y_positions)
)
if args.output_blocks is not None:
    # Selection masks keep whole crossing features and the request grid is a
    # rectangle, so neither bounds the emitted blocks. The signed coverage
    # does; calibration, closure and feature selection are left unchanged.
    try:
        output_block_positions = load_output_blocks(args.output_blocks)
    except (OSError, TypeError, ValueError) as exc:
        fail_poi(exc)
    if scope_block_positions is not None:
        if not set(output_block_positions).issuperset(block_positions):
            fail_poi(ValueError("scope plan blocks lie outside the target-5 output blocks"))
    else:
        if not set(block_positions).issuperset(output_block_positions):
            fail_poi(ValueError("target-5 output blocks lie outside the extracted area"))
        block_positions = output_block_positions
total = len(block_positions)
if total <= 0:
    if scope_plan is not None:
        fail_building_preprocess("building_scope_policy_invalid", "map extraction has no output blocks")
    raise ValueError("map extraction has no output blocks")
if scope_plan is not None and args.building_block_cache_root is None:
    fail_building_preprocess("building_block_cache_unavailable", "plan-aware building extraction requires the building block cache")

if includes_buildings:
    print(
        'BUILDING_PREPROCESS_PROGRESS:'
        '{"completed":0,"indeterminate":true,"unit":"building_normalization"}',
        flush=True,
    )

print("  Step 1/5 reading lines files")
lines = json.load( open( LINES_INPUT_FILE, "r"))
print("  Step 2/5 reading polygons files")
polygons = json.load( open( POLYGONS_INPUT_FILE, "r"))
building_source_polygons = polygons["features"]
poi_only_polygons = []
if os.path.isfile(RELATION_OUTERS_INPUT_FILE):
    # Areas GDAL reported only through a relation that says something else
    # rejoin the polygon layer under their own way identity.
    with open(RELATION_OUTERS_INPUT_FILE, "r") as outers_file:
        relation_outers = json.load(outers_file)["features"]
    with open(f"{args.geojson_prefix}_building_relations.json", "r") as relations_file:
        outer_relations = relation_outer_ways(json.load(relations_file))
    restored_outers = lost_relation_outers(
        polygons["features"], relation_outers, outer_relations
    )
    building_source_polygons = polygons["features"] + restored_outers.areas
    polygons["features"] = building_source_polygons + restored_outers.not_building
    poi_only_polygons = restored_outers.poi_only
    print(
        "RELATION_OUTERS:"
        + json.dumps(
            {
                "candidates": len(relation_outers),
                "restoredAreas": len(restored_outers.areas)
                + len(restored_outers.not_building),
                "restoredPois": len(poi_only_polygons),
            },
            sort_keys=True,
            separators=(",", ":"),
        ),
        flush=True,
    )
points = {"features": []}
if includes_pois:
    print("  Step 2/5 reading points file")
    points = json.load(open(POINTS_INPUT_FILE, "r"))

selection_geometry = None
if args.selection_geometry:
    with open(args.selection_geometry, "r", encoding="utf-8") as selection_file:
        selection_geometry = projected_selection_geometry(
            json.load(selection_file), buffer_meters=args.selection_buffer_m
        )

apply_selection_mask = (
    selection_geometry is not None
    and selection_policy != "complete_blocks_no_selection_edge_clipping"
    # Canonical target-5 coverage signs whole blocks, including their empty
    # areas. Edge-clipping POIs or other features within those blocks would
    # falsely describe omitted data as searched empty space. Scope-planned
    # builds already use the same complete-block semantics.
    and args.output_blocks is None
)


def selected_features(features):
    if not apply_selection_mask:
        return features
    selected = []
    for feature in features:
        try:
            geometry = shape(feature.get("geometry"))
        except (TypeError, ValueError):
            continue
        if not geometry.is_empty and geometry.is_valid and geometry.intersects(selection_geometry):
            selected.append(feature)
    return selected


poi_records_by_block = {}
poi_stats = None
poi_normalization_seconds = 0.0
if includes_pois:
    try:
        poi_started = time.perf_counter()
        poi_config = load_poi_config(CONF_POIS)
        poi_records, poi_stats = prepare_pois(
            points["features"],
            polygons["features"] + poi_only_polygons,
            poi_config,
            selection_geometry=(selection_geometry if apply_selection_mask else None),
            emitted_blocks=block_positions,
        )
        poi_records_by_block = records_by_block(poi_records)
        poi_normalization_seconds = time.perf_counter() - poi_started
        poi_stats.update(
            {
                "blocks": 0,
                "blockBytes": 0,
                "maximumBlockBytes": 0,
            }
        )
    except (KeyError, TypeError, PoiPipelineError) as exc:
        fail_poi(exc)

buildings = []
building_report = {}
building_complexity = {}
building_rules_sha256 = None
building_block_cache_entries = {}
building_cache_report = None
building_cache_lookup_seconds = 0.0
building_cache_generation_seconds = 0.0
# Clip diagnostics are shared by the building cache generation below and the
# block loop; cache workers fold their counts in under the lock.
geometry_diagnostics = {}
geometry_diagnostics_lock = threading.Lock()
def report_building_block_fit(report):
    """Print how this run fitted an over-limit block (tier, coalescing).

    The coalescing counters also stay in the block's stats, and a dense block
    is recognisable from its record and point counts, so cache hits keep
    reporting both through BUILDING_STATS.
    """
    print(
        "BUILDING_BLOCK_FIT:"
        + json.dumps(report, sort_keys=True, separators=(",", ":")),
        flush=True,
    )


def densest_blocks_first(buildings, positions):
    """Order blocks by how many building footprints reach them, densest first.

    The output does not depend on this order: each block is encoded on its own
    and stored by position. Starting with the densest blocks surfaces a
    deterministic per-block limit failure at the start of the cache pass
    instead of after every other block of the chunk has been encoded.
    """
    positions = list(positions)
    geometries = [
        building.geometry
        for building in buildings
        if building.resolved is not None and (building.extrude or building.flat_base)
    ]
    if len(positions) < 2 or not geometries:
        return positions
    tree = STRtree(geometries)
    counts = {
        position: len(
            tree.query(box(position[0], position[1], position[0] + 4096, position[1] + 4096))
        )
        for position in positions
    }
    return sorted(positions, key=lambda position: (-counts[position], position))


def fit_block_buildings(records, stats, min_x, min_y):
    records, stats, report, pages = fit_block_building_records(
        records,
        stats,
        allow_pages=args.building_pages,
        allow_dense=args.allow_dense_building_blocks,
        min_x=min_x,
        min_y=min_y,
    )
    if report is not None:
        report_building_block_fit(report)
    return records, stats, pages


def encode_block_buildings(records, pages):
    """Return (stored section, metadata) for a block's building payload.

    A paged block stores its FMD1 sidecar bytes; any other block stores its
    FMB v4 building section. The metadata totals cover every record.
    """
    if pages is not None:
        return encode_building_pages(pages)
    return encode_building_section(
        records, allow_dense=args.allow_dense_building_blocks
    )
if includes_buildings:
    rules_path = os.path.join(os.path.dirname(__file__), "..", "conf", "building_height_rules.yaml")
    building_rules, building_rules_sha256 = load_rules(rules_path)
    if args.building_cache_only:
        relation_index = {}
    else:
        try:
            relation_index = load_relation_index(
                f"{args.geojson_prefix}_building_relations.json",
                require_closure=scope_plan is not None,
            )
        except (OSError, TypeError, ValueError, json.JSONDecodeError) as exc:
            fail_building_preprocess("building_relation_incomplete", str(exc))
    if args.calibration_manifest:
        try:
            calibration_cache = CalibrationCache.from_manifest(args.calibration_manifest)
        except (CalibrationCacheError, OSError, TypeError, ValueError, json.JSONDecodeError) as exc:
            fail_building_preprocess("building_calibration_unavailable", str(exc))
    else:
        calibration_cache = None
    if (calibration_cache is None) != (args.calibration_source_sha256 is None):
        fail_building_preprocess("building_calibration_unavailable", "calibration manifest and source identity must be supplied together")
    if scope_plan is not None and calibration_cache is None:
        fail_building_preprocess("building_calibration_unavailable", "plan-aware building extraction requires immutable calibration")
    if scope_plan is not None and not args.building_cache_only:
        closure_audit = relation_index.get("closureAudit")
        if not isinstance(closure_audit, dict):
            fail_building_preprocess("building_relation_incomplete", "building relation closure audit is missing")
        if (
            closure_audit["scopePlanSha256"] != scope_hash
            or closure_audit["sourceSnapshotSha256"]
            != args.calibration_source_sha256
        ):
            fail_building_preprocess("building_relation_incomplete", "building relation closure identity is incompatible")
        scope_calibration = scope_plan.get("calibration", {})
        required_calibration_cells = {
            tuple(cell) for cell in scope_calibration.get("sampleCells", [])
        }
        if (
            scope_calibration.get("cellSizeMeters") != building_rules.cell_size_meters
            or scope_calibration.get("haloCells") != building_rules.halo_cells
            or scope_calibration.get("minimumSamples") != building_rules.minimum_samples
            or not required_calibration_cells
            or any(
                not calibration_cache.can_resolve_cell(cell)
                for cell in required_calibration_cells
            )
        ):
            fail_building_preprocess("building_calibration_unavailable", "scope plan calibration inputs are incomplete or incompatible")

    def publish_building_complexity(value):
        building_complexity.update(value)
        print(
            "BUILDING_COMPLEXITY:"
            + json.dumps(value, sort_keys=True, separators=(",", ":")),
            flush=True,
        )

    def publish_preprocess_progress(unit, completed, total):
        print(
            "BUILDING_PREPROCESS_PROGRESS:"
            + json.dumps(
                {
                    "completed": completed,
                    "indeterminate": False,
                    "total": total,
                    "unit": unit,
                },
                sort_keys=True,
                separators=(",", ":"),
            ),
            flush=True,
        )

    block_cache = None
    missing_building_blocks = list(block_positions)
    if args.building_block_cache_identity is not None:
        try:
            cache_identity = load_building_block_cache_identity(
                args.building_block_cache_identity
            )
            calibration_manifest_document = json.loads(
                open(args.calibration_manifest, "rb").read()
            )
            scope_policy = scope_plan["policy"] if scope_plan is not None else None
            if (
                cache_identity["sourceSnapshotSha256"]
                != args.calibration_source_sha256
                or cache_identity["rulesSha256"] != building_rules_sha256
                or calibration_cache is None
                or cache_identity["calibration"]["calibrationKey"]
                != calibration_cache.key
                or cache_identity["calibration"]["manifestSha256"]
                != calibration_manifest_document.get("manifestSha256")
                or cache_identity["calibration"]["entrySetSha256"]
                != hashlib.sha256(
                    canonical_json(calibration_manifest_document.get("cells"))
                ).hexdigest()
                or (
                    scope_policy is not None
                    and any(
                        cache_identity[key] != scope_policy[key]
                        for key in (
                            "blockGridVersion",
                            "blockSizeMeters",
                            "selectionSemantics",
                            "geometryBufferMeters",
                            "relationRetryBufferMeters",
                            "maxGeometryBufferMeters",
                        )
                    )
                )
            ):
                raise BuildingBlockCacheError(
                    "building block cache inputs are incompatible"
                )
            block_cache = BuildingBlockCache(
                args.building_block_cache_root,
                cache_identity,
            )
            lookup_started = time.perf_counter()
            missing_building_blocks = []
            publish_preprocess_progress("building_cache_lookup", 0, total)
            for completed, position in enumerate(block_positions, start=1):
                entry = block_cache.load(*position)
                if entry is None:
                    missing_building_blocks.append(position)
                else:
                    building_block_cache_entries[position] = entry
                publish_preprocess_progress("building_cache_lookup", completed, total)
            building_cache_lookup_seconds = time.perf_counter() - lookup_started
            building_cache_report = {
                "schemaVersion": 1,
                "cacheIdentitySha256": cache_identity["cacheIdentitySha256"],
                "requestedBlockCount": total,
                "initialHitCount": len(building_block_cache_entries),
                "initialMissCount": len(missing_building_blocks),
                "builtCount": 0,
                "raceHitCount": 0,
                "workerCount": min(
                    args.building_block_workers,
                    max(1, len(missing_building_blocks)),
                ),
                "lockWaitMilliseconds": 0,
            }
            print(
                "BUILDING_BLOCK_CACHE:"
                + json.dumps(
                    {
                        key: building_cache_report[key]
                        for key in (
                            "schemaVersion",
                            "cacheIdentitySha256",
                            "requestedBlockCount",
                            "initialHitCount",
                            "initialMissCount",
                            "workerCount",
                        )
                    },
                    sort_keys=True,
                    separators=(",", ":"),
                ),
                flush=True,
            )
            if args.building_cache_only and missing_building_blocks:
                print(
                    "BUILDING_PREPROCESS_FAILURE:"
                    + json.dumps(
                        {
                            "code": "building_chunks_incomplete",
                            "message": "cache-only assembly is missing building blocks",
                        },
                        sort_keys=True,
                        separators=(",", ":"),
                    ),
                    flush=True,
                )
                raise SystemExit(2)
        except (BuildingBlockCacheError, KeyError, OSError, TypeError) as exc:
            print(
                "BUILDING_PREPROCESS_FAILURE:"
                + json.dumps(
                    {
                        "code": "building_block_cache_unavailable",
                        "message": str(exc),
                    },
                    sort_keys=True,
                    separators=(",", ":"),
                ),
                flush=True,
            )
            raise SystemExit(2) from exc

    try:
        if missing_building_blocks or block_cache is None:
            building_normalization_started = time.perf_counter()
            buildings, building_report, _ = prepare_buildings(
                collect_building_features(
                    building_source_polygons,
                    lines["features"],
                    relation_index,
                ),
                building_rules,
                relation_index,
                selection_geometry if apply_selection_mask else None,
                calibration_cache=calibration_cache,
                calibration_rules_sha256=building_rules_sha256,
                calibration_source_sha256=args.calibration_source_sha256,
                strict_relations=scope_plan is not None,
                on_complexity=publish_building_complexity,
                on_association_progress=lambda completed, total: (
                    publish_preprocess_progress(
                        "building_part_association", completed, total
                    )
                ),
            )
            building_normalization_seconds = (
                time.perf_counter() - building_normalization_started
            )
            publish_preprocess_progress("building_normalization", 1, 1)
        else:
            # A complete cache hit proves this request has no normalization
            # work. Publish the same terminal unit so phase consumers do not
            # have to infer completion solely from cache telemetry.
            publish_preprocess_progress("building_normalization", 1, 1)
        if block_cache is not None and missing_building_blocks:
            cache_generation_started = time.perf_counter()
            publish_preprocess_progress(
                "building_cache_generation",
                0,
                len(missing_building_blocks),
            )

            def materialize_building_block(position):
                min_x, min_y = position

                def build_section():
                    block_diagnostics = {}
                    records, block_stats = clip_buildings(
                        buildings,
                        box(min_x, min_y, min_x + 4096, min_y + 4096),
                        min_x,
                        min_y,
                        geometry_diagnostics=block_diagnostics,
                    )
                    with geometry_diagnostics_lock:
                        merge_geometry_diagnostics(
                            geometry_diagnostics, block_diagnostics
                        )
                    try:
                        records, block_stats, pages = fit_block_buildings(
                            records, block_stats, min_x, min_y
                        )
                        section, section_metadata = encode_block_buildings(
                            records, pages
                        )
                    except MapFormatError as exc:
                        raise exc.with_block(min_x, min_y)
                    if (
                        section_metadata["buildings"] != block_stats["recordCount"]
                        or section_metadata["buildingPoints"]
                        != block_stats["pointCount"]
                    ):
                        raise BuildingBlockCacheError(
                            "building block encoding statistics changed"
                        )
                    return section, {
                        **block_stats,
                        "sectionBytes": section_metadata["buildingBytes"],
                    }

                return position, block_cache.materialize(
                    min_x,
                    min_y,
                    build_section,
                )

            completed = 0
            worker_count = min(
                args.building_block_workers,
                len(missing_building_blocks),
            )
            with ThreadPoolExecutor(max_workers=worker_count) as executor:
                futures = [
                    executor.submit(materialize_building_block, position)
                    for position in densest_blocks_first(
                        buildings, missing_building_blocks
                    )
                ]
                try:
                    for future in as_completed(futures):
                        position, entry = future.result()
                        building_block_cache_entries[position] = entry
                        building_cache_report[
                            "builtCount" if entry.outcome == "built" else "raceHitCount"
                        ] += 1
                        building_cache_report["lockWaitMilliseconds"] += max(
                            0,
                            int(round(entry.lock_wait_seconds * 1000)),
                        )
                        completed += 1
                        publish_preprocess_progress(
                            "building_cache_generation",
                            completed,
                            len(missing_building_blocks),
                        )
                except BaseException:
                    # A block limit failure is deterministic. Cancel the
                    # queued blocks instead of encoding the rest of the chunk
                    # before reporting it; running blocks finish normally.
                    for pending in futures:
                        pending.cancel()
                    raise
            building_cache_generation_seconds = (
                time.perf_counter() - cache_generation_started
            )
    except (
        CalibrationCacheError,
        BuildingBlockCacheError,
        MapFormatError,
        OSError,
    ) as exc:
        code = getattr(
            exc,
            "code",
            "building_block_cache_unavailable",
        )
        print(
            "BUILDING_PREPROCESS_FAILURE:"
            + json.dumps(
                building_failure_payload(
                    code,
                    exc,
                    exc.diagnostic() if isinstance(exc, MapFormatError) else None,
                ),
                sort_keys=True,
                separators=(",", ":"),
            ),
            flush=True,
        )
        raise SystemExit(2) from exc
    if len(building_block_cache_entries) not in {0, total}:
        raise ValueError("building block cache did not cover the output scope")
# extract relevant features
print("Extracting features")
label_diagnostics = {}
normalization_started = time.perf_counter()
lines = process_features(
    selected_features(lines['features']),
    conf['lines'],
    label_diagnostics=label_diagnostics,
) # extracted_lines
polygons = process_features(
    selected_features(polygons['features']),
    conf['polygons'],
    geometry_diagnostics=geometry_diagnostics,
) # extracted_polygons
normalization_seconds = time.perf_counter() - normalization_started
print("Applying styles")
# apply styles
lines = style_features( lines, styles) # styled_lines
polygons = order_areas_for_drawing( style_features( polygons, styles)) # styled_polygons
if includes_buildings:
    polygons = [
        feature
        for feature in polygons
        if not feature["type"].startswith("building.")
    ]
font_builder = None
label_totals = {
    "blocks": 0,
    "blockBytes": 0,
    "maximumBlockBytes": 0,
    "strings": 0,
    "maximumBlockStrings": 0,
    "stringBytes": 0,
    "maximumBlockStringBytes": 0,
    "runs": 0,
    "maximumBlockRuns": 0,
    "labels": 0,
    "maximumBlockLabels": 0,
    "candidates": 0,
    "maximumBlockCandidates": 0,
}
label_phase_timings = {"labelNormalization": normalization_seconds}
if args.renderer_format >= 2:
    preferred_languages = normalize_preferred_languages(args.preferred_language)
    font_builder = FontPackBuilder(preferred_languages=preferred_languages)
    joining_started = time.perf_counter()
    lines = join_named_roads(lines, diagnostics=label_diagnostics)
    label_phase_timings["labelRoadJoining"] = time.perf_counter() - joining_started
    candidate_started = time.perf_counter()
    lines = prepare_road_labels(
        lines,
        preferred_languages=preferred_languages,
        international_fallback=args.international_fallback,
        diagnostics=label_diagnostics,
        measure_text=font_builder.measure_supported_widths,
    )
    label_phase_timings["labelCandidateGeneration"] = time.perf_counter() - candidate_started
# polygons = make_all_convex( polygons)

progress = BlockProgressReporter(total)
fmb_writing_seconds = 0.0
building_totals = {
    "blocks": 0,
    "blockBytes": 0,
    "recordCount": 0,
    "pointCount": 0,
    "emittedWallCount": 0,
    "suppressedWallCount": 0,
    "droppedHoleCount": 0,
    "maximumBlockRecords": 0,
    "maximumBlockPoints": 0,
    "explicitHeightCount": 0,
    "levelsHeightCount": 0,
    "inheritedHeightCount": 0,
    "localMedianHeightCount": 0,
    "classDefaultHeightCount": 0,
    # Blocks whose records were coalesced to fit the per-block limits,
    # whether encoded by this run or read back from the block cache.
    "coalescedBlockCount": 0,
    "coalescedRecordCount": 0,
    "coalescedSourceRecordCount": 0,
    # Blocks above the standard reader limits (dense tier, newer readers only).
    "denseBlockCount": 0,
    # Blocks stored as FMD1 building pages (readers with building-pages).
    "pagedBlockCount": 0,
    "buildingPageCount": 0,
    "buildingPageBytes": 0,
    "maximumBlockPages": 0,
}

building_block_encoding_started = (
    time.perf_counter() if includes_buildings else None
)
# Each block clips only the features whose envelopes reach it, so the loop no
# longer scans every feature of the whole map once per block.
line_index = BlockFeatureIndex.for_lines(lines)
polygon_index = BlockFeatureIndex.for_polygons(polygons)
debug_images_rendered = 0
for init_x, init_y in progress.track(block_positions):
        # print("--------------------")
        # print("init_x, init_y", init_x, init_y)
        min_x = init_x & (~mapblock_mask)
        min_y = init_y & (~mapblock_mask)
        mapblock_bbox = box(min_x, min_y, min_x + 4096, min_y + 4096)  # neighbours share their edge
        building_block_bbox = box(min_x, min_y, min_x + 4096, min_y + 4096)

        # clip features to the block area
        clipped_lines = clip_lines(
            line_index.candidates(mapblock_bbox),
            mapblock_bbox,
            label_diagnostics=label_diagnostics if font_builder is not None else None,
            geometry_diagnostics=geometry_diagnostics,
        )
        try:
            clipped_polygons = clip_polygons_to_tile_budget(
                polygon_index.candidates(mapblock_bbox), mapblock_bbox,
                len(clipped_lines), MAX_BLOCK_FEATURES,
                geometry_diagnostics=geometry_diagnostics,
            )
        except GenericGeometryError as exc:
            fail_generic_geometry(exc)
        clipped_buildings = []
        building_block_stats = {}
        building_pages = None
        cached_building_block = None
        if includes_buildings:
            cached_building_block = building_block_cache_entries.get(
                (min_x, min_y)
            )
            if cached_building_block is not None:
                building_block_stats = cached_building_block.stats
            else:
                clipped_buildings, building_block_stats = clip_buildings(
                    buildings,
                    building_block_bbox,
                    min_x,
                    min_y,
                    geometry_diagnostics=geometry_diagnostics,
                )
                try:
                    clipped_buildings, building_block_stats, building_pages = (
                        fit_block_buildings(
                            clipped_buildings, building_block_stats, min_x, min_y
                        )
                    )
                except MapFormatError as exc:
                    fail_building_preprocess(exc.code, exc, exc.diagnostic())
        building_record_count = building_block_stats.get("recordCount", 0)
        poi_block_records = poi_records_by_block.get((min_x, min_y), ())
        if (
            len(clipped_lines) == 0
            and len(clipped_polygons) == 0
            and building_record_count == 0
            and len(poi_block_records) == 0
        ):
            continue

        # export map files
        features, points = 0,0
        block_x = (min_x >> MAPBLOCK_SIZE_BITS) & mapfolder_mask
        block_y = (min_y >> MAPBLOCK_SIZE_BITS) & mapfolder_mask
        folder_name_x = min_x >> (MAPFOLDER_SIZE_BITS + MAPBLOCK_SIZE_BITS)
        folder_name_y = min_y >> (MAPFOLDER_SIZE_BITS + MAPBLOCK_SIZE_BITS)
        
        # folder_name numbers: sign forced (+,-) and 4 chars length, left padded with zeros. e.g: '-009+081' 
        folder_name = f"{MAP_FOLDER}/{folder_name_x:+04d}{folder_name_y:+04d}"
        file_name = f"{folder_name}/{block_x}_{block_y}"
        
        # SKIP if file already exists (RESUME feature)
        if args.renderer_format == 1 and os.path.exists(f"{file_name}.fmb"):
            print(f"  Step 5/5 Skipping existing block {block_x}_{block_y}      ", end='\r')
            continue

        os.makedirs( folder_name, exist_ok=True)
        # print(f"File: {file_name}.fmp")

        if (
            DEBUG_IMAGE_ROOT is not None
            and debug_images_rendered < args.debug_image_limit
        ):
            DEBUG_IMAGE_ROOT.mkdir(parents=True, exist_ok=True)
            render_map(
                features=clipped_polygons + clipped_lines,
                file_name=(
                    DEBUG_IMAGE_ROOT
                    / f"block_{folder_name_x}_{folder_name_y}-{block_x}_{block_y}.png"
                ),
                min_x=min_x,
                min_y=min_y,
            )
            debug_images_rendered += 1

        # ASCII VERSION (.fmp)
        if args.renderer_format == 1:
          with open( f"{file_name}.fmp", "w", encoding='ascii') as file:
            file.write( f"Polygons:{len(clipped_polygons)}\n")
            for feat in clipped_polygons:
                file.write( f"{feat['color']}\n")
                file.write( f"{feat['maxzoom']}\n")
                file.write( f"{get_type_id(feat['type'])}\n") # Type ID
                # bbox of the feature
                file.write( f"bbox:{int(round( feat['bbox'][0] - min_x))},{int(round( feat['bbox'][1] - min_y))},{int(round( feat['bbox'][2] - min_x))},{int(round( feat['bbox'][3] - min_y))}\n")
                file.write("coords:")
                for coord in feat['geom'].exterior.coords:
                    file.write( f"{int(round(coord[0] - min_x))},{int(round(coord[1] - min_y))};")
                file.write('\n')
            
            file.write( f"Polylines:{len(clipped_lines)}\n")
            for feat in clipped_lines:
                file.write( f"{feat['color']}\n")
                file.write( f"{feat['width']}\n")
                file.write( f"{feat['maxzoom']}\n")
                file.write( f"{get_type_id(feat['type'])}\n") # Type ID
                # bbox of the feature
                file.write( f"bbox:{int(round( feat['bbox'][0] - min_x))},{int(round( feat['bbox'][1] - min_y))},{int(round( feat['bbox'][2] - min_x))},{int(round( feat['bbox'][3] - min_y))}\n")
                file.write("coords:")
                for coord in feat['geom'].coords:
                    file.write( f"{int(round(coord[0] - min_x))},{int(round(coord[1] - min_y))};")
                file.write('\n')

        # BINARY VERSION (.fmb)
        block_write_started = time.perf_counter()
        fmb_kwargs = {
            "renderer_target": args.renderer_format,
            "font_builder": font_builder,
            "allow_dense_buildings": args.allow_dense_building_blocks,
        }
        building_page_bytes = None
        if cached_building_block is not None and building_block_stats.get(
            "buildingPageCount"
        ):
            # A paged block keeps every building in its FMD1 sidecar and an
            # empty building section in the block itself.
            building_page_bytes = cached_building_block.section
            fmb_kwargs["building_records"] = []
        elif cached_building_block is not None:
            fmb_kwargs.update(
                {
                    "building_section": cached_building_block.section,
                    "building_metadata": {
                        "buildings": building_block_stats["recordCount"],
                        "buildingPoints": building_block_stats["pointCount"],
                        "buildingBytes": building_block_stats["sectionBytes"],
                    },
                }
            )
        elif building_pages is not None:
            try:
                building_page_bytes, _ = encode_building_pages(building_pages)
            except MapFormatError as exc:
                fail_building_preprocess(
                    exc.code, exc.with_block(min_x, min_y), exc.diagnostic()
                )
            fmb_kwargs["building_records"] = []
        elif includes_buildings:
            fmb_kwargs["building_records"] = clipped_buildings
        if includes_pois:
            fmb_kwargs["poi_records"] = [record.encoded() for record in poi_block_records]
        try:
            try:
                block_metadata = write_fmb(
                    f"{file_name}.fmb",
                    clipped_polygons,
                    clipped_lines,
                    min_x,
                    min_y,
                    **fmb_kwargs,
                )
            except MapFormatError as exc:
                # Base features and buildings together can exceed the block
                # byte limit even when the buildings alone fit. Moving the
                # buildings into pages frees the block for its base features.
                if not (
                    args.building_pages
                    and exc.subtype == LIMIT_SUBTYPE_BLOCK_BYTES
                    and building_page_bytes is None
                    and building_record_count > 0
                ):
                    raise
                page_records = (
                    clipped_buildings
                    if cached_building_block is None
                    else decode_building_section(cached_building_block.section)
                )
                building_pages = page_building_records(
                    page_records, min_x=min_x, min_y=min_y
                )
                building_page_bytes, _ = encode_building_pages(building_pages)
                building_block_stats = {
                    **building_block_stats,
                    "buildingPageCount": len(building_pages),
                }
                fmb_kwargs.pop("building_section", None)
                fmb_kwargs.pop("building_metadata", None)
                fmb_kwargs["building_records"] = []
                report_building_block_fit(
                    {
                        "blockMinX": int(min_x),
                        "blockMinY": int(min_y),
                        "tier": "paged",
                        "reason": "block_bytes",
                        "recordsBefore": building_record_count,
                        "recordsAfter": building_record_count,
                        "pageCount": len(building_pages),
                    }
                )
                block_metadata = write_fmb(
                    f"{file_name}.fmb",
                    clipped_polygons,
                    clipped_lines,
                    min_x,
                    min_y,
                    **fmb_kwargs,
                )
        except MapFormatError as exc:
            exc.with_block(min_x, min_y)
            if getattr(exc, "code", "").startswith("poi_"):
                fail_poi(exc)
            if not includes_buildings:
                raise
            fail_building_preprocess(exc.code, exc, exc.diagnostic())
        if building_page_bytes is not None:
            with open(f"{file_name}.fmd", "wb") as file:
                file.write(building_page_bytes)
        fmb_writing_seconds += time.perf_counter() - block_write_started
        if font_builder is not None:
            label_totals["blocks"] += 1
            label_totals["blockBytes"] += block_metadata["bytes"]
            label_totals["maximumBlockBytes"] = max(
                label_totals["maximumBlockBytes"], block_metadata["bytes"]
            )
            for key in ("strings", "stringBytes", "runs", "labels", "candidates"):
                label_totals[key] += block_metadata[key]
                maximum_key = f"maximumBlock{key[0].upper()}{key[1:]}"
                label_totals[maximum_key] = max(
                    label_totals[maximum_key], block_metadata[key]
                )
        if includes_buildings:
            building_totals["blocks"] += 1
            building_totals["blockBytes"] += block_metadata["buildingBytes"]
            for key in (
                "recordCount", "pointCount", "emittedWallCount", "suppressedWallCount",
                "droppedHoleCount",
                "explicitHeightCount", "levelsHeightCount", "inheritedHeightCount",
                "localMedianHeightCount", "classDefaultHeightCount",
            ):
                building_totals[key] += building_block_stats[key]
            if building_page_bytes is not None:
                page_count = building_block_stats["buildingPageCount"]
                building_totals["blockBytes"] += len(building_page_bytes)
                building_totals["pagedBlockCount"] += 1
                building_totals["buildingPageCount"] += page_count
                building_totals["buildingPageBytes"] += len(building_page_bytes)
                building_totals["maximumBlockPages"] = max(
                    building_totals["maximumBlockPages"], page_count
                )
            elif (
                building_block_stats["recordCount"] > MAX_BLOCK_BUILDINGS
                or building_block_stats["pointCount"] > MAX_BUILDING_POINTS
            ):
                building_totals["denseBlockCount"] += 1
            if building_block_stats.get("coalescedRecordCount"):
                building_totals["coalescedBlockCount"] += 1
                building_totals["coalescedRecordCount"] += building_block_stats[
                    "coalescedRecordCount"
                ]
                building_totals["coalescedSourceRecordCount"] += (
                    building_block_stats["coalescedSourceRecordCount"]
                )
            building_totals["maximumBlockRecords"] = max(
                building_totals["maximumBlockRecords"],
                building_block_stats["recordCount"],
            )
            building_totals["maximumBlockPoints"] = max(
                building_totals["maximumBlockPoints"],
                building_block_stats["pointCount"],
            )
        if includes_pois:
            poi_stats["blocks"] += 1
            poi_stats["blockBytes"] += block_metadata["poiBytes"]
            poi_stats["maximumBlockBytes"] = max(
                poi_stats["maximumBlockBytes"], block_metadata["poiBytes"]
            )

building_block_encoding_seconds = (
    time.perf_counter() - building_block_encoding_started
    if building_block_encoding_started is not None
    else 0.0
)

print(
    "GEOMETRY_DIAGNOSTICS:"
    + json.dumps(
        geometry_diagnostics,
        sort_keys=True,
        separators=(",", ":"),
    )
)

if font_builder is not None:
    label_phase_timings["labelShaping"] = font_builder.shaping_seconds
    label_phase_timings["labelFmbWriting"] = max(
        0.0, fmb_writing_seconds - font_builder.shaping_seconds
    )
    font_write_started = time.perf_counter()
    font_metadata = font_builder.write(
        os.path.join(MAP_FOLDER, "assets", "street-labels.fma")
    )
    label_phase_timings["labelFontWriting"] = time.perf_counter() - font_write_started
    label_totals.update({f"font{key[0].upper()}{key[1:]}": value for key, value in font_metadata.items()})
    label_totals["diagnostics"] = label_diagnostics
    label_totals["phaseTimings"] = {
        key: round(value, 6) for key, value in label_phase_timings.items()
    }
    print("LABEL_STATS:" + json.dumps(label_totals, sort_keys=True, separators=(",", ":")))

if includes_buildings:
    building_totals["geometryDiagnostics"] = geometry_diagnostics
    for key, value in building_report.items():
        if key not in building_totals:
            building_totals[key] = value
    if incomplete_building_relations is not None:
        building_totals["incompleteRelations"] = incomplete_building_relations
    building_totals["complexity"] = building_complexity
    building_totals["rulesSha256"] = building_rules_sha256
    if building_cache_report is not None:
        building_cache_report["lookupSeconds"] = round(
            building_cache_lookup_seconds,
            6,
        )
        building_cache_report["generationSeconds"] = round(
            building_cache_generation_seconds,
            6,
        )
        building_totals["blockCache"] = building_cache_report
    building_totals["phaseTimings"] = {
        "buildingNormalization": round(building_normalization_seconds, 6),
        "blockCacheLookup": round(building_cache_lookup_seconds, 6),
        "blockCacheGeneration": round(building_cache_generation_seconds, 6),
        "blockEncoding": round(building_block_encoding_seconds, 6),
    }
    print("BUILDING_STATS:" + json.dumps(building_totals, sort_keys=True, separators=(",", ":")))

if includes_pois:
    poi_stats["phaseTimings"] = {
        "poiNormalization": round(poi_normalization_seconds, 6),
        "poiEncoding": round(max(0.0, fmb_writing_seconds), 6),
    }
    print("POI_STATS:" + json.dumps(poi_stats, sort_keys=True, separators=(",", ":")))
