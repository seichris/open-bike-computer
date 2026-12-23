from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
import struct
import unicodedata
import zlib

from .map_labels import normalize_language_tag


MAX_FMB_BYTES = 2 * 1024 * 1024
MAX_BASE_FEATURES = 16384
MAX_FMA_BYTES = 16 * 1024 * 1024
MAX_STRINGS = 4096
MAX_STRING_BYTES = 256 * 1024
MAX_RUNS = 12288
MAX_LABELS = 8192
MAX_CANDIDATES = 16384
MAX_GLYPHS_PER_RUN = 192
MAX_GLYPH_RECORDS = 24576
MAX_GLYPH_DIMENSION = 96
MAX_BUILDINGS = 12288
MAX_DENSE_BUILDINGS = 20480
MAX_BUILDING_RINGS = 32
MAX_BUILDING_POINTS = 131072
MAX_DENSE_BUILDING_POINTS = 147456
MAX_POIS = 16384
# FMD1 building pages (docs/fmd-building-pages.md). Each page is an FMB v4
# building section within the standard building limits above.
BUILDING_PAGES_READER_FEATURE = "building-pages"
FMD_MAGIC = b"FMD1"
FMD_VERSION = 1
MAX_BUILDING_PAGES = 1024
MAX_BUILDING_PAGE_BYTES = MAX_FMB_BYTES
MAX_BUILDING_PAGE_FILE_BYTES = 16 * 1024 * 1024
# Renderer targets whose blocks carry buildings and may therefore page them.
BUILDING_PAGE_RENDERER_FORMAT_VERSIONS = frozenset({3, 4, 5})
_FMD_HEADER = struct.Struct("<4sBBHII")
_FMD_PAGE_ENTRY = struct.Struct("<IIIHHhhhh")

_FMA_HEADER = struct.Struct("<4sBBBBIIIIII")
_FMA_FACE_PREFIX = struct.Struct("<BBH32s")
_FMA_GLYPH = struct.Struct("<HBBhhhHHHIIII")


@dataclass(frozen=True)
class FontMetadata:
    profile_fingerprint: int
    glyph_count: int
    language_count: int


@dataclass(frozen=True)
class BlockMetadata:
    profile_fingerprint: int
    maximum_glyph_id: int
    maximum_language_id: int
    building_records: int = 0
    building_provenance: tuple[int, int, int, int, int] = (0, 0, 0, 0, 0)
    contour_records: int = 0
    contour_points: int = 0
    contour_intervals: tuple[int, int] = (0, 0)
    poi_records: int = 0
    poi_categories: tuple[int, int, int, int, int] = (0, 0, 0, 0, 0)
    dense_buildings: bool = False


def _take(data: bytes, offset: int, amount: int, context: str) -> tuple[bytes, int]:
    if amount < 0 or offset < 0 or amount > len(data) - offset:
        raise ValueError(f"{context} is truncated")
    return data[offset:offset + amount], offset + amount


def _u16(data: bytes, offset: int) -> int:
    return struct.unpack_from("<H", data, offset)[0]


def _u32(data: bytes, offset: int) -> int:
    return struct.unpack_from("<I", data, offset)[0]


def _validate_rle(encoded: bytes, expected_pixels: int) -> None:
    cursor = 0
    pixels = 0
    while cursor < len(encoded):
        control = encoded[cursor]
        cursor += 1
        count = (control & 0x7F) + 1
        if count > expected_pixels - pixels:
            raise ValueError("FMA1 bitmap RLE expands past its dimensions")
        if control & 0x80:
            if cursor >= len(encoded) or encoded[cursor] > 15:
                raise ValueError("FMA1 repeat run is invalid")
            cursor += 1
        else:
            literals, cursor = _take(encoded, cursor, count, "FMA1 literal run")
            if any(value > 15 for value in literals):
                raise ValueError("FMA1 literal run contains non-4-bit alpha")
        pixels += count
    if pixels != expected_pixels:
        raise ValueError("FMA1 bitmap RLE has the wrong decoded length")


