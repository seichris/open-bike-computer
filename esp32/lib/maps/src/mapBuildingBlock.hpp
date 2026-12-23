#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

#ifdef ARDUINO
#include "../../utils/src/psram_allocator.hpp"
template <typename T>
using MapBuildingVector = std::vector<T, PsramAllocator<T>>;
#else
template <typename T> using MapBuildingVector = std::vector<T>;
#endif

namespace map_block_format { class ValidatedBlock; }

namespace map_building_block {

struct Point {
  int16_t x = 0;
  int16_t y = 0;
};

struct Ring {
  bool hole = false;
  MapBuildingVector<Point> points;
  MapBuildingVector<uint8_t> walls;
};

struct Building {
  uint8_t typeId = 100;
  uint8_t flags = 0;
  uint8_t provenance = 0;
  uint16_t heightDm = 0;
  uint16_t minimumHeightDm = 0;
  int16_t minX = 0;
  int16_t minY = 0;
  int16_t maxX = 0;
  int16_t maxY = 0;
  MapBuildingVector<Ring> rings;
};

struct Stats {
  uint32_t records = 0;
  uint32_t rings = 0;
  uint32_t points = 0;
  std::array<uint32_t, 5> provenance = {};
};

// Read-only views borrow the validated FMB payload owned by the map cache.
struct PackedPoints {
  const uint8_t *bytes = nullptr;
  uint16_t count = 0;
  size_t size() const { return count; }
  Point operator[](size_t index) const;
};

struct PackedWalls {
  const uint8_t *bytes = nullptr;
  uint16_t count = 0;
  size_t size() const { return count; }
  bool operator[](size_t index) const {
    return (bytes[index / 8U] >> (index % 8U)) & 1U;
  }
};

struct PackedRing {
  bool hole;
  PackedPoints points;
  PackedWalls walls;
};

struct PackedRings {
  struct Iterator {
    const uint8_t *bytes;
    uint16_t remaining;
    PackedRing operator*() const;
    Iterator &operator++();
    bool operator!=(const Iterator &other) const {
      return remaining != other.remaining;
    }
  };
  const uint8_t *bytes = nullptr;
  uint16_t count = 0;
  size_t size() const { return count; }
  Iterator begin() const { return {bytes, count}; }
  Iterator end() const { return {nullptr, 0}; }
};

struct PackedBuilding {
  uint8_t flags;
  uint16_t heightDm;
  uint16_t minimumHeightDm;
  int16_t minX;
  int16_t minY;
  int16_t maxX;
  int16_t maxY;
  PackedRings rings;
};

class PackedBlock {
public:
  bool index(const map_block_format::ValidatedBlock &block,
             bool (*cancelled)());
  // Indexes a standalone, already validated building section (an FMD1 page).
  bool indexSection(const uint8_t *section, size_t length, bool (*cancelled)());
  size_t size() const { return offsets_.size(); }
  PackedBuilding operator[](size_t index) const;
  Stats stats;

private:
  const uint8_t *bytes_ = nullptr;
  MapBuildingVector<uint32_t> offsets_;
};

struct Block {
  MapBuildingVector<Building> buildings;
  Stats stats;
  void clear() {
    buildings.clear();
    stats = {};
  }
  size_t decodedBytes() const;
};

// Older valid FMB versions have no building section and produce an empty result.
bool decode(const uint8_t *data, size_t size, Block &output,
            std::string *error = nullptr);
bool decode(const map_block_format::ValidatedBlock &block, Block &output,
            std::string *error = nullptr);

} // namespace map_building_block
