import struct
import zlib

from feature_types import get_type_id
from label_pipeline import label_max_zoom


FMB_V3_SECTION_STRINGS = 1
FMB_V3_SECTION_RUNS = 2
FMB_V3_SECTION_ROAD_LABELS = 3
FMB_V4_SECTION_BUILDINGS = 4
FMB_V5_SECTION_CONTOURS = 5
FMB_V6_SECTION_POIS = 6
FMB_V3_CRITICAL_SECTION = 1
# Base polygons and lines share the firmware's per-tile feature limit.
MAX_BLOCK_FEATURES = 16384
MAX_BLOCK_STRINGS = 4096
MAX_BLOCK_STRING_BYTES = 256 * 1024
MAX_BLOCK_RUNS = 12288
MAX_BLOCK_LABELS = 8192
MAX_BLOCK_CANDIDATES = 16384
MAX_LABEL_VARIANTS = 8
MAX_BLOCK_BUILDINGS = 12288
MAX_DENSE_BLOCK_BUILDINGS = 20480
MAX_BUILDING_RINGS = 32
MAX_BUILDING_POINTS = 131072
MAX_DENSE_BUILDING_POINTS = 147456
MAX_BLOCK_POIS = 16384
MAX_BLOCK_BYTES = 2 * 1024 * 1024
# FMD1 building pages: a per-block sidecar (``<bx>_<by>.fmd``) that holds a
# crowded block's buildings as spatial pages, each an FMB v4 building section
# within the standard per-block building limits. Readers keep only the pages
# near the rider resident, so memory and per-frame work stay bounded however
# many buildings the block holds. See docs/fmd-building-pages.md.
FMD_MAGIC = b"FMD1"
FMD_VERSION = 1
MAX_BUILDING_PAGES = 1024
MAX_BUILDING_PAGE_BYTES = MAX_BLOCK_BYTES
MAX_BUILDING_PAGE_FILE_BYTES = 16 * 1024 * 1024

_DIRECTORY_HEADER = struct.Struct("<4sB3x")
_DIRECTORY_ENTRY = struct.Struct("<BBHIII")
_RUN_GLYPH = struct.Struct("<Hhhh")
_LABEL_FIXED = struct.Struct("<HBBBHBB")
_LABEL_VARIANT = struct.Struct("<BBHHHH")
_LABEL_CANDIDATE = struct.Struct("<hhhhBB")
_BUILDING_SECTION_HEADER = struct.Struct("<HHI")
_BUILDING_FIXED = struct.Struct("<BBBBHHhhhhH")
_BUILDING_RING = struct.Struct("<HBB")
_POI_SECTION_HEADER = struct.Struct("<HHI")
_POI_RECORD = struct.Struct("<hhBBBB")
_FMD_HEADER = struct.Struct("<4sBBHII")
_FMD_PAGE_ENTRY = struct.Struct("<IIIHHhhhh")

_VARIANT_KIND = {
    "local": 0,
    "preferred": 1,
    "international": 2,
    "ref": 3,
}


# Bounded subtypes a limit failure reports, so operators can tell which
# per-block FMB bound was exceeded without the producer's free-form text.
LIMIT_SUBTYPE_BUILDING_RECORDS = "building_records"
LIMIT_SUBTYPE_BUILDING_POINTS = "building_points"
LIMIT_SUBTYPE_BASE_FEATURES = "base_features"
LIMIT_SUBTYPE_BLOCK_BYTES = "block_bytes"
LIMIT_SUBTYPE_POI_RECORDS = "poi_records"
LIMIT_SUBTYPE_BUILDING_PAGES = "building_pages"
LIMIT_SUBTYPES = frozenset(
    {
        LIMIT_SUBTYPE_BUILDING_PAGES,
        LIMIT_SUBTYPE_BUILDING_RECORDS,
        LIMIT_SUBTYPE_BUILDING_POINTS,
        LIMIT_SUBTYPE_BASE_FEATURES,
        LIMIT_SUBTYPE_BLOCK_BYTES,
        LIMIT_SUBTYPE_POI_RECORDS,
    }
)