def validate_fma1(path: Path) -> FontMetadata:
    data = path.read_bytes()
    if len(data) > MAX_FMA_BYTES or len(data) < _FMA_HEADER.size:
        raise ValueError("street-labels.fma has an invalid byte length")
    (
        magic,
        version,
        size_count,
        language_count,
        face_count,
        fingerprint,
        record_count,
        language_bytes,
        face_bytes,
        index_bytes,
        payload_bytes,
    ) = _FMA_HEADER.unpack_from(data)
    if magic != b"FMA1" or version != 1 or size_count != 3:
        raise ValueError("street-labels.fma has an invalid FMA1 header")
    if language_count > 3 or face_count == 0 or face_count > 16:
        raise ValueError("street-labels.fma has invalid language/face counts")
    if record_count > MAX_GLYPH_RECORDS or record_count % 3:
        raise ValueError("street-labels.fma has an invalid glyph record count")
    if index_bytes != record_count * _FMA_GLYPH.size:
        raise ValueError("street-labels.fma has an invalid glyph index length")
    expected_size = (
        _FMA_HEADER.size + language_bytes + face_bytes + index_bytes + payload_bytes
    )
    if expected_size != len(data):
        raise ValueError("street-labels.fma has trailing or missing bytes")

    offset = _FMA_HEADER.size
    language_table, offset = _take(data, offset, language_bytes, "FMA1 languages")
    language_offset = 0
    languages: list[str] = []
    while language_offset < len(language_table):
        length = language_table[language_offset]
        language_offset += 1
        raw, language_offset = _take(
            language_table, language_offset, length, "FMA1 language"
        )
        try:
            tag = raw.decode("ascii")
        except UnicodeDecodeError as exc:
            raise ValueError("FMA1 language is not ASCII") from exc
        if not tag or normalize_language_tag(tag) != tag or tag in languages:
            raise ValueError("FMA1 language is not unique canonical BCP-47")
        languages.append(tag)
    if len(languages) != language_count:
        raise ValueError("FMA1 language count does not match its table")

    face_table, offset = _take(data, offset, face_bytes, "FMA1 faces")
    face_offset = 0
    face_ids: set[int] = set()
    for _ in range(face_count):
        prefix, face_offset = _take(
            face_table, face_offset, _FMA_FACE_PREFIX.size, "FMA1 face"
        )
        face_id, _collection_index, name_bytes, _font_hash = _FMA_FACE_PREFIX.unpack(prefix)
        name, face_offset = _take(face_table, face_offset, name_bytes, "FMA1 face name")
        if face_id in face_ids or not name or any(value < 0x20 or value > 0x7E for value in name):
            raise ValueError("FMA1 face metadata is invalid")
        face_ids.add(face_id)
    if face_offset != len(face_table):
        raise ValueError("FMA1 face table has trailing bytes")

    index, offset = _take(data, offset, index_bytes, "FMA1 glyph index")
    payload, offset = _take(data, offset, payload_bytes, "FMA1 bitmap payload")
    if offset != len(data):
        raise ValueError("street-labels.fma has trailing bytes")
    expected_payload_offset = 0
    bitmap_ranges: list[tuple[int, int, int]] = []
    for record_index in range(record_count):
        values = _FMA_GLYPH.unpack_from(index, record_index * _FMA_GLYPH.size)
        (
            glyph_id,
            face_id,
            size_id,
            _bearing_x,
            _bearing_y,
            _advance,
            width,
            height,
            reserved,
            fill_offset,
            fill_length,
            distance_offset,
            distance_length,
        ) = values
        if glyph_id != record_index // 3 + 1 or size_id != record_index % 3:
            raise ValueError("FMA1 glyph records are not canonically ordered")
        if face_id not in face_ids or not 1 <= width <= MAX_GLYPH_DIMENSION or not 1 <= height <= MAX_GLYPH_DIMENSION:
            raise ValueError("FMA1 glyph metadata is invalid")
        if reserved != 0 or fill_length == 0 or distance_length == 0:
            raise ValueError("FMA1 glyph bitmap ranges are invalid")
        if fill_offset != expected_payload_offset or distance_offset != fill_offset + fill_length:
            raise ValueError("FMA1 bitmap ranges are not canonical")
        if distance_offset > len(payload) or distance_length > len(payload) - distance_offset:
            raise ValueError("FMA1 bitmap range is out of bounds")
        pixels = width * height
        bitmap_ranges.append((fill_offset, fill_length, pixels))
        bitmap_ranges.append((distance_offset, distance_length, pixels))
        expected_payload_offset = distance_offset + distance_length
    if expected_payload_offset != len(payload):
        raise ValueError("FMA1 bitmap payload has unreferenced bytes")
    for start, length, pixels in bitmap_ranges:
        _validate_rle(payload[start:start + length], pixels)
    return FontMetadata(fingerprint, record_count // 3, language_count)


def _parse_base_geometry(data: bytes) -> tuple[int, int]:
    offset = 4
    counts, offset = _take(data, offset, 2, "FMB polygon count")
    polygon_count = _u16(counts, 0)
    if polygon_count > MAX_BASE_FEATURES:
        raise ValueError("FMB polygon count exceeds its bound")
    for _ in range(polygon_count):
        _fixed, offset = _take(data, offset, 12, "FMB polygon")
        count_bytes, offset = _take(data, offset, 2, "FMB polygon point count")
        point_count = _u16(count_bytes, 0)
        _points, offset = _take(data, offset, point_count * 4, "FMB polygon points")
    counts, offset = _take(data, offset, 2, "FMB polyline count")
    polyline_count = _u16(counts, 0)
    if polyline_count > MAX_BASE_FEATURES - polygon_count:
        raise ValueError("FMB polygon and polyline counts exceed the combined feature limit")
    for _ in range(polyline_count):
        _fixed, offset = _take(data, offset, 13, "FMB polyline")
        count_bytes, offset = _take(data, offset, 2, "FMB polyline point count")
        point_count = _u16(count_bytes, 0)
        _points, offset = _take(data, offset, point_count * 4, "FMB polyline points")
    return offset, polyline_count


def _validate_label_text(raw: bytes) -> str:
    try:
        text = raw.decode("utf-8", errors="strict")
    except UnicodeDecodeError as exc:
        raise ValueError("FMB v3 string is not valid UTF-8") from exc
    if unicodedata.normalize("NFC", text) != text:
        raise ValueError("FMB v3 string is not NFC-normalized")
    if any(
        ord(character) == 0
        or ord(character) < 0x20
        or 0x7F <= ord(character) <= 0x9F
        or 0x202A <= ord(character) <= 0x202E
        for character in text
    ):
        raise ValueError("FMB v3 string contains an unsafe control")
    return text


def _validate_fmb_label_block(
    path: Path, version: int, *, allow_dense_buildings: bool = False,
) -> BlockMetadata:
    if version not in {3, 4, 5, 6}:
        raise ValueError("label block version is unsupported")
    data = path.read_bytes()
    expected_header = b"FMB" + bytes((version,))
    if len(data) > MAX_FMB_BYTES or len(data) < 4 or data[:4] != expected_header:
        raise ValueError(f"{path.name} is not a bounded FMB v{version} block")
    directory_offset, polyline_count = _parse_base_geometry(data)
    section_count = version
    directory_bytes = 8 + section_count * 16
    directory, _ = _take(
        data, directory_offset, directory_bytes, f"FMB v{version} directory"
    )
    expected_magic = b"EXT" + bytes((ord("0") + version,))
    if (
        directory[:4] != expected_magic
        or directory[4] != section_count
        or directory[5:8] != b"\0\0\0"
    ):
        raise ValueError(f"FMB v{version} extension directory is invalid")
    sections: list[bytes] = []
    expected_offset = directory_offset + directory_bytes
    for index in range(section_count):
        entry_offset = 8 + index * 16
        section_type, flags, reserved, offset, length, checksum = struct.unpack_from(
            "<BBHIII", directory, entry_offset
        )
        if section_type != index + 1 or flags != 1 or reserved != 0 or length == 0:
            raise ValueError(f"FMB v{version} section entry is invalid")
        if offset != expected_offset or length > len(data) - offset:
            raise ValueError(f"FMB v{version} sections are not contiguous and bounded")
        section = data[offset:offset + length]
        if zlib.crc32(section) & 0xFFFFFFFF != checksum:
            raise ValueError(f"FMB v{version} section CRC does not match")
        sections.append(section)
        expected_offset += length
    if expected_offset != len(data):
        raise ValueError(f"FMB v{version} block has trailing bytes")

    strings_section = sections[0]
    cursor = 0
    count_bytes, cursor = _take(strings_section, cursor, 2, "FMB v3 string count")
    string_count = _u16(count_bytes, 0)
    if string_count > MAX_STRINGS:
        raise ValueError("FMB v3 string count exceeds its bound")
    strings: list[str] = []
    body_bytes = 0
    for _ in range(string_count):
        length_bytes, cursor = _take(strings_section, cursor, 2, "FMB v3 string length")
        length = _u16(length_bytes, 0)
        if not 1 <= length <= 255:
            raise ValueError("FMB v3 string length is invalid")
        raw, cursor = _take(strings_section, cursor, length, "FMB v3 string")
        body_bytes += length
        if body_bytes > MAX_STRING_BYTES:
            raise ValueError("FMB v3 string bytes exceed their bound")
        strings.append(_validate_label_text(raw))
    if cursor != len(strings_section) or len(set(strings)) != len(strings):
        raise ValueError("FMB v3 string table is not canonical")

    runs_section = sections[1]
    cursor = 0
    count_bytes, cursor = _take(runs_section, cursor, 2, "FMB v3 run count")
    run_count = _u16(count_bytes, 0)
    if run_count > MAX_RUNS:
        raise ValueError("FMB v3 shaped-run count exceeds its bound")
    runs: list[tuple[int, int]] = []
    maximum_glyph_id = 0
    for _ in range(run_count):
        header, cursor = _take(runs_section, cursor, 4, "FMB v3 shaped run")
        string_id, size_id, glyph_count = struct.unpack("<HBB", header)
        if not 1 <= string_id <= string_count or size_id > 2 or not 1 <= glyph_count <= MAX_GLYPHS_PER_RUN:
            raise ValueError("FMB v3 shaped-run header is invalid")
        runs.append((string_id, size_id))
        for _ in range(glyph_count):
            glyph, cursor = _take(runs_section, cursor, 8, "FMB v3 shaped glyph")
            glyph_id = _u16(glyph, 0)
            if glyph_id == 0:
                raise ValueError("FMB v3 shaped run references glyph zero")
            maximum_glyph_id = max(maximum_glyph_id, glyph_id)
    if cursor != len(runs_section):
        raise ValueError("FMB v3 shaped-run table has trailing bytes")

    labels_section = sections[2]
    header, cursor = _take(labels_section, 0, 6, "FMB v3 label header")
    fingerprint, label_count = struct.unpack("<IH", header)
    if label_count > MAX_LABELS:
        raise ValueError("FMB v3 label count exceeds its bound")
    candidate_total = 0
    maximum_language_id = 0
    for _ in range(label_count):
        fixed, cursor = _take(labels_section, cursor, 9, "FMB v3 road label")
        polyline_index, rank, minimum_zoom, maximum_zoom, repeat_group, variant_count, candidate_count = struct.unpack(
            "<HBBBHBB", fixed
        )
        if polyline_index >= polyline_count or rank > 6 or minimum_zoom > maximum_zoom or repeat_group == 0:
            raise ValueError("FMB v3 road-label metadata is invalid")
        if not 1 <= variant_count <= 8 or candidate_count == 0:
            raise ValueError("FMB v3 road-label counts are invalid")
        candidate_total += candidate_count
        if candidate_total > MAX_CANDIDATES:
            raise ValueError("FMB v3 candidate count exceeds its bound")
        for _ in range(variant_count):
            variant, cursor = _take(labels_section, cursor, 10, "FMB v3 variant")
            kind, language_id, string_id, small, standard, large = struct.unpack(
                "<BBHHHH", variant
            )
            if kind > 3 or not 1 <= string_id <= string_count:
                raise ValueError("FMB v3 label variant is invalid")
            if language_id not in {0, 255}:
                maximum_language_id = max(maximum_language_id, language_id)
            for size_id, run_id in enumerate((small, standard, large)):
                if not 1 <= run_id <= run_count or runs[run_id - 1] != (string_id, size_id):
                    raise ValueError("FMB v3 label variant has an invalid run reference")
        for _ in range(candidate_count):
            candidate, cursor = _take(labels_section, cursor, 10, "FMB v3 candidate")
            if candidate[9] != 0:
                raise ValueError("FMB v3 candidate flags are invalid")
    if cursor != len(labels_section):
        raise ValueError("FMB v3 label table has trailing bytes")
    building_records, building_provenance, dense_buildings = (
        _validate_building_section(sections[3], allow_dense=allow_dense_buildings)
        if version >= 4
        else (0, (0, 0, 0, 0, 0), False)
    )
    poi_records, poi_categories = (
        _validate_poi_section(sections[5])
        if version == 6
        else (0, (0, 0, 0, 0, 0))
    )
    contours = None
    if version in {5, 6}:
        from .topography_artifacts import decode_contour_section
        contours = decode_contour_section(sections[4])
    return BlockMetadata(
        fingerprint,
        maximum_glyph_id,
        maximum_language_id,
        building_records,
        building_provenance,
        len(contours.contours) if contours else 0,
        contours.point_count if contours else 0,
        (contours.minor_interval_m, contours.index_interval_m) if contours else (0, 0),
        poi_records,
        poi_categories,
        dense_buildings,
    )


def validate_fmb3(path: Path) -> BlockMetadata:
    return _validate_fmb_label_block(path, 3)


def validate_fmb4(path: Path, *, allow_dense_buildings: bool = False) -> BlockMetadata:
    return _validate_fmb_label_block(path, 4, allow_dense_buildings=allow_dense_buildings)


def validate_fmb5(path: Path) -> BlockMetadata:
    return _validate_fmb_label_block(path, 5)


def validate_fmb6(path: Path) -> BlockMetadata:
    return _validate_fmb_label_block(path, 6)


def _validate_poi_section(section: bytes) -> tuple[int, tuple[int, int, int, int, int]]:
    header, cursor = _take(section, 0, 8, "FMB v6 POI header")
    record_count, record_size, category_mask = struct.unpack("<HHI", header)
    if (
        record_count > MAX_POIS
        or record_size != 8
        or category_mask & ~0x1F
        or len(section) != 8 + record_count * record_size
    ):
        raise ValueError("FMB v6 POI header is invalid")
    counts = [0, 0, 0, 0, 0]
    actual_mask = 0
    previous: tuple[int, int, int, int, int, int] | None = None
    for _ in range(record_count):
        raw, cursor = _take(section, cursor, 8, "FMB v6 POI record")
        local_x, local_y, category, maximum_zoom, rank, flags = struct.unpack(
            "<hhBBBB", raw
        )
        current = (local_x, local_y, category, rank, maximum_zoom, flags)
        if (
            not 0 <= local_x <= 4095
            or not 0 <= local_y <= 4095
            or not 1 <= category <= 5
            or maximum_zoom > 5
            or rank > 3
            or flags != 0
            or (previous is not None and current < previous)
        ):
            raise ValueError("FMB v6 POI record is invalid")
        previous = current
        counts[category - 1] += 1
        actual_mask |= 1 << (category - 1)
    if cursor != len(section) or category_mask != actual_mask:
        raise ValueError("FMB v6 POI section is not canonical")
    return record_count, tuple(counts)


def _validate_building_section(
    section: bytes, *, allow_dense: bool, bounds: list[int] | None = None,
) -> tuple[int, tuple[int, int, int, int, int], bool]:
    """Validate one FMB v4 building section.

    When ``bounds`` is a list it receives the union of the records' declared
    bounds as ``[min_x, min_y, max_x, max_y]``.
    """
    header, cursor = _take(section, 0, 8, "FMB v4 building header")
    record_count, reserved, declared_points = struct.unpack("<HHI", header)
    dense_buildings = (
        record_count > MAX_BUILDINGS or declared_points > MAX_BUILDING_POINTS
    )
    if dense_buildings and not allow_dense:
        raise ValueError("dense FMB v4 block requires the development building limit")
    maximum_records = MAX_DENSE_BUILDINGS if allow_dense else MAX_BUILDINGS
    maximum_points = MAX_DENSE_BUILDING_POINTS if allow_dense else MAX_BUILDING_POINTS
    if reserved != 0 or record_count > maximum_records or declared_points > maximum_points:
        raise ValueError("FMB v4 building header is invalid")
    actual_points = 0
    provenance_counts = [0, 0, 0, 0, 0]
    for _ in range(record_count):
        fixed, cursor = _take(section, cursor, 18, "FMB v4 building record")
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
        ) = struct.unpack("<BBBBHHhhhhH", fixed)
        if (
            type_id != 100
            or flags not in {0, 1, 2}
            or provenance > 4
            or record_reserved != 0
            or not 0 <= minimum_height_dm < height_dm
            or minimum_x > maximum_x
            or minimum_y > maximum_y
            or not 1 <= ring_count <= MAX_BUILDING_RINGS
        ):
            raise ValueError("FMB v4 building record is invalid")
        provenance_counts[provenance] += 1
        record_bounds = [32767, 32767, -32768, -32768]
        for ring_index in range(ring_count):
            ring_header, cursor = _take(section, cursor, 4, "FMB v4 building ring")
            point_count, ring_flags, ring_reserved = struct.unpack("<HBB", ring_header)
            if (
                not 3 <= point_count
                or ring_flags & ~1
                or ring_reserved != 0
                or (ring_index == 0 and ring_flags != 0)
                or (ring_index > 0 and ring_flags != 1)
                or point_count > maximum_points - actual_points
            ):
                raise ValueError("FMB v4 building ring is invalid")
            point_bytes, cursor = _take(
                section, cursor, point_count * 4, "FMB v4 building points"
            )
            actual_points += point_count
            for point_index in range(point_count):
                x, y = struct.unpack_from("<hh", point_bytes, point_index * 4)
                record_bounds[0] = min(record_bounds[0], x)
                record_bounds[1] = min(record_bounds[1], y)
                record_bounds[2] = max(record_bounds[2], x)
                record_bounds[3] = max(record_bounds[3], y)
            mask_bytes = (point_count + 7) // 8
            wall_mask, cursor = _take(
                section, cursor, mask_bytes, "FMB v4 building wall mask"
            )
            if flags & 2 and any(wall_mask):
                raise ValueError("FMB v4 flat base contains wall bits")
            used_bits = point_count % 8
            if used_bits and wall_mask[-1] & ~((1 << used_bits) - 1):
                raise ValueError("FMB v4 wall mask has non-canonical padding")
        if tuple(record_bounds) != (minimum_x, minimum_y, maximum_x, maximum_y):
            raise ValueError("FMB v4 building bounds do not match its rings")
        if bounds is not None:
            if not bounds:
                bounds.extend(record_bounds)
            else:
                bounds[0] = min(bounds[0], minimum_x)
                bounds[1] = min(bounds[1], minimum_y)
                bounds[2] = max(bounds[2], maximum_x)
                bounds[3] = max(bounds[3], maximum_y)
    if cursor != len(section) or actual_points != declared_points:
        raise ValueError("FMB v4 building section has trailing or missing data")
    return record_count, tuple(provenance_counts), dense_buildings


