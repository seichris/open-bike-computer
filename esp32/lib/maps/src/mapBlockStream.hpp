#pragma once

#include "mapBlockFormat.hpp"
#include "mapBuildingBlock.hpp"
#include "mapBuildingPages.hpp"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>

// Reads one FMB block front to back and keeps only what drawing needs, so a
// block never needs one allocation the size of its file:
//
// - street and area geometry, in segments of at most kSegmentBytes (or one
//   larger record);
// - the label, contour and POI sections, for as long as it takes to decode
//   them;
// - no building, only where the buildings are: pages the renderer reads again
//   from the same file when they come near the view.
//
// Every byte passes the block validator before it is interpreted here, and
// nothing may be used until finish() accepts the whole file.
namespace map_block_stream {

constexpr size_t kSegmentBytes = 32U * 1024U;
// Producers sort building records by their west edge, so consecutive records
// form a north-south strip. A run of them is the unit read from storage; its
// records are split into bands of equal height, the unit kept in memory.
constexpr size_t kRunBytes = 24U * 1024U;
constexpr int kBandShift = 10;
constexpr int kBands = 4;
static_assert((kBands << kBandShift) == 4096, "bands must cover a map block");

inline uint8_t bandOf(int16_t minY, int16_t maxY) {
  const int center = (static_cast<int>(minY) + maxY) / 2;
  return static_cast<uint8_t>(std::clamp(center >> kBandShift, 0, kBands - 1));
}

class Geometry {
public:
  void append(const uint8_t *data, size_t size) {
    while (size != 0) {
      if (payload_ != 0) {
        const size_t count = std::min(size, payload_);
        auto &segment = segments_.back();
        segment.insert(segment.end(), data, data + count);
        payload_ -= count;
        data += count;
        size -= count;
        if (payload_ == 0)
          endRecord();
        continue;
      }
      const size_t count = std::min(size, wanted_ - headBytes_);
      std::memcpy(head_ + headBytes_, data, count);
      headBytes_ += count;
      data += count;
      size -= count;
      if (headBytes_ != wanted_)
        break;
      headBytes_ = 0;
      if (stage_ == Stage::Magic) {
        version_ = head_[3];
        stage_ = Stage::Polygons;
        wanted_ = 2;
      } else if (!counted_) {
        remaining_ = map_building_pages::detail::le16(head_);
        records().reserve(remaining_);
        counted_ = true;
        remaining_ == 0 ? endTable() : beginRecord();
      } else {
        const size_t points = map_building_pages::detail::le16(head_ + wanted_ - 2U);
        place(wanted_, points * 4U);
        if (payload_ == 0)
          endRecord();
      }
    }
  }

  uint8_t version() const { return version_; }
  const MapBuildingVector<const uint8_t *> &polygons() const { return polygons_; }
  const MapBuildingVector<const uint8_t *> &polylines() const { return polylines_; }
  size_t retainedBytes() const {
    size_t bytes = (polygons_.capacity() + polylines_.capacity()) * sizeof(const uint8_t *);
    for (const auto &segment : segments_)
      bytes += segment.capacity();
    return bytes;
  }

private:
  enum class Stage : uint8_t { Magic, Polygons, Polylines, Done };

  MapBuildingVector<const uint8_t *> &records() {
    return stage_ == Stage::Polygons ? polygons_ : polylines_;
  }
  void beginRecord() {
    // Color, line width, maximum zoom, type, bounds and point count.
    wanted_ = 13U + (version_ >= 2 ? 1U : 0U) + (stage_ == Stage::Polylines ? 1U : 0U);
  }
  void endRecord() {
    if (--remaining_ == 0)
      endTable();
  }
  void endTable() {
    counted_ = false;
    wanted_ = 2;
    stage_ = stage_ == Stage::Polygons ? Stage::Polylines : Stage::Done;
  }
  void place(size_t headBytes, size_t payload) {
    const size_t bytes = headBytes + payload;
    if (segments_.empty() ||
        segments_.back().capacity() - segments_.back().size() < bytes) {
      // Reserved once and never grown: record pointers stay valid, also when
      // the outer vector moves its segments.
      MapBuildingVector<uint8_t> segment;
      segment.reserve(std::max(bytes, kSegmentBytes));
      segments_.push_back(std::move(segment));
    }
    auto &segment = segments_.back();
    records().push_back(segment.data() + segment.size());
    segment.insert(segment.end(), head_, head_ + headBytes);
    payload_ = payload;
  }

