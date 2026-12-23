#include "../../lib/maps/src/mapBlockFormat.hpp"
#include "../../lib/maps/src/mapBlockStream.hpp"
#include "../../lib/maps/src/mapBuildingBlock.hpp"
#include "../../lib/maps/src/mapByteOrder.hpp"
#include "../../lib/maps/src/mapContourBlock.hpp"
#include "../../lib/maps/src/mapPoiBlock.hpp"

#include <algorithm>
#include <cassert>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <limits>
#include <map>
#include <stdexcept>
#include <string>
#include <vector>

static void write32(std::vector<uint8_t> &data, size_t offset,
                    uint32_t value) {
  for (uint8_t shift = 0; shift < 32; shift += 8)
    data[offset++] = static_cast<uint8_t>(value >> shift);
}

static uint32_t read32(const std::vector<uint8_t> &data, size_t offset) {
  return static_cast<uint32_t>(data[offset]) |
         (static_cast<uint32_t>(data[offset + 1]) << 8U) |
         (static_cast<uint32_t>(data[offset + 2]) << 16U) |
         (static_cast<uint32_t>(data[offset + 3]) << 24U);
}

static uint32_t crc32(const std::vector<uint8_t> &data) {
  uint32_t crc = 0xFFFFFFFFU;
  for (const uint8_t byte : data) {
    crc ^= byte;
    for (uint8_t bit = 0; bit < 8; ++bit)
      crc = (crc >> 1U) ^ (0xEDB88320U & (0U - (crc & 1U)));
  }
  return crc ^ 0xFFFFFFFFU;
}

static uint8_t hexNibble(char value) {
  if (value >= '0' && value <= '9')
    return static_cast<uint8_t>(value - '0');
  if (value >= 'a' && value <= 'f')
    return static_cast<uint8_t>(value - 'a' + 10);
  if (value >= 'A' && value <= 'F')
    return static_cast<uint8_t>(value - 'A' + 10);
  throw std::runtime_error("invalid hex in golden FMB fixture");
}

static std::map<std::string, std::vector<uint8_t>> loadGoldenBlocks() {
  std::filesystem::path source =
      std::filesystem::absolute(std::filesystem::path(__FILE__));
  std::filesystem::path repository = source;
  for (uint8_t depth = 0; depth < 4; ++depth)
    repository = repository.parent_path();
  const std::filesystem::path fixture =
      repository / "tools/tests/fixtures/fmb/golden_blocks.txt";
  std::ifstream input(fixture);
  if (!input)
    throw std::runtime_error("could not open golden FMB fixture: " +
                             fixture.string());

  std::map<std::string, std::vector<uint8_t>> blocks;
  std::string line;
  while (std::getline(input, line)) {
    if (line.empty() || line[0] == '#')
      continue;
    const size_t separator = line.find('=');
    if (separator == std::string::npos || (line.size() - separator - 1) % 2)
      throw std::runtime_error("invalid golden FMB fixture line");
    std::vector<uint8_t> bytes;
    bytes.reserve((line.size() - separator - 1) / 2);
    for (size_t index = separator + 1; index < line.size(); index += 2) {
      bytes.push_back(static_cast<uint8_t>(hexNibble(line[index]) << 4U) |
                      hexNibble(line[index + 1]));
    }
    blocks.emplace(line.substr(0, separator), std::move(bytes));
  }
  return blocks;
}

static size_t extensionOffset(const std::vector<uint8_t> &data,
                              uint8_t version) {
  const std::vector<uint8_t> magic = {'E', 'X', 'T',
                                      static_cast<uint8_t>('0' + version)};
  const auto found = std::search(data.begin(), data.end(), magic.begin(),
                                 magic.end());
  if (found == data.end())
    throw std::runtime_error("golden FMB extension directory is missing");
  return static_cast<size_t>(found - data.begin());
}

static size_t sectionEntryOffset(const std::vector<uint8_t> &data,
                                 uint8_t version, uint8_t sectionType) {
  return extensionOffset(data, version) + 8U +
         static_cast<size_t>(sectionType - 1U) * 16U;
}

static void refreshSectionCrc(std::vector<uint8_t> &data,
                              size_t entryOffset) {
  const size_t sectionOffset = read32(data, entryOffset + 4U);
  const size_t sectionLength = read32(data, entryOffset + 8U);
  const std::vector<uint8_t> section(
      data.begin() + static_cast<std::ptrdiff_t>(sectionOffset),
      data.begin() +
          static_cast<std::ptrdiff_t>(sectionOffset + sectionLength));
  write32(data, entryOffset + 12U, crc32(section));
}