@dataclass(frozen=True)
class BuildingPagesMetadata:
    page_count: int
    building_records: int
    building_points: int
    building_provenance: tuple[int, int, int, int, int]


def validate_fmd1(data: bytes) -> BuildingPagesMetadata:
    """Validate an FMD1 building-page sidecar completely.

    The layout must be canonical (pages back to back in directory order, no
    gaps or trailing bytes), every page must pass the standard FMB v4
    building-section validation, its CRC-32 and record count must match the
    directory, and the directory bounds must be the exact union of the
    page's record bounds, which readers rely on to skip distant pages.
    """
    if not FMD_HEADER_SIZE <= len(data) <= MAX_BUILDING_PAGE_FILE_BYTES:
        raise ValueError("FMD1 building pages have an invalid length")
    magic, version, reserved, page_count, records, points = _FMD_HEADER.unpack_from(data)
    if (
        magic != FMD_MAGIC
        or version != FMD_VERSION
        or reserved != 0
        or not 1 <= page_count <= MAX_BUILDING_PAGES
    ):
        raise ValueError("FMD1 building page header is invalid")
    offset = _FMD_HEADER.size + _FMD_PAGE_ENTRY.size * page_count
    if offset > len(data):
        raise ValueError("FMD1 building page directory is truncated")
    total_records = 0
    total_points = 0
    provenance = [0, 0, 0, 0, 0]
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
        ) = _FMD_PAGE_ENTRY.unpack_from(
            data, _FMD_HEADER.size + index * _FMD_PAGE_ENTRY.size
        )
        if (
            page_offset != offset
            or not 8 <= length <= MAX_BUILDING_PAGE_BYTES
            or length > len(data) - offset
            or entry_reserved != 0
            or record_count == 0
        ):
            raise ValueError("FMD1 building page directory entry is invalid")
        section = data[offset:offset + length]
        if zlib.crc32(section) & 0xFFFFFFFF != crc:
            raise ValueError("FMD1 building page checksum mismatch")
        bounds: list[int] = []
        page_records, page_provenance, _ = _validate_building_section(
            section, allow_dense=False, bounds=bounds
        )
        if page_records != record_count or bounds != [
            minimum_x, minimum_y, maximum_x, maximum_y,
        ]:
            raise ValueError("FMD1 building page differs from its directory entry")
        total_records += page_records
        total_points += struct.unpack_from("<I", section, 4)[0]
        for kind, value in enumerate(page_provenance):
            provenance[kind] += value
        offset += length
    if offset != len(data) or total_records != records or total_points != points:
        raise ValueError("FMD1 building page totals or length are invalid")
    return BuildingPagesMetadata(page_count, records, points, tuple(provenance))


