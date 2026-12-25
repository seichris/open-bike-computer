#include "../../lib/maps/src/mapBlockFormat.hpp"
#include "../../lib/maps/src/mapLabelBlock.hpp"

#include <algorithm>
#include <cassert>
#include <cstdint>
#include <iostream>
#include <string>
#include <vector>

static void append16(std::vector<uint8_t> &data, uint16_t value) {
  data.push_back(static_cast<uint8_t>(value));
  data.push_back(static_cast<uint8_t>(value >> 8U));
}

static void append32(std::vector<uint8_t> &data, uint32_t value) {
  for (uint8_t shift = 0; shift < 32; shift += 8)
    data.push_back(static_cast<uint8_t>(value >> shift));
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

static std::vector<uint8_t> fixture(uint8_t version = 3, uint8_t kind = 0,
                                    uint8_t language = 0,
                                    uint16_t lastGlyph = 1) {
  std::vector<uint8_t> data = {
      'F', 'M', 'B', version, 0, 0, 1, 0, // header, no polygons, one line
      0x34, 0x12, 2, 5, 7,           // color, width, zoom, type
      0, 0, 0, 0, 100, 0, 0, 0,     // bbox
      2, 0, 0, 0, 0, 0, 100, 0, 0, 0, // points
      'E', 'X', 'T', static_cast<uint8_t>('0' + version), version, 0, 0, 0,
  };
  std::vector<uint8_t> strings = {1, 0, 4, 0, 'M', 'a', 'i', 'n'};
  std::vector<uint8_t> runs = {3, 0};
  for (uint8_t size = 0; size < 3; ++size) {
    append16(runs, 1);
    runs.push_back(size);
    runs.push_back(1);
    append16(runs, size == 2 ? lastGlyph : 1);
    append16(runs, 0);
    append16(runs, 0);
    append16(runs, static_cast<uint16_t>((12 + size * 3) * 64));
  }
  std::vector<uint8_t> labels;
  append32(labels, 0x12345678);
  append16(labels, 1);
  append16(labels, 0); // polyline
  labels.insert(labels.end(), {0, 0, 5});
  append16(labels, 42);
  labels.insert(labels.end(), {1, 1});
  labels.insert(labels.end(), {kind, language});
  append16(labels, 1);
  append16(labels, 1);
  append16(labels, 2);
  append16(labels, 3);
  append16(labels, 10);
  append16(labels, 0);
  append16(labels, 90);
  append16(labels, 0);
  labels.insert(labels.end(), {200, 0});

  std::vector<std::vector<uint8_t>> sections = {strings, runs, labels};
  if (version == 4)
    sections.push_back({0, 0, 0, 0, 0, 0, 0, 0});
  uint32_t offset =
      static_cast<uint32_t>(data.size() + sections.size() * 16U);
  for (uint8_t index = 0; index < sections.size(); ++index) {
    data.push_back(index + 1);
    data.push_back(1);
    append16(data, 0);
    append32(data, offset);
    append32(data, static_cast<uint32_t>(sections[index].size()));
    append32(data, crc32(sections[index]));
    offset += sections[index].size();
  }
  for (const auto &section : sections)
    data.insert(data.end(), section.begin(), section.end());
  return data;
}

// Checks a block against its font the way an install does: as a stream.
static bool streamed(const std::vector<uint8_t> &data, size_t chunk,
                     map_block_format::LabelReferences &references) {
  references.reset();
  map_block_format::StreamValidator validator("block.fmb", &references);
  for (size_t offset = 0; offset < data.size(); offset += chunk)
    if (!validator.feed(data.data() + offset, std::min(chunk, data.size() - offset)))
      return false;
  return validator.finish();
}

// The streamed check and the renderer's decoder accept the same blocks and
// report the same references: every byte of the label sections is changed in
// turn, under a correct checksum.
static void testStreamedReferencesMatchTheDecoder() {
  static map_block_format::LabelReferences references;
  const auto valid = fixture(3, 1, 2, 7);
  const auto parsed = map_block_format::ValidatedBlock::parse(valid.data(), valid.size());
  assert(parsed);
  size_t accepted = 0, rejected = 0, inconsistent = 0;
  for (uint8_t type = 1; type <= 3; ++type) {
    const auto section = parsed->section(static_cast<map_block_format::SectionType>(type));
    for (size_t offset = section.offset; offset < section.offset + section.length; ++offset) {
      for (int value = 0; value < 256; ++value) {
        auto data = valid;
        data[offset] = static_cast<uint8_t>(value);
        const std::vector<uint8_t> changed(
            data.begin() + section.offset,
            data.begin() + section.offset + section.length);
        std::vector<uint8_t> checksum;
        append32(checksum, crc32(changed));
        std::copy(checksum.begin(), checksum.end(),
                  data.begin() + 31 + 8 + (type - 1) * 16 + 12);
        map_label_block::Block block;
        const bool decoded = map_label_block::decode(data.data(), data.size(), 1, block);
        assert(streamed(data, 5, references) == decoded);
        if (!decoded) {
          ++rejected;
          inconsistent += map_block_format::validate(data.data(), data.size());
          continue;
        }
        ++accepted;
        assert(references.profileFingerprint == block.profileFingerprint);
        assert(references.highestGlyphId == block.highestGlyphId);
        assert(references.highestLanguageId == block.highestLanguageId);
      }
    }
  }
  // The change set covers blocks only the reference check refuses.
  assert(accepted > 1000 && rejected > 1000 && inconsistent > 0);
}

int main() {
  testStreamedReferencesMatchTheDecoder();
  const auto data = fixture();
  map_label_block::Block block;
  std::string error;
  assert(map_label_block::decode(data.data(), data.size(), 1, block, &error));
  assert(block.profileFingerprint == 0x12345678);
  assert(block.stringCount == 1);
  assert(block.runs.size() == 3);
  assert(block.labels.size() == 1);
  assert(block.labels[0].candidates[0].endX == 90);
  assert(block.referencesResolve(1, 0));
  assert(!block.referencesResolve(0, 0));

  // The font has to hold the highest glyph and language the block uses.
  const auto translated = fixture(3, 1, 3, 900);
  map_label_block::Block needsFont;
  assert(map_label_block::decode(translated.data(), translated.size(), 1,
                                 needsFont, &error));
  assert(needsFont.referencesResolve(900, 3));
  assert(needsFont.referencesResolve(901, 4));
  assert(!needsFont.referencesResolve(899, 3));
  assert(!needsFont.referencesResolve(900, 2));
  needsFont.clear();
  assert(needsFont.referencesResolve(0, 0));
  const auto noGlyph = fixture(3, 0, 0, 0);
  assert(!map_label_block::decode(noGlyph.data(), noGlyph.size(), 1, needsFont,
                                  &error));

  // A name is skipped only when no stretch it can sit on reaches the view.
  const auto &name = block.labels[0];
  const auto &road = name.candidates[0];
  const int32_t left = std::min(road.startX, road.endX);
  const int32_t right = std::max(road.startX, road.endX);
  const int32_t low = std::min(road.startY, road.endY);
  const int32_t high = std::max(road.startY, road.endY);
  assert(map_label_block::reaches(name, left, low, right, high));
  assert(map_label_block::reaches(name, right, high, right + 9, high + 9));
  assert(map_label_block::reaches(name, left - 9, low - 9, left, low));
  assert(map_label_block::reaches(name, left + 1, low - 5, right - 1, high + 5));
  assert(!map_label_block::reaches(name, right + 1, low, right + 9, high));
  assert(!map_label_block::reaches(name, left - 9, low, left - 1, high));
  assert(!map_label_block::reaches(name, left, high + 1, right, high + 9));
  assert(!map_label_block::reaches(name, left, low - 9, right, low - 1));
  assert(!map_label_block::reaches({}, left, low, right, high));

  const auto dataV4 = fixture(4);
  map_label_block::Block blockV4;
  assert(map_label_block::decode(dataV4.data(), dataV4.size(), 1, blockV4,
                                 &error));
  assert(blockV4.profileFingerprint == block.profileFingerprint);
  assert(blockV4.labels.size() == 1);

  map_label_block::Block legacy;
  const std::vector<uint8_t> v2 = {'F', 'M', 'B', 2, 0, 0, 0, 0};
  assert(map_label_block::decode(v2.data(), v2.size(), 0, legacy, &error));
  assert(legacy.labels.empty());
  assert(!map_label_block::decode(data.data(), data.size(), 0, legacy, &error));

  const auto validated = map_block_format::ValidatedBlock::parse(data.data(), data.size());
  assert(validated && validated->polylineCount() == 1);
  assert(map_label_block::decode(*validated, 1, block, &error));
  assert(block.runs.size() == 3 && block.labels.size() == 1);
  assert(!map_label_block::decode(*validated, 0, block, &error));

  auto corrupt = dataV4;
  corrupt.back() ^= 1; // A bad building CRC also invalidates the label view.
  assert(!map_label_block::decode(corrupt.data(), corrupt.size(), 1, block, &error));
  assert(block.labels.empty() && block.runs.empty());
  assert(!map_label_block::decode(v2.data(), 4, 0, block, &error));

  std::cout << "map label block tests passed\n";
  return 0;
}
