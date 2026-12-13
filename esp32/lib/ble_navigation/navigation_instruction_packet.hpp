#pragma once

// The text of a turn instruction on 2A6E, after "IconID|Distance|": the action
// and the street the turn leads onto, as two parts with the separator byte
// 0x1F between them ("Turn left" 0x1F "Main Street"). The phone writes both in
// the device's language, each at most 120 bytes of UTF-8. A packet with no
// separator is an action with an empty street and is drawn whole: arrivals and
// unnamed roundabouts use that form, and so does a client from before the
// two parts (docs/ble-protocol.md, "Navigation instruction").

#include "ride_ble_protocol.generated.hpp"

#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstring>

namespace navigation_instruction_packet {

constexpr std::size_t kPartBytes =
    ride_ble_protocol_generated::MAXIMUM_INSTRUCTION_PART_BYTES;
constexpr char kSeparator = ride_ble_protocol_generated::INSTRUCTION_PART_SEPARATOR;

// The longest part that fits `capacity` bytes, ending on a UTF-8 code point
// boundary, so a cut never leaves half a letter for the font.
inline std::size_t wholeCodePoints(const char *text, std::size_t length,
                                   std::size_t capacity) {
  if (length <= capacity) {
    return length;
  }
  std::size_t end = capacity;
  while (end > 0 && (static_cast<unsigned char>(text[end]) & 0xC0) == 0x80) {
    --end;
  }
  return end;
}

// Copies one part into `output` (kPartBytes + 1 bytes). A control byte ends
// it: the parts are single lines and the separator never belongs to a name.
inline void copyPart(const char *text, std::size_t length, char *output) {
  std::size_t end = 0;
  while (end < length && static_cast<unsigned char>(text[end]) >= 0x20) {
    ++end;
  }
  end = wholeCodePoints(text, end, kPartBytes);
  std::memcpy(output, text, end);
  output[end] = '\0';
}

// `action` and `street` each hold kPartBytes + 1 bytes.
inline void split(const char *text, std::size_t length, char *action,
                  char *street) {
  action[0] = '\0';
  street[0] = '\0';
  if (text == nullptr) {
    return;
  }
  const void *found = std::memchr(text, kSeparator, length);
  if (found == nullptr) {
    copyPart(text, length, action);
    return;
  }
  const auto actionLength =
      static_cast<std::size_t>(static_cast<const char *>(found) - text);
  copyPart(text, actionLength, action);
  copyPart(text + actionLength + 1, length - actionLength - 1, street);
}

// The Navigation screen's text: the action, and the street on a line of its
// own below it. Either part alone is drawn alone.
inline void lines(const char *action, const char *street, char *buffer,
                  std::size_t size) {
  if (size == 0) {
    return;
  }
  const char *first = action != nullptr ? action : "";
  const char *second = street != nullptr ? street : "";
  if (first[0] != '\0' && second[0] != '\0') {
    std::snprintf(buffer, size, "%s\n%s", first, second);
  } else {
    std::snprintf(buffer, size, "%s", first[0] != '\0' ? first : second);
  }
}

} // namespace navigation_instruction_packet