FMD_HEADER_SIZE = _FMD_HEADER.size


def building_page_paths(paths) -> list[str]:
    """Return the FMD1 sidecar paths of a pack's file list."""
    return [path for path in paths if path.endswith(".fmd")]


def summarize_fmb4_buildings(paths: list[Path]) -> dict[str, int]:
    return summarize_fmb_buildings(paths, 3)


def summarize_fmb_buildings(
    paths: list[Path], renderer_format_version: int, *, allow_dense_buildings: bool = False,
) -> dict[str, int]:
    validator = {
        3: validate_fmb4,
        4: validate_fmb5,
        5: validate_fmb6,
    }.get(renderer_format_version)
    if validator is None:
        raise ValueError("building summary requires renderer format 3, 4, or 5")
    counts = [0, 0, 0, 0, 0]
    records = 0
    for path in paths:
        if path.suffix == ".fmd":
            # Paged blocks keep every building in the sidecar.
            pages = validate_fmd1(path.read_bytes())
            records += pages.building_records
            for index, value in enumerate(pages.building_provenance):
                counts[index] += value
            continue
        metadata = (
            validate_fmb4(path, allow_dense_buildings=allow_dense_buildings)
            if renderer_format_version == 3 else validator(path)
        )
        records += metadata.building_records
        for index, value in enumerate(metadata.building_provenance):
            counts[index] += value
    return {
        "recordCount": records,
        "explicitHeightCount": counts[0],
        "levelsHeightCount": counts[1],
        "inheritedHeightCount": counts[2],
        "localMedianHeightCount": counts[3],
        "classDefaultHeightCount": counts[4],
    }