static std::vector<uint8_t>
repeatBuilding(const std::vector<uint8_t> &validV4, uint16_t count) {
  const size_t entry = sectionEntryOffset(validV4, 4, 4);
  const size_t section = read32(validV4, entry + 4U);
  const size_t record = section + 8U;
  std::vector<uint8_t> result(validV4.begin(), validV4.begin() + record);
  result[section] = static_cast<uint8_t>(count);
  result[section + 1U] = static_cast<uint8_t>(count >> 8U);
  write32(result, section + 4U, 4U * count);
  for (uint16_t index = 0; index < count; ++index)
    result.insert(result.end(), validV4.begin() + record, validV4.end());
  write32(result, entry + 8U, static_cast<uint32_t>(result.size() - section));
  refreshSectionCrc(result, entry);
  return result;
}

static std::vector<uint8_t> withEmptyContours(
    const std::vector<uint8_t> &validV4) {
  const size_t directory = extensionOffset(validV4, 4);
  std::vector<uint8_t> result(validV4.begin(), validV4.begin() + directory);
  result[3] = 5;
  result.insert(result.end(), {'E', 'X', 'T', '5', 5, 0, 0, 0});
  size_t payloadOffset = result.size() + 5U * 16U;
  std::vector<uint8_t> payload;
  for (uint8_t sectionType = 1; sectionType <= 5; ++sectionType) {
    std::vector<uint8_t> section;
    if (sectionType == 5) {
      // FMB v5 requires a contour header even when this block has no contours.
      section = {1, 0, 20, 0, 100, 0, 0, 0, 0, 0, 0, 0};
    } else {
      const size_t entry = sectionEntryOffset(validV4, 4, sectionType);
      const size_t offset = read32(validV4, entry + 4U);
      const size_t length = read32(validV4, entry + 8U);
      section.assign(validV4.begin() + offset,
                     validV4.begin() + offset + length);
    }
    const size_t entry = result.size();
    result.resize(entry + 16U, 0);
    result[entry] = sectionType;
    result[entry + 1U] = 1; // critical section
    write32(result, entry + 4U, static_cast<uint32_t>(payloadOffset));
    write32(result, entry + 8U, static_cast<uint32_t>(section.size()));
    write32(result, entry + 12U, crc32(section));
    payload.insert(payload.end(), section.begin(), section.end());
    payloadOffset += section.size();
  }
  result.insert(result.end(), payload.begin(), payload.end());
  return result;
}

static void checkSharedBlock(const std::vector<uint8_t> &bytes,
                             const std::vector<uint8_t> &legacy) {
  using map_block_format::SectionType;
  using map_block_format::ValidatedBlock;
  const auto block = ValidatedBlock::parse(bytes.data(), bytes.size());
  const auto older = ValidatedBlock::parse(legacy.data(), legacy.size());
  assert(block && older && block->version() == 6 && older->version() == 2);
  assert(older->section(SectionType::Contours).length == 0);
  map_building_block::Block buildings;
  map_poi_block::Block pois;
  map_contour_block::Block contours;
  assert(map_building_block::decode(*block, buildings) && buildings.stats.records == 1);
  map_building_block::PackedBlock packedBuildings;
  assert(packedBuildings.index(*block, nullptr) && packedBuildings.size() == 1);
  const auto packed = packedBuildings[0];
  const auto &decoded = buildings.buildings[0];
  assert(packed.flags == decoded.flags && packed.heightDm == decoded.heightDm);
  assert(packed.minimumHeightDm == decoded.minimumHeightDm);
  assert(packed.minX == decoded.minX && packed.minY == decoded.minY);
  assert(packed.maxX == decoded.maxX && packed.maxY == decoded.maxY);
  assert(packed.rings.size() == decoded.rings.size());
  size_t ringIndex = 0;
  for (const auto ring : packed.rings) {
    const auto &other = decoded.rings[ringIndex++];
    assert(ring.hole == other.hole && ring.points.size() == other.points.size());
    for (size_t i = 0; i < ring.points.size(); ++i) {
      assert(ring.points[i].x == other.points[i].x);
      assert(ring.points[i].y == other.points[i].y);
      assert(ring.walls[i] == (other.walls[i] != 0));
    }
  }
  assert(packedBuildings.stats.points == buildings.stats.points);
  assert(packedBuildings.stats.provenance == buildings.stats.provenance);
  assert(!packedBuildings.index(*block, [] { return true; }));
  assert(packedBuildings.size() == 0 && packedBuildings.stats.records == 0);
  assert(packedBuildings.index(*older, nullptr) && packedBuildings.size() == 0);
  assert(map_building_block::decode(*older, buildings) && buildings.buildings.empty());
  assert(map_contour_block::decode(*block, contours) && contours.records.size() == 2);
  assert(contours.points.size() == 5);
  assert(map_poi_block::decode(*block, pois) && pois.records.size() == 2);
  const size_t entry = sectionEntryOffset(bytes, 6, 6);
  assert(pois.stats.sectionOffset == read32(bytes, entry + 4));
  assert(pois.stats.sectionBytes == read32(bytes, entry + 8));

  // A stale CRC in one section must also reject standalone decoders for other sections.
  auto corrupt = bytes;
  assert(ValidatedBlock::parse(corrupt.data(), corrupt.size()));
  corrupt.back() ^= 1;
  assert(!ValidatedBlock::parse(corrupt.data(), corrupt.size()));
  assert(!map_building_block::decode(corrupt.data(), corrupt.size(), buildings));
  assert(!map_contour_block::decode(corrupt.data(), corrupt.size(), contours));
  assert(!map_poi_block::decode(corrupt.data(), corrupt.size(), pois));
  assert(pois.records.empty() && contours.records.empty());

  bool wasCancelled = false;
  static unsigned polls = 0;
  const auto transient = [] { return ++polls == 1; };
  assert(!ValidatedBlock::parse(bytes.data(), bytes.size(), transient, &wasCancelled));
  assert(wasCancelled && polls == 1);
  assert(!ValidatedBlock::parse(corrupt.data(), corrupt.size(), transient, &wasCancelled));
  assert(!wasCancelled);
  assert(!map_contour_block::decode(*block, contours, [] { return true; }));
}

