import struct
import zlib
from pathlib import Path


GOLDEN_FMB_FIXTURE = (
    Path(__file__).resolve().parents[3]
    / "tools"
    / "tests"
    / "fixtures"
    / "fmb"
    / "golden_blocks.txt"
)


def golden_fmb(name: str) -> bytes:
    for raw_line in GOLDEN_FMB_FIXTURE.read_text(encoding="ascii").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        fixture_name, encoded = line.split("=", 1)
        if fixture_name == name:
            return bytes.fromhex(encoded)
    raise KeyError(f"unknown golden FMB fixture: {name}")


def _base_geometry_end(data: bytes) -> int:
    version = data[3]
    offset = 4
    polygon_count = struct.unpack_from("<H", data, offset)[0]
    offset += 2
    for _ in range(polygon_count):
        offset += 12 if version >= 2 else 11
        point_count = struct.unpack_from("<H", data, offset)[0]
        offset += 2 + point_count * 4
    polyline_count = struct.unpack_from("<H", data, offset)[0]
    offset += 2
    for _ in range(polyline_count):
        offset += 13 if version >= 2 else 12
        point_count = struct.unpack_from("<H", data, offset)[0]
        offset += 2 + point_count * 4
    return offset


def _section_span(data: bytes, section_type: int) -> tuple[int, int, int]:
    directory = _base_geometry_end(data)
    entry = directory + 8 + (section_type - 1) * 16
    if data[entry] != section_type:
        raise ValueError("golden FMB section order changed")
    offset, length = struct.unpack_from("<II", data, entry + 4)
    return entry, offset, length


def _refresh_section_crc(
    data: bytearray, entry: int, offset: int, length: int
) -> None:
    checksum = zlib.crc32(data[offset : offset + length]) & 0xFFFFFFFF
    struct.pack_into("<I", data, entry + 12, checksum)


def _set_profile_fingerprint(data: bytearray, profile_fingerprint: int) -> None:
    entry, offset, length = _section_span(data, 3)
    struct.pack_into("<I", data, offset, profile_fingerprint)
    _refresh_section_crc(data, entry, offset, length)


def empty_fmb3(profile_fingerprint: int = 0x12345678) -> bytes:
    data = bytearray(b"FMB\x03\0\0\0\0")
    sections = (
        b"\0\0",
        b"\0\0",
        struct.pack("<IH", profile_fingerprint, 0),
    )
    data.extend(b"EXT3\x03\0\0\0")
    offset = len(data) + len(sections) * 16
    for section_type, section in enumerate(sections, 1):
        data.extend(
            struct.pack(
                "<BBHIII",
                section_type,
                1,
                0,
                offset,
                len(section),
                zlib.crc32(section) & 0xFFFFFFFF,
            )
        )
        offset += len(section)
    for section in sections:
        data.extend(section)
    return bytes(data)


def empty_fma1(
    profile_fingerprint: int = 0x12345678,
    languages: tuple[str, ...] = ("zh-Hant", "en"),
) -> bytes:
    language_table = b"".join(
        bytes((len(language.encode("ascii")),)) + language.encode("ascii")
        for language in languages
    )
    face_name = b"test"
    face_table = struct.pack("<BBH32s", 0, 0, len(face_name), b"\x55" * 32) + face_name
    return struct.pack(
        "<4sBBBBIIIIII",
        b"FMA1",
        1,
        3,
        len(languages),
        1,
        profile_fingerprint,
        0,
        len(language_table),
        len(face_table),
        0,
        0,
    ) + language_table + face_table


def one_building_fmb4(
    profile_fingerprint: int = 0x12345678,
    provenance: int = 0,
    flags: int = 1,
) -> bytes:
    data = bytearray(golden_fmb("fmb_v4"))
    _set_profile_fingerprint(data, profile_fingerprint)
    entry, offset, length = _section_span(data, 4)
    data[offset + 8 + 1] = flags
    data[offset + 8 + 2] = provenance
    _refresh_section_crc(data, entry, offset, length)
    return bytes(data)