def summarize_fmb5_buildings(paths: list[Path]) -> dict[str, int]:
    counts = [0, 0, 0, 0, 0]
    records = 0
    for path in paths:
        metadata = validate_fmb5(path)
        records += metadata.building_records
        for index, value in enumerate(metadata.building_provenance):
            counts[index] += value
    return {
        "recordCount": records,
        "explicitHeightCount": counts[0],
        "levelsHeightCount": counts[1],
        "inheritedHeightCount": counts[2],
        "localMedianHeightCount": counts[3],
        "classDefaultHeightCount": counts[4],
    }


def summarize_fmb6_pois(paths: list[Path]) -> dict[str, int]:
    counts = [0, 0, 0, 0, 0]
    records = 0
    for path in paths:
        metadata = validate_fmb6(path)
        records += metadata.poi_records
        for index, value in enumerate(metadata.poi_categories):
            counts[index] += value
    return {
        "recordCount": records,
        "shopsCount": counts[0],
        "restaurantsAndCafesCount": counts[1],
        "publicToiletsCount": counts[2],
        "gasStationsCount": counts[3],
        "bicycleServicesCount": counts[4],
    }


def validate_renderer_artifacts(
    map_root: Path,
    map_id: str,
    files: list[dict],
    format_version: int,
    *,
    allow_dense_buildings: bool = False,
    allow_building_pages: bool = False,
) -> bool:
    """Validate a pack's renderer files; return whether any block is dense.

    FMD1 building pages are accepted only with ``allow_building_pages``
    (readers must report the building-pages feature), only for renderer
    targets with buildings, only beside their own block, and only when that
    block's own building section is empty so no building is stored twice.
    """
    dense_buildings = False
    paths = [entry["path"] for entry in files]
    path_set = set(paths)
    from .terrain import SIZE as TERRAIN_BYTES, validate_grid
    from .fine_hillshade import WIRE_BYTES as SHADE_BYTES, validate_shade
    from .reuse import block_from_pack_path
    for relative in paths:
        if relative.endswith(".fmh"):
            stem = relative[:-4]
            key = block_from_pack_path(stem + ".fmb")
            shade_path = map_root / relative
            if (format_version != 4 or stem + ".fme" not in path_set
                    or shade_path.stat().st_size != SHADE_BYTES
                    or key is None
                    or validate_shade(shade_path.read_bytes()) != (key.x, key.y)):
                raise ValueError("fine hillshade sidecar differs from its terrain block")
        elif relative.endswith(".fme"):
            if format_version != 4:
                raise ValueError("terrain requires renderer target 4")
            terrain_path = map_root / relative
            if terrain_path.stat().st_size != TERRAIN_BYTES:
                raise ValueError("invalid terrain file length")
            key = block_from_pack_path(relative[:-4] + ".fmb")
            if key is None or validate_grid(terrain_path.read_bytes()) != (key.x, key.y):
                raise ValueError("terrain sidecar identity differs from block path")
            if relative[:-4] + ".fmb" not in path_set:
                raise ValueError("terrain sidecar has no map block")
    page_paths = building_page_paths(paths)
    if page_paths and not allow_building_pages:
        raise ValueError("building pages require readers with the building-pages feature")
    if page_paths and format_version not in BUILDING_PAGE_RENDERER_FORMAT_VERSIONS:
        raise ValueError("building pages require a renderer target with buildings")
    paged_blocks = set()
    for relative in page_paths:
        if relative[:-4] + ".fmb" not in path_set:
            raise ValueError("building pages have no map block")
        page_path = map_root / relative
        if page_path.stat().st_size > MAX_BUILDING_PAGE_FILE_BYTES:
            raise ValueError("building pages exceed the FMD1 file byte limit")
        validate_fmd1(page_path.read_bytes())
        paged_blocks.add(relative[:-4] + ".fmb")
    fmb_paths = [path for path in paths if path.endswith(".fmb")]
    fmp_paths = [path for path in paths if path.endswith(".fmp")]
    font_relative = f"VECTMAP/{map_id}/assets/street-labels.fma"
    if not fmb_paths:
        raise ValueError("map pack contains no binary map blocks")
    if format_version in {2, 3, 4, 5}:
        if fmp_paths or paths.count(font_relative) != 1:
            raise ValueError(f"renderer target {format_version} has invalid block/font roles")
        font = validate_fma1(map_root / font_relative)
        for relative in fmb_paths:
            block = (
                validate_fmb4(map_root / relative, allow_dense_buildings=allow_dense_buildings)
                if format_version == 3 else
                {2: validate_fmb3, 4: validate_fmb5, 5: validate_fmb6}[format_version](map_root / relative)
            )
            dense_buildings |= block.dense_buildings
            if relative in paged_blocks and block.building_records != 0:
                raise ValueError("a paged block must keep its buildings only in its pages")
            if block.profile_fingerprint != font.profile_fingerprint:
                raise ValueError("FMB/FMA1 profile fingerprint mismatch")
            if block.maximum_glyph_id > font.glyph_count:
                raise ValueError("FMB v3 references a missing FMA1 glyph")
            if block.maximum_language_id > font.language_count:
                raise ValueError("FMB v3 references a missing FMA1 language")
    elif format_version == 1:
        if font_relative in paths:
            raise ValueError("renderer target 1 contains a label font asset")
        for relative in fmb_paths:
            header = (map_root / relative).read_bytes()[:4]
            if header not in {b"FMB\x01", b"FMB\x02"}:
                raise ValueError("renderer target 1 contains a non-legacy FMB block")
    else:
        raise ValueError("renderer target is unsupported")
    index_files = [path for path in paths if path.endswith(".fpi")]
    if format_version == 5:
        from .poi_index import index_path, validate_index
        if index_files != [index_path(map_id)]:
            raise ValueError("target 5 requires exactly one canonical POI index")
        validate_index(map_root, map_id, files)
    elif index_files:
        raise ValueError("POI index requires renderer target 5")
    return dense_buildings