static bool feedAll(map_block_stream::BlockStream &stream,
                    const std::vector<uint8_t> &bytes, size_t chunk) {
  for (size_t offset = 0; offset < bytes.size(); offset += chunk)
    if (!stream.feed(bytes.data() + offset, std::min(chunk, bytes.size() - offset)))
      return false;
  return true;
}

// Reading a block as a stream must keep the same geometry, sections and
// buildings as reading it whole, wherever the chunks are cut.
static void checkStream(const std::vector<uint8_t> &bytes) {
  using map_block_format::SectionType;
  using map_building_pages::detail::le16;
  const auto whole = map_block_format::ValidatedBlock::parse(bytes.data(), bytes.size());
  assert(whole);
  for (const size_t chunk : {size_t{1}, size_t{7}, size_t{1024}, bytes.size()}) {
    map_block_stream::BlockStream stream(bytes.size());
    assert(feedAll(stream, bytes, chunk));
    const auto view = stream.finish();
    assert(view && view->version() == whole->version() &&
           view->polylineCount() == whole->polylineCount());
    // Moving the geometry out must keep its record pointers valid.
    const auto geometry = std::move(stream.geometry);
    assert(geometry.version() == whole->version());
    size_t offset = 4;
    for (const bool line : {false, true}) {
      const auto &records = line ? geometry.polylines() : geometry.polygons();
      assert(records.size() == le16(bytes.data() + offset));
      offset += 2;
      for (const uint8_t *record : records) {
        const size_t head = (whole->version() >= 2 ? 14U : 13U) + (line ? 1U : 0U);
        const size_t size = head + 4U * le16(bytes.data() + offset + head - 2U);
        assert(std::equal(record, record + size, bytes.data() + offset));
        offset += size;
      }
    }
    for (const auto type : {SectionType::Strings, SectionType::ShapedRuns,
                            SectionType::RoadLabels, SectionType::Contours,
                            SectionType::Pois}) {
      const auto section = whole->section(type);
      assert(view->section(type).length == section.length);
      if (section.length != 0)
        assert(std::equal(whole->bytes(type), whole->bytes(type) + section.length,
                          view->bytes(type)));
    }
    assert(view->section(SectionType::Buildings).length == 0 &&
           view->bytes(SectionType::Buildings) == nullptr);

    // The pages hold every building once, unchanged, under its own number.
    map_building_block::PackedBlock inlineBuildings;
    assert(inlineBuildings.index(*whole, nullptr));
    const auto &index = stream.buildings;
    assert(index.stats.records == inlineBuildings.stats.records &&
           index.stats.rings == inlineBuildings.stats.rings &&
           index.stats.points == inlineBuildings.stats.points &&
           index.stats.provenance == inlineBuildings.stats.provenance);
    std::vector<unsigned> seen(inlineBuildings.size(), 0);
    for (const auto &page : index.pages) {
      const uint8_t *run = bytes.data() + page.entry.offset;
      std::vector<uint8_t> section(page.residentBytes);
      std::vector<uint16_t> records;
      assert(map_block_stream::extractPage(run, page.entry.length, page, section.data(),
                                           records));
      assert(std::is_sorted(records.begin(), records.end()));
      map_building_block::PackedBlock packed;
      assert(packed.indexSection(section.data(), section.size(), nullptr));
      assert(packed.size() == page.entry.records && packed.size() == records.size());
      int16_t bounds[4] = {INT16_MAX, INT16_MAX, INT16_MIN, INT16_MIN};
      for (size_t item = 0; item < records.size(); ++item) {
        ++seen[records[item]];
        const auto stored = packed[item];
        const auto original = inlineBuildings[records[item]];
        const uint8_t *end = original.rings.bytes;
        for (auto ring = original.rings.begin(); ring != original.rings.end(); ++ring)
          end = ring.bytes + 4U + 4U * le16(ring.bytes) + (le16(ring.bytes) + 7U) / 8U;
        assert(std::equal(original.rings.bytes - 18, end, stored.rings.bytes - 18));
        bounds[0] = std::min(bounds[0], stored.minX);
        bounds[1] = std::min(bounds[1], stored.minY);
        bounds[2] = std::max(bounds[2], stored.maxX);
        bounds[3] = std::max(bounds[3], stored.maxY);
      }
      assert(bounds[0] == page.entry.minX && bounds[1] == page.entry.minY &&
             bounds[2] == page.entry.maxX && bounds[3] == page.entry.maxY);

      // A file that changed since the block was validated is refused.
      std::vector<uint8_t> changed(run, run + page.entry.length);
      changed.back() ^= 1;
      assert(!map_block_stream::extractPage(changed.data(), changed.size(), page,
                                            section.data(), records));
      assert(!map_block_stream::extractPage(run, page.entry.length - 1U, page,
                                            section.data(), records));
    }
    assert(std::all_of(seen.begin(), seen.end(), [](unsigned count) { return count == 1; }));
  }

  // Every cut-off, altered or extended file is refused.
  for (size_t size = 0; size < bytes.size(); size += std::max<size_t>(1, bytes.size() / 400)) {
    map_block_stream::BlockStream stream(bytes.size());
    assert(feedAll(stream, {bytes.begin(), bytes.begin() + static_cast<std::ptrdiff_t>(size)},
                   1024));
    assert(!stream.finish());
    map_block_stream::BlockStream cut(size);
    assert(!feedAll(cut, {bytes.begin(), bytes.begin() + static_cast<std::ptrdiff_t>(size)},
                    1024) || !cut.finish());
  }
  auto changed = bytes;
  changed.push_back(0);
  map_block_stream::BlockStream longer(changed.size());
  assert(!feedAll(longer, changed, 1024) || !longer.finish());
  if (whole->section(SectionType::Buildings).length != 0) {
    changed = bytes;
    changed[whole->section(SectionType::Buildings).offset + 8U + 4U] ^= 1;
    map_block_stream::BlockStream corrupt(changed.size());
    assert(!feedAll(corrupt, changed, 1024));
  }
}

