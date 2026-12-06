#include "../../lib/device_debug/panel_video_codec.hpp"

#include <algorithm>
#include <cassert>
#include <cstdint>
#include <random>
#include <vector>

int main() {
  constexpr size_t pixels = 466 * 466;
  const size_t capacity = panel_video::literalWordCount(pixels);
  std::mt19937 generator(281);
  std::vector<uint16_t> source(pixels);
  std::generate(source.begin(), source.end(),
                [&] { return static_cast<uint16_t>(generator()); });
  std::vector<uint16_t> output(capacity);
  assert(panel_video::encode(source.data(), nullptr, pixels, output.data(),
                             96 * 1024) == 0);
  assert(panel_video::encodeLiteral(source.data(), pixels, output.data(),
                                    capacity - 1) == 0);
  assert(panel_video::encodeLiteral(source.data(), pixels, output.data(),
                                    capacity) == capacity);
  size_t pixel = 0;
  for (size_t word = 0; word < output.size();) {
    const uint16_t header = output[word++];
    const size_t length = (header & 0x3fff) + 1;
    assert((header >> 14) == 2);
    assert(word + length <= output.size() && pixel + length <= source.size());
    assert(std::equal(output.begin() + word, output.begin() + word + length,
                      source.begin() + pixel));
    word += length;
    pixel += length;
  }
  assert(pixel == pixels);
  assert(panel_video::encode(source.data(), source.data(), pixels,
                             output.data(), capacity) == capacity - pixels);
}
