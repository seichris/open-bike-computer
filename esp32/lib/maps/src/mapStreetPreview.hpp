#pragma once

#include "mapBlockFormat.hpp"
#include "mapByteOrder.hpp"

namespace map_street_preview {

struct Line {
  uint16_t color;
  uint8_t width;
  uint8_t maxZoom;
  uint8_t type;
  int16_t minX, minY, maxX, maxY;
};

struct Point {
  int16_t x, y;
};

// FMB puts geometry before its extension directory. Walk that prefix only.
// The reader bounds all reads and skips to the actual file size. The complete
// frame still goes through the regular full-block validator and decoder.
template <typename Reader, typename Select, typename Draw, typename Cancel>
bool visitGeometry(Reader &reader, Select select, Draw draw, Cancel cancelled) {
  using namespace map_byte_order;
  uint8_t header[4];
  if (!reader.read(header, sizeof(header)) || header[0] != 'F' ||
      header[1] != 'M' || header[2] != 'B' || header[3] < 1 ||
      header[3] > 6)
    return false;

  const bool typed = header[3] >= 2;
  uint32_t features = 0;
  uint32_t points = 0;
  for (const bool line : {false, true}) {
    uint8_t countBytes[2];
    if (!reader.read(countBytes, sizeof(countBytes)))
      return false;
    const uint16_t count = readLe16(countBytes);
    features += count;
    if (features > map_block_format::kMaximumFeatures)
      return false;
    for (uint16_t i = 0; i < count; ++i) {
      uint8_t record[15];
      const size_t style = 2U + line;
      const size_t bounds = style + 1U + typed;
      if (((i & 63U) == 0 && cancelled()) ||
          !reader.read(record, bounds + 10U))
        return false;
      const uint16_t countPoints = readLe16(record + bounds + 8);
      points += countPoints;
      if (points > map_block_format::kMaximumPoints)
        return false;
      if (!line || countPoints < 2 ||
          !select(Line{readLe16(record), record[2], record[style],
                       static_cast<uint8_t>(typed ? record[style + 1] : 0),
                       readLeI16(record + bounds), readLeI16(record + bounds + 2),
                       readLeI16(record + bounds + 4), readLeI16(record + bounds + 6)})) {
        if (!reader.skip(countPoints * 4U))
          return false;
        continue;
      }
      uint8_t coordinate[4];
      if (!reader.read(coordinate, sizeof(coordinate)))
        return false;
      Point previous{readLeI16(coordinate), readLeI16(coordinate + 2)};
      for (uint16_t point = 1; point < countPoints; ++point) {
        if (((point & 63U) == 0 && cancelled()) ||
            !reader.read(coordinate, sizeof(coordinate)))
          return false;
        const Point current{readLeI16(coordinate), readLeI16(coordinate + 2)};
        draw(previous, current, point == 1);
        previous = current;
      }
    }
  }
  return !cancelled();
}
} // namespace map_street_preview
