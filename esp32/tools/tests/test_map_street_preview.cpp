#include "../../lib/maps/src/mapStreetPreview.hpp"

#include <cassert>
#include <cstring>
#include <vector>

namespace {

struct Reader {
  const std::vector<uint8_t> &data;
  size_t size;
  size_t cursor = 0;

  bool read(uint8_t *output, size_t length) {
    if (!skip(length))
      return false;
    std::memcpy(output, data.data() + cursor - length, length);
    return true;
  }

  bool skip(size_t length) {
    if (length > size - cursor)
      return false;
    cursor += length;
    return true;
  }
};

} // namespace

int main() {
  const std::vector<uint8_t> contents{
      'F', 'M', 'B', 4, 0, 0, 1, 0, // Header, zero polygons, one street.
      255, 255, 4, 3, 10,          // Color, width, zoom, type.
      10, 0, 5, 0, 20, 0, 6, 0, 2, 0, // Bbox and two points.
      10, 0, 5, 0, 20, 0, 6, 0,       // Points.
      99, 99, 99,                    // Extension bytes are outside the preview.
  };
  unsigned drawn = 0;
  const auto select = [](const map_street_preview::Line &line) {
    assert(line.type == 10 && line.width == 4 && line.maxZoom == 3);
    assert(line.minX == 10 && line.maxX == 20);
    return true;
  };
  const auto draw = [&](map_street_preview::Point a, map_street_preview::Point b, bool firstSegment) {
    assert(firstSegment);
    assert(a.x == 10 && a.y == 5 && b.x == 20 && b.y == 6);
    ++drawn;
  };
  Reader reader{contents, contents.size()};
  assert(map_street_preview::visitGeometry(reader, select, draw, [] { return false; }));
  assert(drawn == 1 && reader.cursor == contents.size() - 3);
  for (size_t size = 0; size < reader.cursor; ++size) {
    Reader truncated{contents, size};
    assert(!map_street_preview::visitGeometry(truncated, select, draw, [] { return false; }));
  }
  Reader cancelled{contents, contents.size()};
  assert(!map_street_preview::visitGeometry(cancelled, select, draw, [] { return true; }));
  assert(drawn == 1);
}