  MapBuildingVector<MapBuildingVector<uint8_t>> segments_;
  MapBuildingVector<const uint8_t *> polygons_;
  MapBuildingVector<const uint8_t *> polylines_;
  uint8_t head_[16] = {};
  size_t headBytes_ = 0;
  size_t wanted_ = 4;
  size_t payload_ = 0;
  uint32_t remaining_ = 0;
  uint8_t version_ = 0;
  Stage stage_ = Stage::Magic;
  bool counted_ = false;
};

// Walks a validated building section and lists its pages.
class BuildingIndex {
public:
  MapBuildingVector<map_building_pages::StoredPage> pages;
  map_building_block::Stats stats;

  void append(const uint8_t *data, size_t size, uint32_t fileOffset) {
    const uint8_t *const end = data + size;
    if (sectionHeader_ != 0) {
      const size_t count = std::min(size, sectionHeader_);
      sectionHeader_ -= count;
      data += count;
      runOffset_ = fileOffset + static_cast<uint32_t>(count);
    }
    // The checksum covers whole stretches of a run: a call for every header
    // would cost more than reading the block.
    const uint8_t *unsummed = data;
    const auto sum = [&] {
      crc_ = map_building_pages::detail::extendCrc(
          crc_, unsummed, static_cast<size_t>(data - unsummed));
      unsummed = data;
    };
    while (data != end) {
      const size_t left = static_cast<size_t>(end - data);
      if (skip_ != 0) {
        const size_t count = std::min(left, skip_);
        skip_ -= count;
        data += count;
        recordBytes_ += count;
        if (skip_ != 0 || rings_ != 0)
          continue;
        endRecord();
        if (runBytes_ >= kRunBytes) {
          sum();
          closeRun();
        }
        continue;
      }
      const size_t wanted = rings_ == 0 ? kRecordBytes : kRingBytes;
      const size_t count = std::min(left, wanted - headBytes_);
      std::memcpy(head_ + headBytes_, data, count);
      headBytes_ += count;
      data += count;
      recordBytes_ += count;
      if (headBytes_ != wanted)
        break;
      headBytes_ = 0;
      if (rings_ == 0) {
        for (size_t index = 0; index < 4; ++index)
          bounds_[index] = map_building_pages::detail::sle16(head_ + 8U + 2U * index);
        rings_ = map_building_pages::detail::le16(head_ + 16);
        if (head_[2] < stats.provenance.size())
          ++stats.provenance[head_[2]];
        ++stats.records;
        stats.rings += rings_;
      } else {
        const size_t points = map_building_pages::detail::le16(head_);
        stats.points += points;
        skip_ = points * 4U + (points + 7U) / 8U;
        --rings_;
      }
    }
    sum();
  }

  void finish() { closeRun(); }

private:
  static constexpr size_t kRecordBytes = 18;
  static constexpr size_t kRingBytes = 4;

  void endRecord() {
    auto &page = bands_[bandOf(bounds_[1], bounds_[3])];
    auto &entry = page.entry;
    if (entry.records == 0) {
      entry.minX = bounds_[0];
      entry.minY = bounds_[1];
      entry.maxX = bounds_[2];
      entry.maxY = bounds_[3];
    }
    entry.minX = std::min(entry.minX, bounds_[0]);
    entry.minY = std::min(entry.minY, bounds_[1]);
    entry.maxX = std::max(entry.maxX, bounds_[2]);
    entry.maxY = std::max(entry.maxY, bounds_[3]);
    ++entry.records;
    page.residentBytes += recordBytes_;
    runBytes_ += recordBytes_;
    recordBytes_ = 0;
  }
  void closeRun() {
    for (int band = 0; band < kBands; ++band) {
      auto &page = bands_[band];
      if (page.entry.records == 0)
        continue;
      page.entry.offset = runOffset_;
      page.entry.length = runBytes_;
      page.entry.crc32 = crc_ ^ 0xFFFFFFFFU;
      page.residentBytes += map_building_pages::kSectionHeaderBytes;
      page.firstRecord = static_cast<uint16_t>(runFirstRecord_);
      page.band = static_cast<uint8_t>(band);
      pages.push_back(page);
      page = {};
    }
    runOffset_ += runBytes_;
    runBytes_ = 0;
    crc_ = 0xFFFFFFFFU;
    runFirstRecord_ = stats.records;
  }

