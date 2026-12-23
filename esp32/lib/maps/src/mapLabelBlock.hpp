#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

#ifdef ARDUINO
#include "../../utils/src/psram_allocator.hpp"
template <typename T>
using MapLabelVector = std::vector<T, PsramAllocator<T>>;
#else
template <typename T> using MapLabelVector = std::vector<T>;
#endif

namespace map_block_format { class ValidatedBlock; }

namespace map_label_block {

struct GlyphPlacement {
  uint16_t glyphId = 0;
  int16_t xOffset26_6 = 0;
  int16_t yOffset26_6 = 0;
  int16_t xAdvance26_6 = 0;
};

struct ShapedRun {
  uint16_t stringId = 0;
  uint8_t sizeId = 0;
  MapLabelVector<GlyphPlacement> glyphs;
};

struct Variant {
  uint8_t kind = 0;
  uint8_t languageId = 0;
  uint16_t stringId = 0;
  uint16_t runIds[3] = {0, 0, 0};
};

struct Candidate {
  int16_t startX = 0;
  int16_t startY = 0;
  int16_t endX = 0;
  int16_t endY = 0;
  uint8_t quality = 0;
  uint8_t flags = 0;
};

struct RoadLabel {
  uint16_t polylineIndex = 0;
  uint8_t rank = 0;
  uint8_t minZoom = 0;
  uint8_t maxZoom = 0;
  uint16_t repeatGroup = 0;
  MapLabelVector<Variant> variants;
  MapLabelVector<Candidate> candidates;
};

// Whether a road stretch the name can sit on reaches into the box, in block
// coordinates. A name is centered on its stretch, so a false result means it
// cannot appear in a view the box encloses.
inline bool reaches(const RoadLabel &label, int32_t minX, int32_t minY,
                    int32_t maxX, int32_t maxY) {
  for (const Candidate &road : label.candidates) {
    if ((road.startX >= minX || road.endX >= minX) &&
        (road.startX <= maxX || road.endX <= maxX) &&
        (road.startY >= minY || road.endY >= minY) &&
        (road.startY <= maxY || road.endY <= maxY))
      return true;
  }
  return false;
}

struct Block {
  uint32_t profileFingerprint = 0;
  uint16_t stringCount = 0;
  // Highest font references in the decoded tables.
  uint16_t highestGlyphId = 0;
  uint8_t highestLanguageId = 0;
  MapLabelVector<ShapedRun> runs;
  MapLabelVector<RoadLabel> labels;

  void clear();
  size_t decodedBytes() const;
  // Decoding proved the references inside the block, so only the two highest
  // font references are left to compare. Cheap enough for every frame.
  bool referencesResolve(uint16_t fontGlyphCount,
                         uint8_t fontLanguageCount) const {
    return highestGlyphId <= fontGlyphCount &&
           highestLanguageId <= fontLanguageCount;
  }
};

// Older valid FMB versions have no label section and produce an empty result.
bool decode(const uint8_t *data, size_t size, uint16_t polylineCount,
            Block &output, std::string *error = nullptr);
bool decode(const map_block_format::ValidatedBlock &block, uint16_t polylineCount,
            Block &output, std::string *error = nullptr);

} // namespace map_label_block
