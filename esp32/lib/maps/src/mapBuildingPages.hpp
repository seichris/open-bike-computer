#pragma once

// FMD1 building pages: a per-block sidecar (`<bx>_<by>.fmd`) holding a
// crowded block's buildings as spatial pages. Each page is an FMB v4
// building section within the standard per-block building limits, so the
// renderer keeps only the pages near the view resident and its memory and
// per-frame work stay bounded however many buildings a block holds.
// docs/fmd-building-pages.md is the wire contract.

#include <algorithm>
#include <climits>
#include <cstddef>
#include <cstdint>
#include <numeric>
#include <vector>

#if defined(ESP_PLATFORM)
#include <esp_rom_crc.h>
#endif

#include "mapBlockFormat.hpp"
#include "mapBuildingBlock.hpp"

#ifndef MAP_BUILDING_PAGES_RUNTIME_ENABLED
// Paged maps come only from the development map channel until each board's
// physical building-page gate passes; see docs/fmd-building-pages.md.
#if defined(MAP_STREAM_DEVELOPMENT_TRUST) && MAP_STREAM_DEVELOPMENT_TRUST
#define MAP_BUILDING_PAGES_RUNTIME_ENABLED 1
#else
#define MAP_BUILDING_PAGES_RUNTIME_ENABLED 0
#endif
#endif

namespace map_building_pages {

constexpr uint8_t kVersion = 1;
constexpr size_t kHeaderBytes = 16;
constexpr size_t kEntryBytes = 24;
constexpr uint16_t kMaximumPages = 1024;
constexpr size_t kMaximumPageBytes = map_block_format::kMaximumBlockBytes;
constexpr size_t kMaximumFileBytes = 16U * 1024U * 1024U;
constexpr size_t kMaximumDirectoryBytes =
    kHeaderBytes + kEntryBytes * static_cast<size_t>(kMaximumPages);
// Renderer residency budget across every cached block. The nearest page is
// always chosen (it is at most kMaximumPageBytes), farther ones only while
// the budget lasts. Loading also needs pageFitsMemory.
constexpr size_t kResidentBudgetBytes = 1024U * 1024U;
// External memory left free for drawing the frame once pages are resident.
// Pages are optional detail: a view short of memory shows fewer buildings
// instead of no map.
constexpr size_t kWorkingHeadroomBytes = 512U * 1024U;

inline bool pageFitsMemory(size_t freeBytes, size_t largestBlock, size_t length) {
  return largestBlock >= length && freeBytes >= kWorkingHeadroomBytes &&
         freeBytes - kWorkingHeadroomBytes >= length;
}
// A rendered building is keyed by source and record. Source 0 is the
// block's own building section (up to the dense limit of 20,480 records);
// page p is source p + 1.
constexpr uint32_t kSourceShift = 15;
constexpr uint32_t kRecordMask = (1U << kSourceShift) - 1U;
static_assert(map_block_format::kMaximumDenseFmb4Buildings <= kRecordMask + 1U,
              "inline building records must fit the record field");
static_assert(map_block_format::kMaximumBuildings <= kRecordMask + 1U,
              "page records must fit the record field");

inline uint32_t sourceKey(uint32_t source, uint32_t record) {
  return (source << kSourceShift) | record;
}
inline uint32_t sourceOf(uint32_t key) { return key >> kSourceShift; }
inline uint32_t recordOf(uint32_t key) { return key & kRecordMask; }

struct PageEntry {
  uint32_t offset = 0;
  uint32_t length = 0;
  uint32_t crc32 = 0;
  uint16_t records = 0;
  int16_t minX = 0;
  int16_t minY = 0;
  int16_t maxX = 0;
  int16_t maxY = 0;
};

constexpr size_t kSectionHeaderBytes = 8;
constexpr uint8_t kNoBand = 0xFF;

// A piece of a block's buildings the renderer can load by itself: a page of
// the FMD1 sidecar, or one band of a run of records inside the block's own
// building section (mapBlockStream.hpp). For a band, `entry` gives the run's
// byte range and checksum and the band's own record count and bounds.
struct StoredPage {
  PageEntry entry;
  uint32_t residentBytes = 0;
  uint16_t firstRecord = 0;
  uint8_t band = kNoBand;
};

struct Directory {
  uint32_t records = 0;
  uint32_t points = 0;
  MapBuildingVector<PageEntry> pages;
  bool empty() const { return pages.empty(); }
};


// Reads the page count from the 16-byte header, or 0 when the header is not
// a supported FMD1 header for a file of `fileBytes`.

// Parses the header and `pageCount` directory entries (the first
// kHeaderBytes + pageCount * kEntryBytes bytes of the file) and checks the
// canonical layout: pages back to back in directory order, ending exactly
// at `fileBytes`, each within kMaximumPageBytes and the standard building
// record limit, with ordered bounds.

// Complete structural validation of one loaded page against its directory
// entry: CRC-32, the FMB v4 building-section layout and standard limits,
// record bounds equal to their rings, and every record inside the entry
// bounds. The renderer never indexes a page that fails. When `provenance`
// is given, each record's provenance class (0-4) is counted into it.

// Install-time validation of a streamed sidecar without buffering a page:
// header and directory layout, per-page CRC-32 and section header. The
// renderer repeats the complete record validation before indexing a page.
class StreamValidator {
public:
  bool feed(const uint8_t *data, size_t size);
  bool finish();
  bool failed() const { return failed_; }

private:
  bool fail() {
    failed_ = true;
    return false;
  }
  bool startPage();
  bool feedPageByte(uint8_t byte);

