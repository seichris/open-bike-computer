#include "mapBuildingBlock.hpp"

#include "mapBlockFormat.hpp"

namespace map_building_block {
namespace {

uint16_t le16(const uint8_t *bytes) {
  return static_cast<uint16_t>(bytes[0]) |
         (static_cast<uint16_t>(bytes[1]) << 8U);
}

int16_t sle16(const uint8_t *bytes) {
  return static_cast<int16_t>(le16(bytes));
}

bool fail(std::string *error, const char *message) {
  if (error != nullptr)
    *error = message;
  return false;
}

} // namespace

Point PackedPoints::operator[](size_t index) const {
  const auto *point = bytes + index * 4U;
  return {sle16(point), sle16(point + 2)};
}

PackedRing PackedRings::Iterator::operator*() const {
  const uint16_t count = le16(bytes);
  return {(bytes[2] & 1U) != 0, {bytes + 4, count},
          {bytes + 4 + 4U * count, count}};
}

PackedRings::Iterator &PackedRings::Iterator::operator++() {
  const uint16_t count = le16(bytes);
  bytes += 4U + 4U * count + (count + 7U) / 8U;
  --remaining;
  return *this;
}

bool PackedBlock::index(const map_block_format::ValidatedBlock &block,
                        bool (*cancelled)()) {
  offsets_.clear();
  stats = {};
  const auto section = block.section(map_block_format::SectionType::Buildings);
  if (section.length == 0)
    return true;
  return indexSection(block.bytes(map_block_format::SectionType::Buildings),
                      section.length, cancelled);
}

bool PackedBlock::indexSection(const uint8_t *section, size_t length,
                               bool (*cancelled)()) {
  offsets_.clear();
  stats = {};
  if (section == nullptr || length < 8)
    return false;
  bytes_ = section;
  stats.records = le16(bytes_);
  offsets_.reserve(stats.records);
  const uint8_t *record = bytes_ + 8;
  for (uint32_t index = 0; index < stats.records; ++index) {
    if ((index & 31U) == 0 && cancelled && cancelled()) {
      offsets_.clear();
      stats = {};
      return false;
    }
    offsets_.push_back(static_cast<uint32_t>(record - bytes_));
    const uint8_t provenance = record[2];
    if (provenance < stats.provenance.size())
      ++stats.provenance[provenance];
    const uint16_t ringCount = le16(record + 16);
    stats.rings += ringCount;
    auto ring = PackedRings::Iterator{record + 18, ringCount};
    while (ring.remaining != 0) {
      stats.points += le16(ring.bytes);
      ++ring;
    }
    record = ring.bytes;
  }
  return true;
}

PackedBuilding PackedBlock::operator[](size_t index) const {
  const uint8_t *record = bytes_ + offsets_[index];
  return {record[1], le16(record + 4), le16(record + 6),
          sle16(record + 8), sle16(record + 10), sle16(record + 12),
          sle16(record + 14), {record + 18, le16(record + 16)}};
}

size_t Block::decodedBytes() const {
  size_t bytes = buildings.capacity() * sizeof(Building);
  for (const auto &building : buildings) {
    bytes += building.rings.capacity() * sizeof(Ring);
    for (const auto &ring : building.rings) {
      bytes += ring.points.capacity() * sizeof(Point);
      bytes += ring.walls.capacity() * sizeof(uint8_t);
    }
  }
  return bytes;
}

bool decode(const uint8_t *data, size_t size, Block &output,
            std::string *error) {
  const auto block = map_block_format::ValidatedBlock::parse(data, size);
  if (block)
    return decode(*block, output, error);
  output.clear();
  if (data == nullptr || size < 4 || data[0] != 'F' || data[1] != 'M' ||
      data[2] != 'B')
    return fail(error, "invalid FMB header");
  return fail(error, data[3] < 4 ? "invalid legacy FMB block" : "invalid FMB v4 block");
}

bool decode(const map_block_format::ValidatedBlock &block, Block &output,
            std::string *error) {
  output.clear();
  const auto section = block.section(map_block_format::SectionType::Buildings);
  if (section.length == 0)
    return true;
  const uint8_t *data = block.bytes(map_block_format::SectionType::Buildings);
  size_t cursor = 0;
  const size_t end = cursor + section.length;
  const uint16_t count = le16(data + cursor);
  cursor += 8;
  output.buildings.reserve(count);
  output.stats.records = count;
  for (uint16_t index = 0; index < count; ++index) {
    if (cursor > end || end - cursor < 18)
      return fail(error, "truncated FMB v4 building");
    Building building;
    building.typeId = data[cursor];
    building.flags = data[cursor + 1];
    building.provenance = data[cursor + 2];
    building.heightDm = le16(data + cursor + 4);
    building.minimumHeightDm = le16(data + cursor + 6);
    building.minX = sle16(data + cursor + 8);
    building.minY = sle16(data + cursor + 10);
    building.maxX = sle16(data + cursor + 12);
    building.maxY = sle16(data + cursor + 14);
    const uint16_t ringCount = le16(data + cursor + 16);
    output.stats.rings += ringCount;
    if (building.provenance < output.stats.provenance.size())
      ++output.stats.provenance[building.provenance];
    cursor += 18;
    building.rings.reserve(ringCount);
    for (uint16_t ringIndex = 0; ringIndex < ringCount; ++ringIndex) {
      if (cursor > end || end - cursor < 4)
        return fail(error, "truncated FMB v4 building ring");
      const uint16_t pointCount = le16(data + cursor);
      output.stats.points += pointCount;
      Ring ring;
      ring.hole = (data[cursor + 2] & 1U) != 0;
      cursor += 4;
      ring.points.reserve(pointCount);
      for (uint16_t pointIndex = 0; pointIndex < pointCount; ++pointIndex) {
        if (cursor > end || end - cursor < 4)
          return fail(error, "truncated FMB v4 building points");
        ring.points.push_back({sle16(data + cursor), sle16(data + cursor + 2)});
        cursor += 4;
      }
      const size_t wallBytes = (pointCount + 7U) / 8U;
      if (cursor > end || wallBytes > end - cursor)
        return fail(error, "truncated FMB v4 wall mask");
      ring.walls.reserve(pointCount);
      for (uint16_t pointIndex = 0; pointIndex < pointCount; ++pointIndex)
        ring.walls.push_back(
            (data[cursor + pointIndex / 8U] >> (pointIndex % 8U)) & 1U);
      cursor += wallBytes;
      building.rings.push_back(std::move(ring));
    }
    output.buildings.push_back(std::move(building));
  }
  if (cursor != end)
    return fail(error, "FMB v4 building section has trailing bytes");
  return true;
}

} // namespace map_building_block