// Many buildings sorted by their west edge, as producers write them, plus one
// with more points than a run holds.
static std::vector<uint8_t> manyBuildings(const std::vector<uint8_t> &validV4,
                                          uint16_t count) {
  const auto append16 = [](std::vector<uint8_t> &out, int value) {
    out.push_back(static_cast<uint8_t>(value));
    out.push_back(static_cast<uint8_t>(static_cast<unsigned>(value) >> 8U));
  };
  const size_t entry = sectionEntryOffset(validV4, 4, 4);
  const size_t section = read32(validV4, entry + 4U);
  std::vector<uint8_t> result(validV4.begin(),
                              validV4.begin() + static_cast<std::ptrdiff_t>(section));
  append16(result, count);
  append16(result, 0);
  result.resize(result.size() + 4U);
  uint32_t points = 0;
  for (int index = 0; index < count; ++index) {
    const int corners = index == count / 2 ? 9000 : 4 + index % 3;
    const int x = index * 4000 / count;
    const int y = (index * 1237) % 4090 - 20;
    result.insert(result.end(), {100, 0, static_cast<uint8_t>(index % 5), 0, 90, 0, 0, 0});
    for (const int value : {x, y, x + 9, y + 9, 1, corners})
      append16(result, value);
    append16(result, 0);
    for (int corner = 0; corner < corners; ++corner) {
      append16(result, x + (corner == 1 || corner == 2 ? 9 : 0));
      append16(result, y + (corner == 2 || corner == 3 ? 9 : 0));
    }
    result.resize(result.size() + static_cast<size_t>(corners + 7) / 8U);
    points += static_cast<uint32_t>(corners);
  }
  write32(result, section + 4U, points);
  write32(result, entry + 8U, static_cast<uint32_t>(result.size() - section));
  refreshSectionCrc(result, entry);
  return result;
}