  std::array<map_building_pages::StoredPage, kBands> bands_{};
  uint8_t head_[kRecordBytes] = {};
  int16_t bounds_[4] = {};
  size_t headBytes_ = 0;
  size_t sectionHeader_ = map_building_pages::kSectionHeaderBytes;
  size_t skip_ = 0;
  uint32_t rings_ = 0;
  uint32_t recordBytes_ = 0;
  uint32_t runOffset_ = 0;
  uint32_t runBytes_ = 0;
  uint32_t runFirstRecord_ = 0;
  uint32_t crc_ = 0xFFFFFFFFU;
};

// Copies one page's records out of its run into `section` (residentBytes
// long) as an ordinary building section, and their numbers in the block into
// `records`. The run must match the checksum taken when its block was
// validated, so a changed file or a bad read is refused.
inline bool extractPage(const uint8_t *run, size_t size,
                        const map_building_pages::StoredPage &page, uint8_t *section,
                        MapBuildingVector<uint16_t> &records) {
  using map_building_pages::detail::le16;
  using map_building_pages::detail::sle16;
  records.clear();
  if (size != page.entry.length ||
      map_building_pages::crc32(run, size) != page.entry.crc32)
    return false;
  records.reserve(page.entry.records);
  size_t output = map_building_pages::kSectionHeaderBytes;
  uint32_t points = 0;
  uint16_t number = page.firstRecord;
  for (size_t cursor = 0; cursor < size; ++number) {
    const size_t start = cursor;
    const uint16_t rings = le16(run + cursor + 16);
    cursor += 18;
    uint32_t recordPoints = 0;
    for (uint16_t ring = 0; ring < rings; ++ring) {
      const uint16_t count = le16(run + cursor);
      cursor += 4U + 4U * count + (count + 7U) / 8U;
      recordPoints += count;
    }
    if (bandOf(sle16(run + start + 10), sle16(run + start + 14)) != page.band)
      continue;
    if (cursor - start > page.residentBytes - output)
      return false;
    std::memcpy(section + output, run + start, cursor - start);
    output += cursor - start;
    points += recordPoints;
    records.push_back(number);
  }
  if (output != page.residentBytes || records.size() != page.entry.records)
    return false;
  const uint16_t count = page.entry.records;
  const uint8_t header[map_building_pages::kSectionHeaderBytes] = {
      static_cast<uint8_t>(count), static_cast<uint8_t>(count >> 8U), 0, 0,
      static_cast<uint8_t>(points), static_cast<uint8_t>(points >> 8U),
      static_cast<uint8_t>(points >> 16U), static_cast<uint8_t>(points >> 24U)};
  std::memcpy(section, header, sizeof(header));
  return true;
}

class BlockStream {
public:
  explicit BlockStream(size_t fileBytes)
      : validator_("block.fmb"), fileBytes_(fileBytes) {}

  Geometry geometry;
  BuildingIndex buildings;

  bool feed(const uint8_t *data, size_t size) {
    using map_block_format::SectionType;
    if (size > fileBytes_ - seen_ || !validator_.feed(data, size))
      return false;
    const size_t begin = seen_;
    seen_ += size;
    const size_t extension = validator_.extensionStart();
    const size_t geometryEnd = extension == 0 ? seen_ : std::min(seen_, extension);
    size_t cursor = begin;
    if (cursor < geometryEnd) {
      geometry.append(data, geometryEnd - cursor);
      cursor = geometryEnd;
    }
    const auto first = validator_.section(SectionType::Strings);
    if (first.length == 0)
      return true; // No sections in this version, or the directory continues.
    const auto building = validator_.section(SectionType::Buildings);
    if (!allocated_) {
      if (building.length > fileBytes_ - first.offset)
        return false;
      sections_.reserve(fileBytes_ - first.offset - building.length);
      allocated_ = true;
    }
    cursor = std::max<size_t>(cursor, first.offset);
    while (cursor < seen_) {
      const uint8_t *bytes = data + (cursor - begin);
      const size_t buildingEnd = static_cast<size_t>(building.offset) + building.length;
      const bool inBuildings =
          building.length != 0 && cursor >= building.offset && cursor < buildingEnd;
      const size_t end =
          inBuildings ? std::min(seen_, buildingEnd)
                      : (building.length != 0 && cursor < building.offset
                             ? std::min<size_t>(seen_, building.offset)
                             : seen_);
      if (inBuildings)
        buildings.append(bytes, end - cursor, static_cast<uint32_t>(cursor));
      else
        sections_.insert(sections_.end(), bytes, bytes + (end - cursor));
      cursor = end;
    }
    return true;
  }

  // True once the complete file was valid. The view lists every section but
  // the buildings and borrows this stream.
  std::optional<map_block_format::ValidatedBlock> finish() {
    if (seen_ != fileBytes_)
      return std::nullopt;
    buildings.finish();
    return map_block_format::ValidatedBlock::withoutBuildings(validator_, sections_.data());
  }

private:
  map_block_format::StreamValidator validator_;
  MapBuildingVector<uint8_t> sections_;
  size_t fileBytes_;
  size_t seen_ = 0;
  bool allocated_ = false;
};

} // namespace map_block_stream