def repeated_building_fmb4(record_count: int, *, points_per_ring: int = 4) -> bytes:
    data = bytearray(one_building_fmb4())
    entry, offset, length = _section_span(data, 4)
    record = bytes(data[offset + 8:offset + length])
    if points_per_ring != 4:
        # Repeat the fixture's first coordinate to exercise the declared point
        # budget while preserving the same bounds and a zeroed wall mask.
        points = record[22:38] + record[22:26] * (points_per_ring - 4)
        record = (
            record[:18] + struct.pack("<HBB", points_per_ring, 0, 0)
            + points + bytes((points_per_ring + 7) // 8)
        )
    section = struct.pack("<HHI", record_count, 0, record_count * points_per_ring) + record * record_count
    data[offset:] = section
    struct.pack_into("<I", data, entry + 8, len(section))
    _refresh_section_crc(data, entry, offset, len(section))
    return bytes(data)


def building_pages_fmd1(page_records: tuple[int, ...] = (3, 2)) -> bytes:
    """Encode FMD1 building pages from the shared fixture building record.

    Each page repeats the record ``n`` times; the directory carries the
    record bounds, CRC-32 and canonical back-to-back offsets.
    """
    import zlib

    data = bytearray(one_building_fmb4())
    _, offset, length = _section_span(data, 4)
    record = bytes(data[offset + 8:offset + length])
    points = struct.unpack_from("<H", record, 18)[0]
    bounds = struct.unpack_from("<hhhh", record, 8)
    sections = [
        struct.pack("<HHI", count, 0, count * points) + record * count
        for count in page_records
    ]
    cursor = 16 + 24 * len(sections)
    output = bytearray(
        struct.pack(
            "<4sBBHII", b"FMD1", 1, 0, len(sections),
            sum(page_records), sum(page_records) * points,
        )
    )
    for count, section in zip(page_records, sections):
        output.extend(
            struct.pack(
                "<IIIHHhhhh", cursor, len(section), zlib.crc32(section) & 0xFFFFFFFF,
                count, 0, *bounds,
            )
        )
        cursor += len(section)
    for section in sections:
        output.extend(section)
    return bytes(output)


def fmb6_with_pois(
    poi_records: tuple[tuple[int, int, int, int, int, int], ...] = (
        (12, 34, 2, 3, 2, 0),
        (100, 200, 5, 3, 0, 0),
    ),
    profile_fingerprint: int = 0x12345678,
) -> bytes:
    """Promote the shared FMB v4 fixture with a manually encoded POI section."""
    source = bytearray(one_building_fmb4(profile_fingerprint))
    directory = _base_geometry_end(source)
    base = bytearray(source[:directory])
    base[3] = 6
    sections = []
    for section_type in range(1, 5):
        _entry, offset, length = _section_span(source, section_type)
        sections.append(bytes(source[offset : offset + length]))
    category_mask = 0
    for _x, _y, category, _maximum_zoom, _rank, _flags in poi_records:
        category_mask |= 1 << (category - 1)
    poi_section = bytearray(struct.pack("<HHI", len(poi_records), 8, category_mask))
    for record in poi_records:
        poi_section.extend(struct.pack("<hhBBBB", *record))
    sections.append(struct.pack("<BBHHHI", 1, 0, 20, 100, 0, 0))
    sections.append(bytes(poi_section))

    data = base
    data.extend(b"EXT6\x06\0\0\0")
    offset = len(data) + len(sections) * 16
    for section_type, section in enumerate(sections, 1):
        data.extend(
            struct.pack(
                "<BBHIII",
                section_type,
                1,
                0,
                offset,
                len(section),
                zlib.crc32(section) & 0xFFFFFFFF,
            )
        )
        offset += len(section)
    for section in sections:
        data.extend(section)
    return bytes(data)


def one_label_fma1(profile_fingerprint: int = 0x12345678) -> bytes:
    language_table = b"\x02en"
    face_name = b"test"
    face_table = struct.pack("<BBH32s", 0, 0, len(face_name), b"\x55" * 32) + face_name
    index = bytearray()
    payload = bytearray()
    for size_id in range(3):
        fill_offset = len(payload)
        payload.extend(b"\x00\x0f")
        distance_offset = len(payload)
        payload.extend(b"\x00\x0f")
        index.extend(
            struct.pack(
                "<HBBhhhHHHIIII",
                1,
                0,
                size_id,
                0,
                0,
                640,
                1,
                1,
                0,
                fill_offset,
                2,
                distance_offset,
                2,
            )
        )
    return struct.pack(
        "<4sBBBBIIIIII",
        b"FMA1",
        1,
        3,
        1,
        1,
        profile_fingerprint,
        3,
        len(language_table),
        len(face_table),
        len(index),
        len(payload),
    ) + language_table + face_table + index + payload


def one_label_fmb3(profile_fingerprint: int = 0x12345678) -> bytes:
    data = bytearray(golden_fmb("fmb_v3"))
    _set_profile_fingerprint(data, profile_fingerprint)
    return bytes(data)