static void checkStreamedBlocks(const std::vector<uint8_t> &validV1,
                                const std::vector<uint8_t> &validV4) {
  const auto block = manyBuildings(validV4, 4000);
  checkStream(block);
  map_block_stream::BlockStream stream(block.size());
  assert(feedAll(stream, block, 1024) && stream.finish());
  size_t resident = 0;
  for (const auto &page : stream.buildings.pages) {
    resident += page.residentBytes;
    // A read is one run: the target plus at most the record that crossed it.
    assert(page.entry.length < map_block_stream::kRunBytes + 40000U);
    assert(page.entry.maxX - page.entry.minX < 4096 / 4);
  }
  assert(stream.buildings.pages.size() > 4U * 3U);
  // A view needs a fraction of the buildings, whichever way it cuts the block.
  assert(resident > 100000U);

  // Areas and lines fill several segments; one record is larger than one.
  std::vector<uint8_t> geometry(validV1.begin(), validV1.begin() + 4);
  for (const size_t extra : {size_t{0}, size_t{1}}) {
    geometry.insert(geometry.end(), {44, 1});
    for (int index = 0; index < 300; ++index) {
      const uint16_t points = index == 150 ? 12000 : static_cast<uint16_t>(3 + index);
      geometry.resize(geometry.size() + 11U + extra, static_cast<uint8_t>(index % 7));
      std::fill(geometry.end() - 8, geometry.end(), static_cast<uint8_t>(0));
      geometry.push_back(static_cast<uint8_t>(points));
      geometry.push_back(static_cast<uint8_t>(points >> 8U));
      for (size_t byte = 0; byte < 4U * points; ++byte)
        geometry.push_back(static_cast<uint8_t>(byte * 31U + static_cast<size_t>(index)));
    }
  }
  checkStream(geometry);
}