  bool failed_ = false;
  size_t seen_ = 0;
  uint16_t pageCount_ = 0;
  size_t directoryBytes_ = 0;
  MapBuildingVector<uint8_t> directory_;
  Directory parsed_;
  size_t page_ = 0;
  size_t pageSeen_ = 0;
  uint32_t pageCrc_ = 0xFFFFFFFFU;
  uint8_t sectionHeader_[8] = {};
  uint64_t declaredFileBytes_ = 0;
  uint32_t pointsSeen_ = 0;
};

// Chooses which pages to keep resident. Candidates are pages near the view;
// the caller supplies their squared distance from the focus and their byte
// length. Pages are taken nearest first (ties by block, then page) until the
// next one would exceed the budget, so the resident set is always the
// nearest prefix; the nearest page is always taken. Returns the chosen
// candidate indexes in that order. Candidates and the result live in PSRAM:
// four cached blocks of 1,024 pages would otherwise take 128 KiB of
// internal RAM.
struct ResidencyCandidate {
  double distanceSquared = 0.0;
  int32_t blockX = 0;
  int32_t blockY = 0;
  uint16_t page = 0;
  uint32_t length = 0;
};

// Squared distance from a point to a page's bounds (0 inside), all in the
// same world coordinates.

// ---- implementation (header-only so every host check links it) ----

namespace detail {

inline uint16_t le16(const uint8_t *bytes) {
  return static_cast<uint16_t>(bytes[0]) |
         (static_cast<uint16_t>(bytes[1]) << 8U);
}

inline int16_t sle16(const uint8_t *bytes) { return static_cast<int16_t>(le16(bytes)); }

inline uint32_t le32(const uint8_t *bytes) {
  return static_cast<uint32_t>(bytes[0]) |
         (static_cast<uint32_t>(bytes[1]) << 8U) |
         (static_cast<uint32_t>(bytes[2]) << 16U) |
         (static_cast<uint32_t>(bytes[3]) << 24U);
}

inline uint32_t extendCrc(uint32_t crc, const uint8_t *data, size_t size) {
#if defined(ESP_PLATFORM)
  return ~esp_rom_crc32_le(~crc, data, static_cast<uint32_t>(size));
#else
  for (size_t index = 0; index < size; ++index) {
    crc ^= data[index];
    for (uint8_t bit = 0; bit < 8; ++bit)
      crc = (crc >> 1U) ^ (0xEDB88320U & (0U - (crc & 1U)));
  }
  return crc;
#endif
}

} // namespace detail

inline uint32_t crc32(const uint8_t *data, size_t size) {
  return detail::extendCrc(0xFFFFFFFFU, data, size) ^ 0xFFFFFFFFU;
}

inline uint16_t pageCount(const uint8_t *header, size_t headerBytes, size_t fileBytes) {
  if (header == nullptr || headerBytes < kHeaderBytes ||
      fileBytes > kMaximumFileBytes || header[0] != 'F' || header[1] != 'M' ||
      header[2] != 'D' || header[3] != '1' || header[4] != kVersion ||
      header[5] != 0)
    return 0;
  const uint16_t count = detail::le16(header + 6);
  if (count == 0 || count > kMaximumPages ||
      kHeaderBytes + kEntryBytes * static_cast<size_t>(count) > fileBytes)
    return 0;
  return count;
}

inline bool parseDirectory(const uint8_t *bytes, size_t size, size_t fileBytes,
                    Directory &output) {
  output = {};
  const uint16_t count = pageCount(bytes, size, fileBytes);
  const size_t directoryBytes = kHeaderBytes + kEntryBytes * static_cast<size_t>(count);
  if (count == 0 || size < directoryBytes)
    return false;
  Directory parsed;
  parsed.records = detail::le32(bytes + 8);
  parsed.points = detail::le32(bytes + 12);
  parsed.pages.reserve(count);
  uint64_t expectedOffset = directoryBytes;
  uint64_t records = 0;
  for (uint16_t index = 0; index < count; ++index) {
    const uint8_t *entry = bytes + kHeaderBytes + kEntryBytes * index;
    PageEntry page;
    page.offset = detail::le32(entry);
    page.length = detail::le32(entry + 4);
    page.crc32 = detail::le32(entry + 8);
    page.records = detail::le16(entry + 12);
    page.minX = detail::sle16(entry + 16);
    page.minY = detail::sle16(entry + 18);
    page.maxX = detail::sle16(entry + 20);
    page.maxY = detail::sle16(entry + 22);
    if (page.offset != expectedOffset || page.length < 8 ||
        page.length > kMaximumPageBytes ||
        page.length > fileBytes - expectedOffset || detail::le16(entry + 14) != 0 ||
        page.records == 0 || page.records > map_block_format::kMaximumBuildings ||
        page.minX > page.maxX || page.minY > page.maxY)
      return false;
    expectedOffset += page.length;
    records += page.records;
    parsed.pages.push_back(page);
  }
  if (expectedOffset != fileBytes || records != parsed.records)
    return false;
  output = std::move(parsed);
  return true;
}

inline bool validatePage(const uint8_t *section, size_t size, const PageEntry &entry,
                         uint64_t *provenance = nullptr) {
  if (section == nullptr || size != entry.length || size < 8 ||
      crc32(section, size) != entry.crc32)
    return false;
  const uint16_t records = detail::le16(section);
  const uint32_t declaredPoints = detail::le32(section + 4);
  if (records != entry.records || detail::le16(section + 2) != 0 ||
      records > map_block_format::kMaximumBuildings ||
      declaredPoints > map_block_format::kMaximumBuildingPoints)
    return false;
  size_t cursor = 8;
  uint32_t points = 0;
  for (uint16_t index = 0; index < records; ++index) {
    if (size - cursor < 18)
      return false;
    const uint8_t *record = section + cursor;
    const uint8_t flags = record[1];
    const uint16_t height = detail::le16(record + 4);
    const uint16_t minimumHeight = detail::le16(record + 6);
    const int16_t minX = detail::sle16(record + 8);
    const int16_t minY = detail::sle16(record + 10);
    const int16_t maxX = detail::sle16(record + 12);
    const int16_t maxY = detail::sle16(record + 14);
    const uint16_t rings = detail::le16(record + 16);
    if (record[0] != 100 || flags > 2 || record[2] > 4 || record[3] != 0 ||
        minimumHeight >= height || minX > maxX || minY > maxY || rings == 0 ||
        rings > map_block_format::kMaximumBuildingRings || minX < entry.minX ||
        minY < entry.minY || maxX > entry.maxX || maxY > entry.maxY)
      return false;
    if (provenance != nullptr)
      ++provenance[record[2]];
    cursor += 18;
    int16_t boundsMinX = INT16_MAX;
    int16_t boundsMinY = INT16_MAX;
    int16_t boundsMaxX = INT16_MIN;
    int16_t boundsMaxY = INT16_MIN;
    for (uint16_t ring = 0; ring < rings; ++ring) {
      if (size - cursor < 4)
        return false;
      const uint16_t count = detail::le16(section + cursor);
      const uint8_t ringFlags = section[cursor + 2];
      if (count < 3 || section[cursor + 3] != 0 || ringFlags != (ring == 0 ? 0 : 1) ||
          count > declaredPoints - points)
        return false;
      cursor += 4;
      const size_t pointBytes = 4U * count;
      const size_t maskBytes = (count + 7U) / 8U;
      if (size - cursor < pointBytes + maskBytes)
        return false;
      for (uint16_t point = 0; point < count; ++point) {
        const int16_t x = detail::sle16(section + cursor + 4U * point);
        const int16_t y = detail::sle16(section + cursor + 4U * point + 2U);
        boundsMinX = std::min(boundsMinX, x);
        boundsMinY = std::min(boundsMinY, y);
        boundsMaxX = std::max(boundsMaxX, x);
        boundsMaxY = std::max(boundsMaxY, y);
      }
      cursor += pointBytes;
      const uint8_t *mask = section + cursor;
      if ((flags & 2U) != 0) {
        for (size_t byte = 0; byte < maskBytes; ++byte)
          if (mask[byte] != 0)
            return false;
      }
      const uint8_t used = count % 8U;
      if (used != 0 && (mask[maskBytes - 1] & static_cast<uint8_t>(~((1U << used) - 1U))) != 0)
        return false;
      cursor += maskBytes;
      points += count;
    }
    if (boundsMinX != minX || boundsMinY != minY || boundsMaxX != maxX ||
        boundsMaxY != maxY)
      return false;
  }
  return cursor == size && points == declaredPoints;
}

inline bool StreamValidator::startPage() {
  pageSeen_ = 0;
  pageCrc_ = 0xFFFFFFFFU;
  return true;
}

inline bool StreamValidator::feedPageByte(uint8_t byte) {
  const PageEntry &entry = parsed_.pages[page_];
  if (pageSeen_ < sizeof(sectionHeader_))
    sectionHeader_[pageSeen_] = byte;
  pageCrc_ = detail::extendCrc(pageCrc_, &byte, 1);
  ++pageSeen_;
  if (pageSeen_ == sizeof(sectionHeader_)) {
    const uint32_t points = detail::le32(sectionHeader_ + 4);
    if (detail::le16(sectionHeader_) != entry.records || detail::le16(sectionHeader_ + 2) != 0 ||
        points > map_block_format::kMaximumBuildingPoints ||
        pointsSeen_ > UINT32_MAX - points)
      return fail();
    pointsSeen_ += points;
  }
  if (pageSeen_ == entry.length) {
    if ((pageCrc_ ^ 0xFFFFFFFFU) != entry.crc32)
      return fail();
    ++page_;
    startPage();
  }
  return true;
}

inline bool StreamValidator::feed(const uint8_t *data, size_t size) {
  if (failed_)
    return false;
  if (size > kMaximumFileBytes - std::min(seen_, kMaximumFileBytes))
    return fail();
  for (size_t index = 0; index < size; ++index) {
    const uint8_t byte = data[index];
    if (directoryBytes_ == 0 || seen_ < directoryBytes_) {
      directory_.push_back(byte);
      ++seen_;
      if (directoryBytes_ == 0 && directory_.size() == kHeaderBytes) {
        // The total size is unknown while streaming; check it at finish.
        pageCount_ = pageCount(directory_.data(), directory_.size(), kMaximumFileBytes);
        if (pageCount_ == 0)
          return fail();
        directoryBytes_ = kHeaderBytes + kEntryBytes * static_cast<size_t>(pageCount_);
        directory_.reserve(directoryBytes_);
      }
      if (directoryBytes_ != 0 && seen_ == directoryBytes_) {
        // Parse against the largest layout the entries themselves declare.
        uint64_t end = directoryBytes_;
        for (uint16_t page = 0; page < pageCount_; ++page)
          end += detail::le32(directory_.data() + kHeaderBytes + kEntryBytes * page + 4);
        if (end > kMaximumFileBytes ||
            !parseDirectory(directory_.data(), directory_.size(),
                            static_cast<size_t>(end), parsed_))
          return fail();
        declaredFileBytes_ = end;
        MapBuildingVector<uint8_t>().swap(directory_);
        startPage();
      }
      continue;
    }
    if (page_ >= parsed_.pages.size())
      return fail();
    ++seen_;
    if (!feedPageByte(byte))
      return false;
  }
  return true;
}

inline bool StreamValidator::finish() {
  if (failed_ || directoryBytes_ == 0 || seen_ != declaredFileBytes_ ||
      page_ != parsed_.pages.size() || pointsSeen_ != parsed_.points)
    return fail();
  return true;
}

inline double distanceSquaredToBounds(double x, double y, double minX, double minY,
                               double maxX, double maxY) {
  const double dx = x < minX ? minX - x : (x > maxX ? x - maxX : 0.0);
  const double dy = y < minY ? minY - y : (y > maxY ? y - maxY : 0.0);
  return dx * dx + dy * dy;
}

inline MapBuildingVector<size_t> selectResident(
    const MapBuildingVector<ResidencyCandidate> &candidates, size_t budgetBytes) {
  MapBuildingVector<size_t> order(candidates.size());
  std::iota(order.begin(), order.end(), size_t{0});
  std::sort(order.begin(), order.end(), [&](size_t left, size_t right) {
    const auto &a = candidates[left];
    const auto &b = candidates[right];
    if (a.distanceSquared != b.distanceSquared)
      return a.distanceSquared < b.distanceSquared;
    if (a.blockX != b.blockX)
      return a.blockX < b.blockX;
    if (a.blockY != b.blockY)
      return a.blockY < b.blockY;
    return a.page < b.page;
  });
  MapBuildingVector<size_t> chosen;
  size_t used = 0;
  for (size_t index : order) {
    const size_t length = candidates[index].length;
    if (!chosen.empty() && length > budgetBytes - std::min(used, budgetBytes))
      break;
    chosen.push_back(index);
    used += length;
  }
  return chosen;
}

} // namespace map_building_pages
