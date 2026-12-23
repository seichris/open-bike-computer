#include "mapPoiBlock.hpp"

#include "mapBlockFormat.hpp"

namespace map_poi_block {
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

bool decode(const uint8_t *data, size_t size, Block &output,
            std::string *error) {
  const auto block = map_block_format::ValidatedBlock::parse(data, size);
  if (block)
    return decode(*block, output, error);
  output.clear();
  if (data == nullptr || size < 4 || data[0] != 'F' || data[1] != 'M' ||
      data[2] != 'B')
    return fail(error, "invalid FMB header");
  return fail(error, data[3] < 6 ? "invalid legacy FMB block" : "invalid FMB v6 block");
}

bool decode(const map_block_format::ValidatedBlock &block, Block &output,
            std::string *error) {
  output.clear();
  const auto section = block.section(map_block_format::SectionType::Pois);
  if (section.length == 0)
    return true;
  const uint8_t *data = block.bytes(map_block_format::SectionType::Pois);
  size_t cursor = 0;
  const size_t end = cursor + section.length;
  output.stats.sectionOffset = section.offset;
  output.stats.sectionBytes = section.length;
  const uint16_t count = le16(data + cursor);
  cursor += 8U;
  output.records.reserve(count);
  output.stats.records = count;
  for (uint16_t index = 0; index < count; ++index) {
    if (cursor > end || end - cursor < 8U)
      return fail(error, "truncated FMB v6 POI record");
    Record record;
    record.localX = sle16(data + cursor);
    record.localY = sle16(data + cursor + 2U);
    record.category = static_cast<Category>(data[cursor + 4U]);
    record.maximumZoom = data[cursor + 5U];
    record.rank = data[cursor + 6U];
    const size_t categoryIndex = static_cast<size_t>(data[cursor + 4U] - 1U);
    ++output.stats.categories[categoryIndex];
    output.records.push_back(record);
    cursor += 8U;
  }
  if (cursor != end)
    return fail(error, "FMB v6 POI section has trailing bytes");
  return true;
}

} // namespace map_poi_block