class MapFormatError(ValueError):
    code = "building_artifact_validation_failed"

    def __init__(
        self,
        message,
        *,
        subtype=None,
        measured=None,
        limit=None,
        block=None,
        measured_before_coalescing=None,
    ):
        super().__init__(message)
        self.subtype = subtype
        self.measured = measured
        self.limit = limit
        self.block = block
        self.measured_before_coalescing = measured_before_coalescing

    def with_block(self, min_x, min_y):
        """Attach the block origin once; the innermost raise site wins."""
        if self.block is None:
            self.block = (int(min_x), int(min_y))
        return self

    def diagnostic(self):
        """Return the bounded operator diagnostic, or None for free-form errors.

        Every value is a closed-set string or an integer: no geometry, tags or
        paths, so it is safe to carry into job errors and task records.
        """
        if self.subtype not in LIMIT_SUBTYPES:
            return None
        value = {"subtype": self.subtype}
        for key, item in (
            ("measured", self.measured),
            ("limit", self.limit),
            ("measuredBeforeCoalescing", self.measured_before_coalescing),
        ):
            if isinstance(item, int) and not isinstance(item, bool):
                value[key] = item
        if self.block is not None:
            value["block"] = [int(self.block[0]), int(self.block[1])]
        return value


class MapFormatLimitError(MapFormatError):
    code = "building_artifact_too_large"


class PoiMapFormatError(MapFormatError):
    code = "poi_artifact_validation_failed"


class PoiMapFormatLimitError(PoiMapFormatError):
    code = "poi_artifact_too_large"


def _append_polygon(file, feature, min_x, min_y):
    color = (
        int(feature["color"], 16)
        if isinstance(feature["color"], str)
        else int(feature["color"])
    )
    max_zoom = (
        int(feature["maxzoom"])
        if feature["maxzoom"] not in ("", None)
        else 15
    )
    file.extend(struct.pack("<HBB", color, max_zoom, get_type_id(feature["type"])))
    file.extend(
        struct.pack(
            "<hhhh",
            int(round(feature["bbox"][0] - min_x)),
            int(round(feature["bbox"][1] - min_y)),
            int(round(feature["bbox"][2] - min_x)),
            int(round(feature["bbox"][3] - min_y)),
        )
    )
    coordinates = list(feature["geom"].exterior.coords)
    file.extend(struct.pack("<H", len(coordinates)))
    for x, y in coordinates:
        file.extend(struct.pack("<hh", int(round(x - min_x)), int(round(y - min_y))))


def _append_polyline(file, feature, min_x, min_y):
    color = (
        int(feature["color"], 16)
        if isinstance(feature["color"], str)
        else int(feature["color"])
    )
    width = int(feature["width"]) if feature["width"] is not None else 1
    max_zoom = (
        int(feature["maxzoom"])
        if feature["maxzoom"] not in ("", None)
        else 15
    )
    file.extend(
        struct.pack(
            "<HBBB",
            color,
            width,
            max_zoom,
            get_type_id(feature["type"]),
        )
    )
    file.extend(
        struct.pack(
            "<hhhh",
            int(round(feature["bbox"][0] - min_x)),
            int(round(feature["bbox"][1] - min_y)),
            int(round(feature["bbox"][2] - min_x)),
            int(round(feature["bbox"][3] - min_y)),
        )
    )
    coordinates = list(feature["geom"].coords)
    file.extend(struct.pack("<H", len(coordinates)))
    for x, y in coordinates:
        file.extend(struct.pack("<hh", int(round(x - min_x)), int(round(y - min_y))))


def _language_id(language, font_builder):
    if not language:
        return 0
    try:
        return font_builder.languages.index(language) + 1
    except ValueError:
        return 255


