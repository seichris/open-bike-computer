// FMD1 building pages: directory, page and streamed install validation,
// renderer residency and record keys. Built with and without development
// map trust; only development trust admits the sidecar at install.

#include "../../lib/maps/src/mapBuildingBlock.hpp"
#include "../../lib/maps/src/mapBuildingPages.hpp"
#include "../../lib/maps/src/mapRendererFileValidator.hpp"

#include <cassert>
#include <cstdint>
#include <cstring>
#include <iostream>
#include <vector>

namespace pages = map_building_pages;

namespace {

void put16(std::vector<uint8_t> &out, uint16_t value) {
  out.push_back(static_cast<uint8_t>(value));
  out.push_back(static_cast<uint8_t>(value >> 8U));
}

void put32(std::vector<uint8_t> &out, uint32_t value) {
  for (uint8_t shift = 0; shift < 32; shift += 8)
    out.push_back(static_cast<uint8_t>(value >> shift));
}

void set16(std::vector<uint8_t> &out, size_t offset, uint16_t value) {
  out[offset] = static_cast<uint8_t>(value);
  out[offset + 1] = static_cast<uint8_t>(value >> 8U);
}

void set32(std::vector<uint8_t> &out, size_t offset, uint32_t value) {
  for (uint8_t shift = 0; shift < 32; shift += 8)
    out[offset++] = static_cast<uint8_t>(value >> shift);
}

uint32_t get32(const std::vector<uint8_t> &data, size_t offset) {
  return static_cast<uint32_t>(data[offset]) |
         (static_cast<uint32_t>(data[offset + 1]) << 8U) |
         (static_cast<uint32_t>(data[offset + 2]) << 16U) |
         (static_cast<uint32_t>(data[offset + 3]) << 24U);
}

struct Bounds {
  int16_t minX = INT16_MAX, minY = INT16_MAX, maxX = INT16_MIN, maxY = INT16_MIN;
  void add(int16_t x0, int16_t y0, int16_t x1, int16_t y1) {
    minX = std::min(minX, x0);
    minY = std::min(minY, y0);
    maxX = std::max(maxX, x1);
    maxY = std::max(maxY, y1);
  }
};

// One square building of `points` vertices starting at (x, y).
void appendBuilding(std::vector<uint8_t> &section, int16_t x, int16_t y,
                    uint16_t points, uint8_t provenance, Bounds &bounds) {
  const int16_t size = 8;
  section.push_back(100);
  section.push_back(0);
  section.push_back(provenance);
  section.push_back(0);
  put16(section, 120);
  put16(section, 0);
  put16(section, static_cast<uint16_t>(x));
  put16(section, static_cast<uint16_t>(y));
  put16(section, static_cast<uint16_t>(x + size));
  put16(section, static_cast<uint16_t>(y + size));
  put16(section, 1);
  put16(section, points);
  section.push_back(0);
  section.push_back(0);
  for (uint16_t index = 0; index < points; ++index) {
    // Corners first, then points along the bottom edge.
    int16_t px = x, py = y;
    switch (index) {
    case 0: break;
    case 1: px = static_cast<int16_t>(x + size); break;
    case 2: px = static_cast<int16_t>(x + size); py = static_cast<int16_t>(y + size); break;
    case 3: py = static_cast<int16_t>(y + size); break;
    default: px = static_cast<int16_t>(x + (index % size)); break;
    }
    put16(section, static_cast<uint16_t>(px));
    put16(section, static_cast<uint16_t>(py));
  }
  section.insert(section.end(), (points + 7U) / 8U, 0);
  bounds.add(x, y, static_cast<int16_t>(x + size), static_cast<int16_t>(y + size));
}

struct Page {
  std::vector<uint8_t> section;
  Bounds bounds;
  uint16_t records = 0;
  uint32_t points = 0;
};

Page makePage(uint16_t records, int16_t originX, int16_t originY,
              uint16_t pointsPerRecord = 4) {
  Page page;
  page.section.resize(8);
  for (uint16_t index = 0; index < records; ++index) {
    const int16_t x = static_cast<int16_t>(originX + (index % 128) * 10);
    const int16_t y = static_cast<int16_t>(originY + (index / 128) * 10);
    appendBuilding(page.section, x, y, pointsPerRecord,
                   static_cast<uint8_t>(index % 5), page.bounds);
  }
  page.records = records;
  page.points = static_cast<uint32_t>(records) * pointsPerRecord;
  set16(page.section, 0, records);
  set16(page.section, 2, 0);
  set32(page.section, 4, page.points);
  return page;
}

std::vector<uint8_t> encode(const std::vector<Page> &input) {
  std::vector<uint8_t> out = {'F', 'M', 'D', '1', pages::kVersion, 0};
  uint32_t records = 0, points = 0;
  for (const Page &page : input) {
    records += page.records;
    points += page.points;
  }
  put16(out, static_cast<uint16_t>(input.size()));
  put32(out, records);
  put32(out, points);
  uint32_t offset = static_cast<uint32_t>(pages::kHeaderBytes + pages::kEntryBytes * input.size());
  for (const Page &page : input) {
    put32(out, offset);
    put32(out, static_cast<uint32_t>(page.section.size()));
    put32(out, pages::crc32(page.section.data(), page.section.size()));
    put16(out, page.records);
    put16(out, 0);
    put16(out, static_cast<uint16_t>(page.bounds.minX));
    put16(out, static_cast<uint16_t>(page.bounds.minY));
    put16(out, static_cast<uint16_t>(page.bounds.maxX));
    put16(out, static_cast<uint16_t>(page.bounds.maxY));
    offset += static_cast<uint32_t>(page.section.size());
  }
  for (const Page &page : input)
    out.insert(out.end(), page.section.begin(), page.section.end());
  return out;
}

bool fullyValid(const std::vector<uint8_t> &file) {
  pages::Directory directory;
  if (!pages::parseDirectory(file.data(), file.size(), file.size(), directory))
    return false;
  // Mirrors activation: every page, then the header's point total.
  uint64_t points = 0;
  for (const auto &entry : directory.pages) {
    if (!pages::validatePage(file.data() + entry.offset, entry.length, entry))
      return false;
    points += get32(file, entry.offset + 4);
  }
  return points == directory.points;
}

bool streamValid(const std::vector<uint8_t> &file, size_t chunk) {
  pages::StreamValidator validator;
  for (size_t offset = 0; offset < file.size(); offset += chunk) {
    if (!validator.feed(file.data() + offset, std::min(chunk, file.size() - offset)))
      return false;
  }
  return validator.finish();
}

void refreshCrc(std::vector<uint8_t> &file, size_t pageIndex) {
  const size_t entry = pages::kHeaderBytes + pages::kEntryBytes * pageIndex;
  const uint32_t offset = get32(file, entry);
  const uint32_t length = get32(file, entry + 4);
  set32(file, entry + 8, pages::crc32(file.data() + offset, length));
}

void testValidFilesAcrossChunking() {
  // Three pages including one at the standard per-block record limit: the
  // file holds more records than the legacy dense block limit allows.
  const std::vector<Page> input = {
      makePage(map_block_format::kMaximumBuildings, -20000, -20000),
      makePage(9000, 0, 0),
      makePage(5, 20000, 20000),
  };
  const auto file = encode(input);
  assert(12288U + 9000U + 5U > map_block_format::kMaximumDenseFmb4Buildings);
  assert(fullyValid(file));
  for (size_t chunk : {size_t(1), size_t(7), size_t(4096), file.size()})
    assert(streamValid(file, chunk));
  pages::Directory directory;
  assert(pages::parseDirectory(file.data(), file.size(), file.size(), directory));
  assert(directory.pages.size() == 3 && directory.records == 21293U);

  uint64_t provenance[5] = {};
  for (const auto &entry : directory.pages)
    assert(pages::validatePage(file.data() + entry.offset, entry.length, entry,
                               provenance));
  assert(provenance[0] + provenance[1] + provenance[2] + provenance[3] +
             provenance[4] == directory.records);

  // The renderer indexes each validated page with the shared record view.
  for (size_t index = 0; index < directory.pages.size(); ++index) {
    const auto &entry = directory.pages[index];
    map_building_block::PackedBlock block;
    assert(block.indexSection(file.data() + entry.offset, entry.length, nullptr));
    assert(block.size() == entry.records);
    const auto first = block[0];
    assert(first.minX >= entry.minX && first.maxY <= entry.maxY);
  }
}

void testManyPagesBeyondEveryBlockLimit() {
  // 1,024 pages hold 1,024 * 40 records, twice the dense limit, with no
  // page above the standard limit.
  std::vector<Page> input;
  for (uint16_t index = 0; index < pages::kMaximumPages; ++index)
    input.push_back(makePage(40, static_cast<int16_t>(-30000 + (index % 32) * 1800),
                             static_cast<int16_t>(-30000 + (index / 32) * 1800)));
  const auto file = encode(input);
  assert(fullyValid(file));
  assert(streamValid(file, 4096));
  input.push_back(makePage(1, 0, 0));
  assert(!fullyValid(encode(input)));
  assert(!streamValid(encode(input), 4096));
}

void testPointLimitPerPage() {
  // 2 records of 65,535 points stay inside the standard point limit; a
  // third pushes the page past it.
  const auto within = encode({makePage(2, 0, 0, 65535)});
  assert(fullyValid(within));
  assert(streamValid(within, 65536));
  const auto beyond = encode({makePage(3, 0, 0, 65535)});
  assert(!fullyValid(beyond));
  assert(!streamValid(beyond, 65536));
}

void testCorruptionIsRejected() {
  const auto valid = encode({makePage(3, 0, 0), makePage(2, 100, 100)});
  assert(fullyValid(valid));
  const size_t entry1 = pages::kHeaderBytes + pages::kEntryBytes;
  const uint32_t page0 = get32(valid, pages::kHeaderBytes);
  struct Case {
    const char *name;
    std::vector<uint8_t> bytes;
  };
  std::vector<Case> cases;
  auto mutate = [&](const char *name, auto change) {
    auto bytes = valid;
    change(bytes);
    cases.push_back({name, bytes});
  };
  mutate("magic", [](auto &b) { b[3] = '2'; });
  mutate("version", [](auto &b) { b[4] = 2; });
  mutate("header reserved", [](auto &b) { b[5] = 1; });
  mutate("no pages", [](auto &b) { set16(b, 6, 0); });
  mutate("too many pages", [](auto &b) { set16(b, 6, 1025); });
  mutate("record total", [](auto &b) { set32(b, 8, 6); });
  mutate("point total", [](auto &b) { set32(b, 12, 21); });
  mutate("offset gap", [&](auto &b) { set32(b, entry1, get32(b, entry1) + 1); });
  mutate("entry records", [&](auto &b) { set16(b, entry1 + 12, 3); });
  mutate("entry reserved", [&](auto &b) { set16(b, entry1 + 14, 1); });
  mutate("inverted bounds", [&](auto &b) { set16(b, entry1 + 16, 500); });
  mutate("record outside page bounds", [&](auto &b) {
    set16(b, entry1 + 20, static_cast<uint16_t>(static_cast<int16_t>(b[entry1 + 20]) - 1));
  });
  mutate("payload crc", [&](auto &b) { b[page0 + 12] ^= 1; });
  mutate("record bounds differ from rings", [&](auto &b) {
    b[page0 + 8 + 8] ^= 1;  // minX of the first record
    refreshCrc(b, 0);
  });
  mutate("trailing byte", [](auto &b) { b.push_back(0); });
  mutate("truncated", [](auto &b) { b.pop_back(); });
  for (const Case &test : cases) {
    const bool full = fullyValid(test.bytes);
    const bool streamed = streamValid(test.bytes, 5);
    if (full) {
      std::cerr << "accepted corrupt pages: " << test.name << "\n";
      assert(false);
    }
    // The install validator checks framing and CRC; record-level faults
    // that keep a correct CRC are caught by the renderer before indexing.
    if (std::strcmp(test.name, "record bounds differ from rings") != 0 &&
        std::strcmp(test.name, "record outside page bounds") != 0 && streamed) {
      std::cerr << "streamed corrupt pages: " << test.name << "\n";
      assert(false);
    }
  }
  // A page above the standard record limit is refused by the directory.
  assert(!fullyValid(encode({makePage(map_block_format::kMaximumBuildings + 1, -20000, -20000)})));
  // Files above the cap are refused before reading the directory.
  assert(pages::pageCount(valid.data(), valid.size(), pages::kMaximumFileBytes + 1) == 0);
}

void testResidencyIsBoundedAndNearestFirst() {
  // 1,024 pages of 64 KiB: only the nearest prefix that fits 1 MiB stays.
  std::vector<pages::ResidencyCandidate> candidates;
  for (uint16_t index = 0; index < pages::kMaximumPages; ++index)
    candidates.push_back({static_cast<double>((index * 37) % 1024), 0, 0, index, 64U * 1024U});
  const auto chosen = pages::selectResident(candidates, pages::kResidentBudgetBytes);
  assert(chosen.size() == 16);
  size_t bytes = 0;
  for (size_t position = 0; position < chosen.size(); ++position) {
    bytes += candidates[chosen[position]].length;
    assert(candidates[chosen[position]].distanceSquared == static_cast<double>(position));
  }
  assert(bytes <= pages::kResidentBudgetBytes);

  // The nearest page is always taken even when it alone exceeds the budget;
  // nothing farther is added after it.
  const auto large = pages::selectResident(
      {{4.0, 0, 0, 1, 64}, {1.0, 0, 0, 0, static_cast<uint32_t>(pages::kMaximumPageBytes)}},
      pages::kResidentBudgetBytes);
  assert(large.size() == 1 && large[0] == 1);

  // Ties resolve by block then page, independent of input order.
  const std::vector<pages::ResidencyCandidate> tie = {
      {0.0, 4096, 0, 2, 10}, {0.0, 0, 0, 3, 10}, {0.0, 0, 0, 1, 10}};
  const auto ordered = pages::selectResident(tie, 25);
  assert(ordered.size() == 2 && ordered[0] == 2 && ordered[1] == 1);

  assert(pages::distanceSquaredToBounds(5, 5, 0, 0, 10, 10) == 0.0);
  assert(pages::distanceSquaredToBounds(13, 14, 0, 0, 10, 10) == 25.0);
}

void testPagesLeaveDrawingHeadroom() {
  constexpr size_t kPage = 64U * 1024U;
  constexpr size_t kNeeded = pages::kWorkingHeadroomBytes + kPage;
  assert(pages::pageFitsMemory(kNeeded, kPage, kPage));
  assert(!pages::pageFitsMemory(kNeeded - 1U, kPage, kPage));
  // Free memory in smaller pieces cannot hold the page.
  assert(!pages::pageFitsMemory(8U * kNeeded, kPage - 1U, kPage));
  // No underflow when even the headroom is gone.
  assert(!pages::pageFitsMemory(0, 0, 0));
  assert(pages::pageFitsMemory(pages::kWorkingHeadroomBytes, 0, 0));
}

void testRecordKeys() {
  // Unpaged blocks keep their plain record index, so their draw order and
  // pixels are unchanged.
  for (uint32_t record : {0U, 1U, map_block_format::kMaximumDenseFmb4Buildings - 1U})
    assert(pages::sourceKey(0, record) == record);
  const uint32_t key = pages::sourceKey(pages::kMaximumPages, map_block_format::kMaximumBuildings - 1U);
  assert(pages::sourceOf(key) == pages::kMaximumPages);
  assert(pages::recordOf(key) == map_block_format::kMaximumBuildings - 1U);
}

void testInstallValidatorFollowsTheRuntimeGate() {
  const auto file = encode({makePage(3, 0, 0)});
  map_renderer_format::StreamValidator validator("VECTMAP/map/+000+000/1_2.fmd");
  const bool accepted = validator.feed(file.data(), file.size()) && validator.finish();
  assert(accepted == static_cast<bool>(MAP_BUILDING_PAGES_RUNTIME_ENABLED));
  assert(validator.failed() == !MAP_BUILDING_PAGES_RUNTIME_ENABLED);
}

} // namespace

int main() {
  testValidFilesAcrossChunking();
  testManyPagesBeyondEveryBlockLimit();
  testPointLimitPerPage();
  testCorruptionIsRejected();
  testResidencyIsBoundedAndNearestFirst();
  testPagesLeaveDrawingHeadroom();
  testRecordKeys();
  testInstallValidatorFollowsTheRuntimeGate();
  std::cout << "map building pages tests passed (runtime="
            << MAP_BUILDING_PAGES_RUNTIME_ENABLED << ")\n";
  return 0;
}
