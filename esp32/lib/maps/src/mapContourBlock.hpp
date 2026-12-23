#pragma once
#include "mapBlockFormat.hpp"
#include "mapBuildingBlock.hpp"
#include "mapByteOrder.hpp"

namespace map_contour_block {
struct Record {
  int16_t elevationM = 0;
  uint8_t flags = 0;
  uint32_t pointOffset = 0;
  uint16_t pointCount = 0;
  int16_t minX = 0, minY = 0, maxX = 0, maxY = 0;
};
struct Block {
  uint16_t minorIntervalM = 0, indexIntervalM = 0;
  MapBuildingVector<Record> records;
  MapBuildingVector<map_building_block::Point> points;
  size_t decodedBytes() const {
    return records.capacity() * sizeof(Record) + points.capacity() * sizeof(map_building_block::Point);
  }
};

inline bool decode(const map_block_format::ValidatedBlock &block, Block &output,
                   bool (*cancelled)() = nullptr) {
  output = {};
  if (cancelled && cancelled()) return false;
  const auto section = block.section(map_block_format::SectionType::Contours);
  if (section.length == 0) return true;
  const uint8_t *data = block.bytes(map_block_format::SectionType::Contours);
  const auto u16 = [&](size_t offset) { return map_byte_order::readLe16(data + offset); };
  const auto u32 = [&](size_t offset) {
    return uint32_t(u16(offset)) | (uint32_t(u16(offset + 2)) << 16);
  };
  const auto s16 = [&](size_t offset) { return static_cast<int16_t>(u16(offset)); };
  size_t offset = 0;
  Block result;
  result.minorIntervalM = u16(offset + 2); result.indexIntervalM = u16(offset + 4);
  const uint16_t count = u16(offset + 6);
  result.records.reserve(count); result.points.reserve(u32(offset + 8));
  offset += 12;
  for (uint16_t index = 0; index < count; ++index) {
    if (cancelled && cancelled()) return false;
    Record record;
    record.elevationM = s16(offset); record.flags = data[offset + 2];
    record.pointCount = u16(offset + 4); record.pointOffset = result.points.size();
    record.minX = s16(offset + 6); record.minY = s16(offset + 8);
    record.maxX = s16(offset + 10); record.maxY = s16(offset + 12); offset += 14;
    int16_t x = 0, y = 0;
    for (uint16_t point = 0; point < record.pointCount; ++point) {
      if ((point & 31U) == 0 && cancelled && cancelled()) return false;
      x += s16(offset); y += s16(offset + 2); offset += 4;
      result.points.push_back({x, y});
    }
    result.records.push_back(record);
  }
  output = std::move(result);
  return true;
}

inline bool decode(const uint8_t *data, size_t size, Block &output,
                   bool (*cancelled)() = nullptr) {
  const auto block = map_block_format::ValidatedBlock::parse(data, size, cancelled);
  if (block)
    return decode(*block, output, cancelled);
  output = {};
  return false;
}
} // namespace map_contour_block