def _label_sections(polylines, min_x, min_y, font_builder):
    strings: list[str] = []
    string_ids: dict[str, int] = {}
    string_bytes = 0
    runs: list[dict] = []
    run_ids: dict[tuple[int, str | None, int], int] = {}
    labels: list[dict] = []
    candidate_total = 0

    def string_id(text):
        nonlocal string_bytes
        existing = string_ids.get(text)
        if existing is not None:
            return existing
        encoded = text.encode("utf-8")
        if not encoded or len(encoded) > 255:
            raise MapFormatError("label string length is outside FMB v3 limits")
        if len(strings) >= MAX_BLOCK_STRINGS or string_bytes + len(encoded) > MAX_BLOCK_STRING_BYTES:
            raise MapFormatError("label string table exceeds FMB v3 limits")
        strings.append(text)
        identifier = len(strings)
        string_ids[text] = identifier
        string_bytes += len(encoded)
        return identifier

    def shaped_run_ids(text_id, text, language):
        shaped = font_builder.shape(text, language)
        identifiers = []
        for shaped_run in shaped:
            # The same Unicode spelling can require different glyph forms or
            # shaping rules in different languages (notably CJK). Keep the
            # semantic string deduplicated, but do not alias its language-
            # specific shaped runs.
            key = (text_id, language, shaped_run.size_id)
            identifier = run_ids.get(key)
            if identifier is None:
                if len(runs) >= MAX_BLOCK_RUNS:
                    raise MapFormatError("shaped-run table exceeds FMB v3 limits")
                runs.append(
                    {
                        "string_id": text_id,
                        "size_id": shaped_run.size_id,
                        "glyphs": shaped_run.glyphs,
                    }
                )
                identifier = len(runs)
                run_ids[key] = identifier
            identifiers.append(identifier)
        if len(identifiers) != 3:
            raise MapFormatError("every FMB v3 string requires three shaped runs")
        return tuple(identifiers)

    for polyline_index, feature in enumerate(polylines):
        variants = feature.get("label_variants") or []
        candidates = feature.get("label_candidates") or []
        if not variants or not candidates:
            continue
        if len(labels) >= MAX_BLOCK_LABELS or len(variants) > MAX_LABEL_VARIANTS:
            raise MapFormatError("road-label table exceeds FMB v3 limits")
        candidate_total += len(candidates)
        if candidate_total > MAX_BLOCK_CANDIDATES or len(candidates) > 255:
            raise MapFormatError("label candidate count exceeds FMB v3 limits")

        encoded_variants = []
        for variant in variants:
            kind = _VARIANT_KIND.get(variant.get("kind"))
            if kind is None:
                raise MapFormatError("unknown road-label variant kind")
            text = variant["text"]
            language = variant.get("language")
            text_id = string_id(text)
            encoded_variants.append(
                {
                    "kind": kind,
                    "language_id": _language_id(language, font_builder),
                    "string_id": text_id,
                    "run_ids": shaped_run_ids(text_id, text, language),
                }
            )

        primary = variants[0]["text"].encode("utf-8")
        repeat_group = zlib.crc32(primary) & 0xFFFF or 1
        rank = int(feature.get("label_rank", 6))
        max_zoom = label_max_zoom(rank)
        encoded_candidates = []
        for candidate in candidates:
            coordinates = (*candidate["start"], *candidate["end"])
            local = (
                int(round(coordinates[0] - min_x)),
                int(round(coordinates[1] - min_y)),
                int(round(coordinates[2] - min_x)),
                int(round(coordinates[3] - min_y)),
            )
            if any(value < -32768 or value > 32767 for value in local):
                raise MapFormatError("label candidate coordinate exceeds int16")
            encoded_candidates.append(
                (*local, int(candidate["quality"]), int(candidate.get("flags", 0)))
            )
        labels.append(
            {
                "polyline_index": polyline_index,
                "rank": rank,
                "min_zoom": 0,
                "max_zoom": max_zoom,
                "repeat_group": repeat_group,
                "variants": encoded_variants,
                "candidates": encoded_candidates,
            }
        )

    string_section = bytearray(struct.pack("<H", len(strings)))
    for text in strings:
        encoded = text.encode("utf-8")
        string_section.extend(struct.pack("<H", len(encoded)))
        string_section.extend(encoded)

    run_section = bytearray(struct.pack("<H", len(runs)))
    for run in runs:
        glyphs = run["glyphs"]
        run_section.extend(
            struct.pack("<HBB", run["string_id"], run["size_id"], len(glyphs))
        )
        for glyph in glyphs:
            run_section.extend(
                _RUN_GLYPH.pack(
                    glyph.glyph_id,
                    glyph.x_offset,
                    glyph.y_offset,
                    glyph.x_advance,
                )
            )

    label_section = bytearray(struct.pack("<IH", font_builder.profile_fingerprint, len(labels)))
    for label in labels:
        label_section.extend(
            _LABEL_FIXED.pack(
                label["polyline_index"],
                label["rank"],
                label["min_zoom"],
                label["max_zoom"],
                label["repeat_group"],
                len(label["variants"]),
                len(label["candidates"]),
            )
        )
        for variant in label["variants"]:
            label_section.extend(
                _LABEL_VARIANT.pack(
                    variant["kind"],
                    variant["language_id"],
                    variant["string_id"],
                    *variant["run_ids"],
                )
            )
        for candidate in label["candidates"]:
            label_section.extend(_LABEL_CANDIDATE.pack(*candidate))

    return (
        (FMB_V3_SECTION_STRINGS, bytes(string_section)),
        (FMB_V3_SECTION_RUNS, bytes(run_section)),
        (FMB_V3_SECTION_ROAD_LABELS, bytes(label_section)),
    ), {
        "strings": len(strings),
        "stringBytes": string_bytes,
        "runs": len(runs),
        "labels": len(labels),
        "candidates": candidate_total,
    }