int main() {
  static_assert(map_block_format::kMaximumBuildings == 12288);
  static_assert(map_block_format::kMaximumDenseFmb4Buildings == 20480);
  static_assert(map_block_format::kMaximumPois == 16384);
  for (size_t offset = 0; offset < 8; ++offset) {
    std::vector<uint8_t> unaligned(offset + 4, 0);
    uint8_t *bytes = unaligned.data() + offset;
    bytes[0] = 0x34;
    bytes[1] = 0x12;
    bytes[2] = 0x00;
    bytes[3] = 0x80;
    assert(map_byte_order::readLe16(bytes) == 0x1234);
    assert(map_byte_order::readLeI16(bytes + 2) ==
           std::numeric_limits<int16_t>::min());
    bytes[2] = 0xfe;
    bytes[3] = 0xff;
    assert(map_byte_order::readLeI16(bytes + 2) == -2);
  }
  const auto golden = loadGoldenBlocks();
  assert(golden.size() == 7);
  const std::vector<uint8_t> &validV1 = golden.at("fmb_v1");
  const std::vector<uint8_t> &valid = golden.at("fmb_v2");
  const std::vector<uint8_t> &validV3 = golden.at("fmb_v3");
  const std::vector<uint8_t> &validV4 = golden.at("fmb_v4");
  const std::vector<uint8_t> &validV6 = golden.at("fmb_v6");
  const std::vector<uint8_t> &validV6Combined =
      golden.at("fmb_v6_combined");
  const std::vector<uint8_t> &validV6FlatEmpty =
      golden.at("fmb_v6_flat_empty");

  checkSharedBlock(validV6Combined, valid);
  for (const auto &block : golden)
    checkStream(block.second);
  checkStreamedBlocks(validV1, validV4);

  assert(map_block_format::validate(validV1.data(), validV1.size()));
  for (size_t size = 0; size < validV1.size(); ++size)
    assert(!map_block_format::validate(validV1.data(), size));
  assert(map_block_format::validate(valid.data(), valid.size()));
  for (size_t size = 0; size < valid.size(); ++size)
    assert(!map_block_format::validate(valid.data(), size));

  assert(map_block_format::validate(validV3.data(), validV3.size()));
  for (size_t size = 0; size < validV3.size(); ++size)
    assert(!map_block_format::validate(validV3.data(), size));

  auto changed = validV3;
  changed.back() ^= 1;
  assert(!map_block_format::validate(changed.data(), changed.size()));
  changed = validV3;
  const size_t firstV3Entry = sectionEntryOffset(validV3, 3, 1);
  changed[firstV3Entry + 4U] += 1; // first section is no longer contiguous
  assert(!map_block_format::validate(changed.data(), changed.size()));
  changed = validV3;
  changed.push_back(0);
  assert(!map_block_format::validate(changed.data(), changed.size()));

  assert(map_block_format::validate(validV4.data(), validV4.size()));
  map_building_block::Block buildingBlock;
  std::string buildingError;
  assert(map_building_block::decode(validV4.data(), validV4.size(),
                                    buildingBlock, &buildingError));
  assert(buildingBlock.buildings.size() == 1);
  assert(buildingBlock.buildings[0].heightDm == 123);
  assert(buildingBlock.buildings[0].minimumHeightDm == 20);
  assert(buildingBlock.buildings[0].rings.size() == 1);
  assert(buildingBlock.buildings[0].rings[0].points.size() == 4);
  assert(buildingBlock.buildings[0].rings[0].walls.size() == 4);
  assert(buildingBlock.stats.records == 1);
  assert(buildingBlock.stats.rings == 1);
  assert(buildingBlock.stats.points == 4);
  assert(buildingBlock.stats.provenance[0] == 1);
  assert(buildingBlock.stats.provenance[1] == 0);
  for (const uint8_t wall : buildingBlock.buildings[0].rings[0].walls)
    assert(wall == 1);
  const std::vector<uint8_t> validV5 = withEmptyContours(validV4);
  assert(map_block_format::validate(validV5.data(), validV5.size()));
  buildingError.clear();
  assert(map_building_block::decode(validV5.data(), validV5.size(),
                                    buildingBlock, &buildingError));
  assert(buildingBlock.buildings.size() == 1);
  assert(buildingBlock.stats.records == 1);
  for (size_t size = 0; size < validV4.size(); ++size)
    assert(!map_block_format::validate(validV4.data(), size));

  const auto denseV4 =
      repeatBuilding(validV4, map_block_format::kMaximumDenseFmb4Buildings);
  assert(map_block_format::validate(denseV4.data(), denseV4.size()) ==
         map_block_format::kDenseFmb4BuildingsEnabled);
  assert(map_building_block::decode(denseV4.data(), denseV4.size(),
                                    buildingBlock, &buildingError) ==
         map_block_format::kDenseFmb4BuildingsEnabled);
  if (map_block_format::kDenseFmb4BuildingsEnabled)
    assert(buildingBlock.stats.records == map_block_format::kMaximumDenseFmb4Buildings);
  const auto multiChunk = repeatBuilding(validV4, 64);
  static unsigned chunksPolled = 0;
  assert(map_block_format::validate(multiChunk.data(), multiChunk.size()));
  assert(!map_block_format::ValidatedBlock::parse(multiChunk.data(), multiChunk.size(),
                                                   [] { return ++chunksPolled == 2; }));
  assert(chunksPolled == 2);
  const auto tooDenseV4 =
      repeatBuilding(validV4, map_block_format::kMaximumDenseFmb4Buildings + 1);
  assert(!map_block_format::validate(tooDenseV4.data(), tooDenseV4.size()));
  const auto denseV5 = withEmptyContours(denseV4);
  assert(!map_block_format::validate(denseV5.data(), denseV5.size()));
  auto tooManyPoints = validV4;
  const size_t denseEntry = sectionEntryOffset(tooManyPoints, 4, 4);
  const size_t denseOffset = read32(tooManyPoints, denseEntry + 4U);
  write32(tooManyPoints, denseOffset + 4U,
          map_block_format::kMaximumDenseFmb4BuildingPoints + 1);
  refreshSectionCrc(tooManyPoints, denseEntry);
  assert(!map_block_format::validate(tooManyPoints.data(), tooManyPoints.size()));

  const size_t buildingEntry = sectionEntryOffset(validV4, 4, 4);
  const size_t buildingSection = read32(validV4, buildingEntry + 4U);
  const size_t buildingFlags = buildingSection + 8U + 1U;

  changed = validV4;
  changed[buildingFlags] = 2; // flat outline base
  changed.back() = 0; // flat bases have no walls
  refreshSectionCrc(changed, buildingEntry);
  assert(map_block_format::validate(changed.data(), changed.size()));
  assert(map_building_block::decode(changed.data(), changed.size(),
                                    buildingBlock, &buildingError));
  assert(buildingBlock.buildings[0].flags == 2);
  for (const uint8_t wall : buildingBlock.buildings[0].rings[0].walls)
    assert(wall == 0);

  changed = validV4;
  changed[buildingFlags] = 2; // flat outline with non-zero walls is invalid
  refreshSectionCrc(changed, buildingEntry);
  assert(!map_block_format::validate(changed.data(), changed.size()));

  changed = validV4;
  changed[buildingFlags] = 3; // building part cannot also be an outline base
  refreshSectionCrc(changed, buildingEntry);
  assert(!map_block_format::validate(changed.data(), changed.size()));

  changed = validV4;
  changed.back() = 0x8f; // non-canonical wall-mask padding
  refreshSectionCrc(changed, buildingEntry);
  assert(!map_block_format::validate(changed.data(), changed.size()));
  for (size_t chunkSize : {1U, 17U, 257U}) {
    map_block_format::StreamValidator binaryStream("tile.fmb");
    bool accepted = true;
    for (size_t offset = 0; accepted && offset < changed.size(); offset += chunkSize) {
      accepted = binaryStream.feed(changed.data() + offset,
                                   std::min(chunkSize, changed.size() - offset));
    }
    assert(!accepted || !binaryStream.finish());
  }
  assert(!map_building_block::decode(changed.data(), changed.size(),
                                     buildingBlock, &buildingError));

  assert(map_block_format::validate(validV6.data(), validV6.size()));
  for (size_t size = 0; size < validV6.size(); ++size)
    assert(!map_block_format::validate(validV6.data(), size));
  assert(map_building_block::decode(validV6.data(), validV6.size(),
                                    buildingBlock, &buildingError));
  assert(buildingBlock.stats.records == 1);
  map_poi_block::Block poiBlock;
  std::string poiError;
  assert(map_poi_block::decode(validV6.data(), validV6.size(), poiBlock,
                               &poiError));
  assert(poiBlock.records.size() == 2);
  assert(poiBlock.records[0].localX == 12);
  assert(poiBlock.records[0].localY == 34);
  assert(poiBlock.records[0].category ==
         map_poi_block::Category::RestaurantsAndCafes);
  assert(poiBlock.records[1].category ==
         map_poi_block::Category::BicycleServices);
  assert(poiBlock.stats.categories[1] == 1);
  assert(poiBlock.stats.categories[4] == 1);
  assert(map_block_format::validate(validV6Combined.data(),
                                    validV6Combined.size()));
  assert(map_building_block::decode(validV6Combined.data(),
                                    validV6Combined.size(), buildingBlock,
                                    &buildingError));
  assert(buildingBlock.stats.records == 1);
  assert(map_poi_block::decode(validV6Combined.data(),
                               validV6Combined.size(), poiBlock, &poiError));
  assert(poiBlock.records.size() == 2);
  const size_t contourEntry = sectionEntryOffset(validV6Combined, 6, 5);
  const size_t contourSection = read32(validV6Combined, contourEntry + 4U);
  assert(read32(validV6Combined, contourEntry + 8U) == 60U);
  assert(validV6Combined[contourSection + 6U] == 2U);
  assert(read32(validV6Combined, contourSection + 8U) == 5U);
  changed = validV6Combined;
  changed[contourSection + 12U] ^= 1U;
  assert(!map_block_format::validate(changed.data(), changed.size()));
  assert(map_block_format::validate(validV6FlatEmpty.data(),
                                    validV6FlatEmpty.size()));
  assert(map_building_block::decode(validV6FlatEmpty.data(),
                                    validV6FlatEmpty.size(), buildingBlock,
                                    &buildingError));
  assert(buildingBlock.stats.records == 0);
  assert(map_poi_block::decode(validV6FlatEmpty.data(),
                               validV6FlatEmpty.size(), poiBlock, &poiError));
  assert(poiBlock.records.empty());
  const size_t flatContourEntry = sectionEntryOffset(validV6FlatEmpty, 6, 5);
  const size_t flatContourSection = read32(validV6FlatEmpty,
                                           flatContourEntry + 4U);
  assert(read32(validV6FlatEmpty, flatContourEntry + 8U) == 12U);
  assert(validV6FlatEmpty[flatContourSection + 6U] == 0U);

  const size_t poiEntry = sectionEntryOffset(validV6, 6, 6);
  const size_t poiSection = read32(validV6, poiEntry + 4U);
  changed = validV6;
  changed[poiSection + 4U] = 0; // declared categories do not match records
  refreshSectionCrc(changed, poiEntry);
  assert(!map_block_format::validate(changed.data(), changed.size()));
  changed = validV6;
  changed[poiSection + 8U + 4U] = 6; // unknown category
  refreshSectionCrc(changed, poiEntry);
  assert(!map_block_format::validate(changed.data(), changed.size()));
  changed = validV6;
  changed[poiSection + 8U + 7U] = 1; // reserved flags
  refreshSectionCrc(changed, poiEntry);
  assert(!map_block_format::validate(changed.data(), changed.size()));
  changed = validV6;
  std::copy(changed.begin() + static_cast<std::ptrdiff_t>(poiSection + 16U),
            changed.begin() + static_cast<std::ptrdiff_t>(poiSection + 24U),
            changed.begin() + static_cast<std::ptrdiff_t>(poiSection + 8U));
  refreshSectionCrc(changed, poiEntry);
  assert(!map_block_format::validate(changed.data(), changed.size()));

  changed = valid;
  changed.push_back(0);
  assert(!map_block_format::validate(changed.data(), changed.size()));
  changed = valid;
  changed[18] = 0xff;
  changed[19] = 0xff;
  assert(!map_block_format::validate(changed.data(), changed.size()));

  const std::vector<uint8_t> tooManyFeatures = {'F', 'M', 'B', 1,
                                                 1,   0x40};
  map_block_format::StreamValidator featureBudget("tile.fmb");
  assert(!featureBudget.feed(tooManyFeatures.data(),
                             tooManyFeatures.size()));
  std::vector<uint8_t> oversized(map_block_format::kMaximumBlockBytes + 1,
                                 0);
  map_block_format::StreamValidator byteBudget("tile.fmb");
  assert(!byteBudget.feed(oversized.data(), oversized.size()));
  std::string pointHeavy =
      "Polygons:1\n0x1\n15\nbbox:0,0,1,1\ncoords:";
  for (uint32_t index = 0; index <= map_block_format::kMaximumPoints; ++index)
    pointHeavy += "0,0;";
  pointHeavy += "\nPolylines:0\n";
  map_block_format::StreamValidator pointBudget("tile.fmp");
  assert(!pointBudget.feed(
      reinterpret_cast<const uint8_t *>(pointHeavy.data()),
      pointHeavy.size()));

  std::vector<uint8_t> gridHeavy = {'F', 'M', 'B', 1, 1, 4};
  for (uint32_t index = 0;
       index <= map_block_format::kMaximumPolygonGridEntries / 256U;
       ++index) {
    const std::vector<uint8_t> polygon = {
        0, 0, 15,                    // color, zoom
        0, 0, 0, 0, 0xff, 0x0f, 0xff, 0x0f, // full-grid bbox
        1, 0, 0, 0, 0, 0};          // one point
    gridHeavy.insert(gridHeavy.end(), polygon.begin(), polygon.end());
  }
  gridHeavy.push_back(0);
  gridHeavy.push_back(0);
  map_block_format::StreamValidator gridBudget("tile.fmb");
  assert(!gridBudget.feed(gridHeavy.data(), gridHeavy.size()));

  for (const auto &fixture : golden) {
    const auto &bytes = fixture.second;
    for (size_t chunkSize : {1U, 17U, 257U, 1024U}) {
      map_block_format::StreamValidator binaryStream("tile.fmb");
      for (size_t offset = 0; offset < bytes.size(); offset += chunkSize) {
        assert(binaryStream.feed(bytes.data() + offset,
                                 std::min(chunkSize, bytes.size() - offset)));
      }
      assert(binaryStream.finish());
    }
  }

  const std::string legacyAscii =
      "Polygons:1\n0x1234\n15\nbbox:-1,-2,3,4\ncoords:-1,-2;3,4;\n"
      "Polylines:1\n0x5678\n2\n14\nbbox:0,0,5,6\ncoords:0,0;5,6;\n";
  map_block_format::StreamValidator legacy("tile.fmp");
  for (const char byte : legacyAscii)
    assert(legacy.feed(reinterpret_cast<const uint8_t *>(&byte), 1));
  assert(legacy.finish());

  std::string missingFinalNewline = legacyAscii;
  missingFinalNewline.pop_back();
  map_block_format::StreamValidator missingNewline("tile.fmp");
  assert(missingNewline.feed(
      reinterpret_cast<const uint8_t *>(missingFinalNewline.data()),
      missingFinalNewline.size()));
  assert(!missingNewline.finish());

  std::string uppercaseColor = legacyAscii;
  uppercaseColor.replace(uppercaseColor.find("0x1234"), 2, "0X");
  map_block_format::StreamValidator uppercase("tile.fmp");
  assert(!uppercase.feed(
      reinterpret_cast<const uint8_t *>(uppercaseColor.data()),
      uppercaseColor.size()));

  const std::string typedAscii =
      "Polygons:1\n0x1234\n15\n101\nbbox:-1,-2,3,4\ncoords:-1,-2;3,4;\n"
      "Polylines:1\n0x5678\n2\n14\n7\nbbox:0,0,5,6\ncoords:0,0;5,6;\n";
  map_block_format::StreamValidator typed("tile.fmp");
  assert(typed.feed(reinterpret_cast<const uint8_t *>(typedAscii.data()),
                    typedAscii.size()));
  assert(typed.finish());

  for (const std::string &invalid : {
           std::string("Polygons:0\n"),
           std::string("Polygons:1\n0x1\n15\nbbox:0,0,1,1\ncoords:\n") +
               "Polylines:0\n",
           std::string("Polygons:1\n0x1\n15\nbbox:999999999999999999,0,1,1\n") +
               "coords:0,0;\nPolylines:0\n",
           std::string("Polygons:1\n0x1\n15\nbbox:0,0,1,1\n") +
               "coords:999999999999999999,0;\nPolylines:0\n",
           typedAscii + "x",
       }) {
    map_block_format::StreamValidator rejected("tile.fmp");
    const bool fed = rejected.feed(
        reinterpret_cast<const uint8_t *>(invalid.data()), invalid.size());
    assert(!fed || !rejected.finish());
  }

  std::cout << "map block format tests passed\n";
  return 0;
}
