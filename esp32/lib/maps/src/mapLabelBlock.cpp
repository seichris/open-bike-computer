#include "mapLabelBlock.hpp"

#include "mapBlockFormat.hpp"

#include <algorithm>
#include <limits>

namespace map_label_block {
namespace {

uint16_t le16(const uint8_t *bytes) {
  return static_cast<uint16_t>(bytes[0]) |
         (static_cast<uint16_t>(bytes[1]) << 8U);
}

int16_t sle16(const uint8_t *bytes) {
  return static_cast<int16_t>(le16(bytes));
}

uint32_t le32(const uint8_t *bytes) {
  return static_cast<uint32_t>(bytes[0]) |
         (static_cast<uint32_t>(bytes[1]) << 8U) |
         (static_cast<uint32_t>(bytes[2]) << 16U) |
         (static_cast<uint32_t>(bytes[3]) << 24U);
}

bool fail(std::string *error, const char *message) {
  if (error != nullptr)
    *error = message;
  return false;
}

} // namespace

void Block::clear() {
  profileFingerprint = 0;
  stringCount = 0;
  highestGlyphId = 0;
  highestLanguageId = 0;
  runs.clear();
  labels.clear();
}

size_t Block::decodedBytes() const {
  size_t bytes = runs.capacity() * sizeof(ShapedRun) +
                 labels.capacity() * sizeof(RoadLabel);
  for (const ShapedRun &run : runs)
    bytes += run.glyphs.capacity() * sizeof(GlyphPlacement);
  for (const RoadLabel &label : labels) {
    bytes += label.variants.capacity() * sizeof(Variant);
    bytes += label.candidates.capacity() * sizeof(Candidate);
  }
  return bytes;
}

namespace {

// Checks every reference between the decoded tables and notes the highest
// glyph and language the block needs from its font.
bool resolveReferences(Block &block) {
  for (const ShapedRun &run : block.runs) {
    if (run.stringId == 0 || run.stringId > block.stringCount ||
        run.sizeId > 2 || run.glyphs.empty())
      return false;
    for (const GlyphPlacement &glyph : run.glyphs) {
      if (glyph.glyphId == 0)
        return false;
      block.highestGlyphId = std::max(block.highestGlyphId, glyph.glyphId);
    }
  }
  for (const RoadLabel &label : block.labels) {
    for (const Variant &variant : label.variants) {
      if (variant.stringId == 0 || variant.stringId > block.stringCount)
        return false;
      if (variant.languageId != 255)
        block.highestLanguageId =
            std::max(block.highestLanguageId, variant.languageId);
      for (uint8_t sizeId = 0; sizeId < 3; ++sizeId) {
        const uint16_t runId = variant.runIds[sizeId];
        if (runId == 0 || runId > block.runs.size())
          return false;
        const ShapedRun &run = block.runs[runId - 1U];
        if (run.stringId != variant.stringId || run.sizeId != sizeId)
          return false;
      }
    }
  }
  return true;
}

} // namespace

bool decode(const uint8_t *data, size_t size, uint16_t polylineCount,
            Block &output, std::string *error) {
  const auto block = map_block_format::ValidatedBlock::parse(data, size);
  if (block)
    return decode(*block, polylineCount, output, error);
  output.clear();
  if (data == nullptr || size < 4 || data[0] != 'F' || data[1] != 'M' ||
      data[2] != 'B')
    return fail(error, "invalid FMB header");
  return fail(error, "invalid label-aware FMB block");
}

bool decode(const map_block_format::ValidatedBlock &block, uint16_t polylineCount,
            Block &output, std::string *error) {
  output.clear();
  using map_block_format::SectionType;
  const auto strings = block.section(SectionType::Strings);
  if (strings.length == 0)
    return true;
  if (polylineCount != std::numeric_limits<uint16_t>::max() &&
      block.polylineCount() != polylineCount)
    return fail(error, "FMB geometry/label boundary mismatch");
  output.stringCount = le16(block.bytes(SectionType::Strings));
  const auto runs = block.section(SectionType::ShapedRuns);
  const uint8_t *data = block.bytes(SectionType::ShapedRuns);
  size_t cursor = 0;
  const size_t runEnd = cursor + runs.length;
  const uint16_t runCount = le16(data + cursor);
  cursor += 2;
  output.runs.reserve(runCount);
  for (uint16_t index = 0; index < runCount; ++index) {
    ShapedRun run;
    run.stringId = le16(data + cursor);
    run.sizeId = data[cursor + 2];
    const uint8_t glyphCount = data[cursor + 3];
    cursor += 4;
    run.glyphs.reserve(glyphCount);
    for (uint8_t glyphIndex = 0; glyphIndex < glyphCount; ++glyphIndex) {
      run.glyphs.push_back(
          {le16(data + cursor), sle16(data + cursor + 2),
           sle16(data + cursor + 4), sle16(data + cursor + 6)});
      cursor += 8;
    }
    output.runs.push_back(std::move(run));
  }
  if (cursor != runEnd)
    return fail(error, "invalid FMB shaped-run table");

  const auto labels = block.section(SectionType::RoadLabels);
  data = block.bytes(SectionType::RoadLabels);
  cursor = 0;
  const size_t labelEnd = cursor + labels.length;
  output.profileFingerprint = le32(data + cursor);
  const uint16_t labelCount = le16(data + cursor + 4);
  cursor += 6;
  output.labels.reserve(labelCount);
  for (uint16_t index = 0; index < labelCount; ++index) {
    RoadLabel label;
    label.polylineIndex = le16(data + cursor);
    label.rank = data[cursor + 2];
    label.minZoom = data[cursor + 3];
    label.maxZoom = data[cursor + 4];
    label.repeatGroup = le16(data + cursor + 5);
    const uint8_t variantCount = data[cursor + 7];
    const uint8_t candidateCount = data[cursor + 8];
    cursor += 9;
    if (label.polylineIndex >= polylineCount)
      return fail(error, "FMB label references missing polyline");
    label.variants.reserve(variantCount);
    for (uint8_t variantIndex = 0; variantIndex < variantCount;
         ++variantIndex) {
      Variant variant;
      variant.kind = data[cursor];
      variant.languageId = data[cursor + 1];
      variant.stringId = le16(data + cursor + 2);
      for (uint8_t sizeId = 0; sizeId < 3; ++sizeId)
        variant.runIds[sizeId] = le16(data + cursor + 4U + sizeId * 2U);
      cursor += 10;
      label.variants.push_back(variant);
    }
    label.candidates.reserve(candidateCount);
    for (uint8_t candidateIndex = 0; candidateIndex < candidateCount;
         ++candidateIndex) {
      label.candidates.push_back(
          {sle16(data + cursor), sle16(data + cursor + 2),
           sle16(data + cursor + 4), sle16(data + cursor + 6),
           data[cursor + 8], data[cursor + 9]});
      cursor += 10;
    }
    output.labels.push_back(std::move(label));
  }
  if (cursor != labelEnd || !resolveReferences(output)) {
    output.clear();
    return fail(error, "FMB label references are inconsistent");
  }
  return true;
}

} // namespace map_label_block