def encode_building_section(records, *, allow_dense=False):
    maximum_records = MAX_DENSE_BLOCK_BUILDINGS if allow_dense else MAX_BLOCK_BUILDINGS
    if len(records) > maximum_records:
        raise MapFormatLimitError(
            "building record count exceeds FMB v4 limits",
            subtype=LIMIT_SUBTYPE_BUILDING_RECORDS,
            measured=len(records),
            limit=maximum_records,
        )
    maximum_points = MAX_DENSE_BUILDING_POINTS if allow_dense else MAX_BUILDING_POINTS
    total_points = 0
    section = bytearray(_BUILDING_SECTION_HEADER.pack(len(records), 0, 0))
    for record in records:
        rings = record["rings"]
        if not 1 <= len(rings) <= MAX_BUILDING_RINGS:
            raise MapFormatError("building ring count exceeds FMB v4 limits")
        height_dm = int(record["height_dm"])
        minimum_height_dm = int(record["minimum_height_dm"])
        provenance = int(record["provenance"])
        bbox = tuple(int(value) for value in record["bbox"])
        if (
            int(record["type_id"]) != 100
            or int(record["flags"]) not in {0, 1, 2}
            or not 0 <= provenance <= 4
            or not 0 <= minimum_height_dm < height_dm <= 65535
            or len(bbox) != 4
            or any(value < -32768 or value > 32767 for value in bbox)
            or bbox[0] > bbox[2]
            or bbox[1] > bbox[3]
        ):
            raise MapFormatError("building record metadata is invalid")
        section.extend(
            _BUILDING_FIXED.pack(
                int(record["type_id"]),
                int(record["flags"]),
                provenance,
                0,
                height_dm,
                minimum_height_dm,
                *bbox,
                len(rings),
            )
        )
        for ring in rings:
            points = list(ring["points"])
            walls = list(ring["walls"])
            flags = int(ring.get("flags", 0))
            if (
                not 3 <= len(points) <= 65535
                or len(walls) != len(points)
                or flags not in {0, 1}
                or (int(record["flags"]) & 2 and any(walls))
                or any(
                    value < -32768 or value > 32767
                    for point in points
                    for value in point
                )
            ):
                raise MapFormatError("building ring is invalid")
            total_points += len(points)
            if total_points > maximum_points:
                raise MapFormatLimitError(
                    "building point count exceeds FMB v4 limits",
                    subtype=LIMIT_SUBTYPE_BUILDING_POINTS,
                    measured=sum(
                        len(item["points"])
                        for building in records
                        for item in building["rings"]
                    ),
                    limit=maximum_points,
                )
            section.extend(_BUILDING_RING.pack(len(points), flags, 0))
            for x, y in points:
                section.extend(struct.pack("<hh", x, y))
            mask = bytearray((len(points) + 7) // 8)
            for index, enabled in enumerate(walls):
                if enabled:
                    mask[index // 8] |= 1 << (index % 8)
            section.extend(mask)
    _BUILDING_SECTION_HEADER.pack_into(section, 0, len(records), 0, total_points)
    return bytes(section), {
        "buildings": len(records),
        "buildingPoints": total_points,
        "buildingBytes": len(section),
    }


def _validated_building_section(section, metadata, *, allow_dense):
    if not isinstance(section, bytes) or len(section) < _BUILDING_SECTION_HEADER.size:
        raise MapFormatError("preencoded building section is invalid")
    if not isinstance(metadata, dict) or set(metadata) != {
        "buildings",
        "buildingPoints",
        "buildingBytes",
    }:
        raise MapFormatError("preencoded building metadata is invalid")
    record_count, reserved, point_count = _BUILDING_SECTION_HEADER.unpack_from(section)
    maximum_records = MAX_DENSE_BLOCK_BUILDINGS if allow_dense else MAX_BLOCK_BUILDINGS
    if record_count > maximum_records:
        raise MapFormatLimitError(
            "building record count exceeds FMB v4 limits",
            subtype=LIMIT_SUBTYPE_BUILDING_RECORDS,
            measured=record_count,
            limit=maximum_records,
        )
    maximum_points = MAX_DENSE_BUILDING_POINTS if allow_dense else MAX_BUILDING_POINTS
    if point_count > maximum_points:
        raise MapFormatLimitError(
            "building point count exceeds FMB v4 limits",
            subtype=LIMIT_SUBTYPE_BUILDING_POINTS,
            measured=point_count,
            limit=maximum_points,
        )
    if (
        reserved != 0
        or metadata["buildings"] != record_count
        or metadata["buildingPoints"] != point_count
        or metadata["buildingBytes"] != len(section)
        or any(
            isinstance(value, bool) or not isinstance(value, int) or value < 0
            for value in metadata.values()
        )
    ):
        raise MapFormatError("preencoded building section does not match metadata")
    return section, dict(metadata)


def _record_bbox_union(records):
    boxes = [tuple(int(value) for value in record["bbox"]) for record in records]
    return (
        min(box[0] for box in boxes),
        min(box[1] for box in boxes),
        max(box[2] for box in boxes),
        max(box[3] for box in boxes),
    )


def encode_building_pages(pages):
    """Encode one block's building pages as an FMD1 sidecar.

    ``pages`` is a list of non-empty record lists in canonical page order.
    Every page is an FMB v4 building section within the standard per-block
    limits, so a reader validates and indexes it exactly like the building
    section of an ordinary block. The directory gives each page's byte range,
    CRC-32, record count and the exact union of its records' bounds, which
    readers use to keep only nearby pages resident.
    """
    if not 1 <= len(pages) <= MAX_BUILDING_PAGES:
        raise MapFormatLimitError(
            "building page count exceeds FMD1 limits",
            subtype=LIMIT_SUBTYPE_BUILDING_PAGES,
            measured=len(pages),
            limit=MAX_BUILDING_PAGES,
        )
    encoded = []
    total_records = 0
    total_points = 0
    for page in pages:
        if not page:
            raise MapFormatError("building page is empty")
        section, metadata = encode_building_section(page)
        if len(section) > MAX_BUILDING_PAGE_BYTES:
            raise MapFormatLimitError(
                "building page exceeds the FMD1 page byte limit",
                subtype=LIMIT_SUBTYPE_BLOCK_BYTES,
                measured=len(section),
                limit=MAX_BUILDING_PAGE_BYTES,
            )
        encoded.append((section, metadata, _record_bbox_union(page)))
        total_records += metadata["buildings"]
        total_points += metadata["buildingPoints"]
    offset = _FMD_HEADER.size + _FMD_PAGE_ENTRY.size * len(encoded)
    total_bytes = offset + sum(len(section) for section, _, _ in encoded)
    if total_bytes > MAX_BUILDING_PAGE_FILE_BYTES:
        raise MapFormatLimitError(
            "building pages exceed the FMD1 file byte limit",
            subtype=LIMIT_SUBTYPE_BLOCK_BYTES,
            measured=total_bytes,
            limit=MAX_BUILDING_PAGE_FILE_BYTES,
        )
    data = bytearray(
        _FMD_HEADER.pack(
            FMD_MAGIC, FMD_VERSION, 0, len(encoded), total_records, total_points
        )
    )
    for section, metadata, bbox in encoded:
        data.extend(
            _FMD_PAGE_ENTRY.pack(
                offset,
                len(section),
                zlib.crc32(section) & 0xFFFFFFFF,
                metadata["buildings"],
                0,
                *bbox,
            )
        )
        offset += len(section)
    for section, _, _ in encoded:
        data.extend(section)
    return bytes(data), {
        "buildings": total_records,
        "buildingPoints": total_points,
        "buildingBytes": len(data),
        "buildingPages": len(encoded),
    }


def decode_building_section(section):
    """Decode an encoded FMB v4 building section back into producer records.

    Used to page a cached block whose assembled FMB would exceed the block
    byte limit. The result re-encodes to the same bytes.
    """
    if not isinstance(section, bytes) or len(section) < _BUILDING_SECTION_HEADER.size:
        raise MapFormatError("building section is truncated")
    record_count, reserved, declared_points = _BUILDING_SECTION_HEADER.unpack_from(section)
    if reserved != 0:
        raise MapFormatError("building section header is invalid")
    cursor = _BUILDING_SECTION_HEADER.size
    records = []
    try:
        for _ in range(record_count):
            (
                type_id,
                flags,
                provenance,
                record_reserved,
                height_dm,
                minimum_height_dm,
                minimum_x,
                minimum_y,
                maximum_x,
                maximum_y,
                ring_count,
            ) = _BUILDING_FIXED.unpack_from(section, cursor)
            cursor += _BUILDING_FIXED.size
            if record_reserved != 0:
                raise MapFormatError("building record is invalid")
            rings = []
            for _ in range(ring_count):
                point_count, ring_flags, ring_reserved = _BUILDING_RING.unpack_from(section, cursor)
                cursor += _BUILDING_RING.size
                if ring_reserved != 0:
                    raise MapFormatError("building ring is invalid")
                points = [
                    struct.unpack_from("<hh", section, cursor + index * 4)
                    for index in range(point_count)
                ]
                cursor += 4 * point_count
                mask = section[cursor:cursor + (point_count + 7) // 8]
                if len(mask) != (point_count + 7) // 8:
                    raise MapFormatError("building wall mask is truncated")
                cursor += len(mask)
                rings.append(
                    {
                        "flags": ring_flags,
                        "points": points,
                        "walls": [bool(mask[index // 8] >> (index % 8) & 1) for index in range(point_count)],
                    }
                )
            records.append(
                {
                    "type_id": type_id,
                    "flags": flags,
                    "provenance": provenance,
                    "height_dm": height_dm,
                    "minimum_height_dm": minimum_height_dm,
                    "bbox": (minimum_x, minimum_y, maximum_x, maximum_y),
                    "rings": rings,
                }
            )
    except struct.error as exc:
        raise MapFormatError("building section is truncated") from exc
    if cursor != len(section) or sum(
        len(ring["points"]) for item in records for ring in item["rings"]
    ) != declared_points:
        raise MapFormatError("building section length or point count is invalid")
    return records


def building_pages_metadata(data):
    """Return the totals of an FMD1 sidecar after checking its framing.

    This checks the header, the canonical directory layout and every page's
    CRC-32; record-level validation belongs to the readers and the backend.
    """
    if not isinstance(data, bytes) or len(data) < _FMD_HEADER.size:
        raise MapFormatError("building pages are truncated")
    if len(data) > MAX_BUILDING_PAGE_FILE_BYTES:
        raise MapFormatError("building pages exceed the FMD1 file byte limit")
    magic, version, reserved, page_count, records, points = _FMD_HEADER.unpack_from(data)
    if (
        magic != FMD_MAGIC
        or version != FMD_VERSION
        or reserved != 0
        or not 1 <= page_count <= MAX_BUILDING_PAGES
    ):
        raise MapFormatError("building page header is invalid")
    offset = _FMD_HEADER.size + _FMD_PAGE_ENTRY.size * page_count
    if offset > len(data):
        raise MapFormatError("building page directory is truncated")
    page_records = 0
    page_points = 0
    for index in range(page_count):
        (
            page_offset,
            length,
            crc,
            record_count,
            entry_reserved,
            minimum_x,
            minimum_y,
            maximum_x,
            maximum_y,
        ) = _FMD_PAGE_ENTRY.unpack_from(data, _FMD_HEADER.size + index * _FMD_PAGE_ENTRY.size)
        if (
            page_offset != offset
            or not _BUILDING_SECTION_HEADER.size <= length <= MAX_BUILDING_PAGE_BYTES
            or length > len(data) - offset
            or entry_reserved != 0
            or not 1 <= record_count <= MAX_BLOCK_BUILDINGS
            or minimum_x > maximum_x
            or minimum_y > maximum_y
            or zlib.crc32(data[offset:offset + length]) & 0xFFFFFFFF != crc
        ):
            raise MapFormatError("building page directory is invalid")
        section_records, _, section_points = _BUILDING_SECTION_HEADER.unpack_from(data, offset)
        if section_records != record_count:
            raise MapFormatError("building page record count differs from its directory")
        page_records += section_records
        page_points += section_points
        offset += length
    if offset != len(data) or page_records != records or page_points != points:
        raise MapFormatError("building page totals or length are invalid")
    return {
        "buildings": records,
        "buildingPoints": points,
        "buildingBytes": len(data),
        "buildingPages": page_count,
    }


# Retain the private name for existing fixture and compatibility imports.
_building_section = encode_building_section


def _poi_value(record, key):
    if isinstance(record, dict):
        return record[key]
    return getattr(record, key)


def encode_poi_section(records):
    if records is None:
        raise PoiMapFormatError("target-5 POI records are required")
    records = list(records)
    if len(records) > MAX_BLOCK_POIS:
        raise PoiMapFormatLimitError(
            "POI record count exceeds FMB v6 limits",
            subtype=LIMIT_SUBTYPE_POI_RECORDS,
            measured=len(records),
            limit=MAX_BLOCK_POIS,
        )
    category_mask = 0
    encoded_records = bytearray()
    previous = None
    category_counts = [0, 0, 0, 0, 0]
    for record in records:
        values = tuple(
            _poi_value(record, key)
            for key in (
                "local_x",
                "local_y",
                "category",
                "maximum_zoom",
                "rank",
                "flags",
            )
        )
        local_x, local_y, category, maximum_zoom, rank, flags = values
        if (
            any(type(value) is not int for value in values)
            or not 0 <= local_x <= 4095
            or not 0 <= local_y <= 4095
            or not 1 <= category <= 5
            or not 0 <= maximum_zoom <= 5
            or not 0 <= rank <= 3
            or flags != 0
        ):
            raise PoiMapFormatError("POI record is invalid")
        ordering = (local_x, local_y, category, rank, maximum_zoom, flags)
        if previous is not None and ordering < previous:
            raise PoiMapFormatError("POI records are not canonically ordered")
        previous = ordering
        category_mask |= 1 << (category - 1)
        category_counts[category - 1] += 1
        encoded_records.extend(_POI_RECORD.pack(*values))
    section = bytearray(
        _POI_SECTION_HEADER.pack(len(records), _POI_RECORD.size, category_mask)
    )
    section.extend(encoded_records)
    return bytes(section), {
        "pois": len(records),
        "poiBytes": len(section),
        "poiCategoryMask": category_mask,
        "shopsCount": category_counts[0],
        "restaurantsAndCafesCount": category_counts[1],
        "publicToiletsCount": category_counts[2],
        "gasStationsCount": category_counts[3],
        "bicycleServicesCount": category_counts[4],
    }


def _append_directory(data, magic, sections):
    if len(magic) != 4 or not 1 <= len(sections) <= 255:
        raise MapFormatError("extension directory header is invalid")
    directory_offset = len(data)
    data.extend(_DIRECTORY_HEADER.pack(magic, len(sections)))
    section_offset = (
        directory_offset
        + _DIRECTORY_HEADER.size
        + len(sections) * _DIRECTORY_ENTRY.size
    )
    entries = bytearray()
    payload = bytearray()
    for expected_type, (section_type, section) in enumerate(sections, start=1):
        if section_type != expected_type or not section:
            raise MapFormatError("extension sections are not canonical")
        entries.extend(
            _DIRECTORY_ENTRY.pack(
                section_type,
                FMB_V3_CRITICAL_SECTION,
                0,
                section_offset,
                len(section),
                zlib.crc32(section) & 0xFFFFFFFF,
            )
        )
        payload.extend(section)
        section_offset += len(section)
    data.extend(entries)
    data.extend(payload)


def write_fmb(
    path,
    polygons,
    polylines,
    min_x,
    min_y,
    *,
    renderer_target,
    font_builder=None,
    building_records=None,
    building_section=None,
    building_metadata=None,
    poi_records=None,
    allow_dense_buildings=False,
):
    """Write vector FMB v2-v4 or combined FMB v6 with empty contour storage.

    Approved elevation composition replaces section 5 later, preserving POIs.
    Target 4 is composed from target-3 vectors by the existing topography stage.
    """

    if type(renderer_target) is not int or renderer_target not in {1, 2, 3, 5}:
        raise MapFormatError("renderer target is unsupported")
    if allow_dense_buildings and renderer_target != 3:
        raise MapFormatError("dense building blocks require renderer target 3")
    if building_records is not None and building_section is not None:
        raise MapFormatError("building records and preencoded section are mutually exclusive")
    has_buildings = building_records is not None or building_section is not None
    if renderer_target >= 3 and not has_buildings:
        raise MapFormatError("renderer target requires a building section")
    if renderer_target < 3 and has_buildings:
        raise MapFormatError("renderer target does not support buildings")
    if renderer_target >= 2 and font_builder is None:
        raise MapFormatError("renderer target requires the street-label font/profile")
    if renderer_target == 1 and font_builder is not None:
        raise MapFormatError("renderer target 1 does not support labels")
    if has_buildings and font_builder is None:
        raise MapFormatError("FMB v4 requires the street-label font/profile")
    if building_section is None and building_metadata is not None:
        raise MapFormatError("preencoded building metadata requires a section")
    if renderer_target == 5 and poi_records is None:
        raise PoiMapFormatError("renderer target 5 requires a POI section")
    if renderer_target != 5 and poi_records is not None:
        raise PoiMapFormatError("renderer target does not support POIs")
    if len(polygons) + len(polylines) > MAX_BLOCK_FEATURES:
        raise MapFormatLimitError(
            "base polygon and line counts exceed the tile feature limit",
            subtype=LIMIT_SUBTYPE_BASE_FEATURES,
            measured=len(polygons) + len(polylines),
            limit=MAX_BLOCK_FEATURES,
        ).with_block(min_x, min_y)
    version = renderer_target + 1
    data = bytearray(b"FMB" + bytes((version,)))
    data.extend(struct.pack("<H", len(polygons)))
    for feature in polygons:
        _append_polygon(data, feature, min_x, min_y)
    data.extend(struct.pack("<H", len(polylines)))
    for feature in polylines:
        _append_polyline(data, feature, min_x, min_y)

    metadata = {
        "strings": 0,
        "stringBytes": 0,
        "runs": 0,
        "labels": 0,
        "candidates": 0,
        "buildings": 0,
        "buildingPoints": 0,
        "buildingBytes": 0,
        "pois": 0,
        "poiBytes": 0,
        "poiCategoryMask": 0,
        "shopsCount": 0,
        "restaurantsAndCafesCount": 0,
        "publicToiletsCount": 0,
        "gasStationsCount": 0,
        "bicycleServicesCount": 0,
    }
    if font_builder is not None:
        sections, metadata = _label_sections(
            polylines, min_x, min_y, font_builder
        )
        metadata.update(
            {
                "buildings": 0,
                "buildingPoints": 0,
                "buildingBytes": 0,
                "pois": 0,
                "poiBytes": 0,
                "poiCategoryMask": 0,
                "shopsCount": 0,
                "restaurantsAndCafesCount": 0,
                "publicToiletsCount": 0,
                "gasStationsCount": 0,
                "bicycleServicesCount": 0,
            }
        )
        if renderer_target >= 3:
            if building_section is None:
                encoded_section, encoded_metadata = encode_building_section(
                    building_records, allow_dense=allow_dense_buildings
                )
            else:
                encoded_section, encoded_metadata = _validated_building_section(
                    building_section,
                    building_metadata,
                    allow_dense=allow_dense_buildings,
                )
            sections = (*sections, (FMB_V4_SECTION_BUILDINGS, encoded_section))
            metadata.update(encoded_metadata)
            if renderer_target == 5:
                poi_section, poi_metadata = encode_poi_section(poi_records)
                sections = (
                    *sections,
                    (FMB_V5_SECTION_CONTOURS, struct.pack("<BBHHHI", 1, 0, 20, 100, 0, 0)),
                    (FMB_V6_SECTION_POIS, poi_section),
                )
                metadata.update(poi_metadata)
                _append_directory(data, b"EXT6", sections)
            else:
                _append_directory(data, b"EXT4", sections)
        else:
            _append_directory(data, b"EXT3", sections)

    if len(data) > MAX_BLOCK_BYTES:
        raise MapFormatLimitError(
            "FMB block exceeds the 2 MiB renderer limit",
            subtype=LIMIT_SUBTYPE_BLOCK_BYTES,
            measured=len(data),
            limit=MAX_BLOCK_BYTES,
        ).with_block(min_x, min_y)
    with open(path, "wb") as file:
        file.write(data)
    return {"bytes": len(data), "version": version, **metadata}
