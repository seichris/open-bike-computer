#pragma once

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>

namespace map_building_format {
constexpr uint32_t kMaximumRings = 32;

struct Bounds {
  int16_t minX = INT16_MAX, minY = INT16_MAX;
  int16_t maxX = INT16_MIN, maxY = INT16_MIN;

  void include(const Bounds &other) {
    minX = std::min(minX, other.minX);
    minY = std::min(minY, other.minY);
    maxX = std::max(maxX, other.maxX);
    maxY = std::max(maxY, other.maxY);
  }
  bool contains(const Bounds &other) const {
    return other.minX >= minX && other.minY >= minY && other.maxX <= maxX &&
           other.maxY <= maxY;
  }
  bool operator==(const Bounds &other) const {
    return minX == other.minX && minY == other.minY && maxX == other.maxX &&
           maxY == other.maxY;
  }
};

// Checks one building section (FMB block section 4, or one FMD1 page) in the
// chunks it is read in. It keeps one record header and never the section, so
// its memory does not depend on how many buildings the section holds.
class Validator {
public:
  Validator() = default;
  Validator(uint32_t maximumRecords, uint32_t maximumPoints)
      : maximumRecords_(maximumRecords), maximumPoints_(maximumPoints) {}

  bool feed(const uint8_t *data, size_t size) {
    while (size != 0 && !failed_) {
      if (state_ == State::Complete) {
        failed_ = true;
      } else if (state_ == State::WallMask) {
        const size_t count = std::min<size_t>(size, remaining_);
        failed_ = !wallMask(data, count);
        data += count;
        size -= count;
      } else if (state_ == State::Points && headBytes_ == 0 && size >= 4) {
        const size_t count = std::min<size_t>(size / 4U, remaining_);
        for (size_t index = 0; index < count; ++index)
          point(data + index * 4U);
        data += count * 4U;
        size -= count * 4U;
      } else {
        const size_t wanted = state_ == State::Header   ? 8
                              : state_ == State::Record ? 18
                                                        : 4;
        const size_t count = std::min(size, wanted - headBytes_);
        std::memcpy(head_ + headBytes_, data, count);
        headBytes_ += count;
        data += count;
        size -= count;
        if (headBytes_ != wanted)
          break;
        headBytes_ = 0;
        if (state_ == State::Header)
          failed_ = !header();
        else if (state_ == State::Record)
          failed_ = !record();
        else if (state_ == State::Ring)
          failed_ = !ring();
        else
          point(head_);
      }
    }
    return !failed_;
  }
  bool finish() const {
    return !failed_ && state_ == State::Complete && points_ == declaredPoints_;
  }

  // Totals of the section; complete once finish() accepted it.
  uint32_t records() const { return records_; }
  uint32_t points() const { return points_; }
  const std::array<uint32_t, 5> &provenance() const { return provenance_; }
  const Bounds &bounds() const { return bounds_; }

private:
  enum class State : uint8_t { Header, Record, Ring, Points, WallMask, Complete };

  uint16_t u16(size_t offset) const {
    return static_cast<uint16_t>(head_[offset] | (head_[offset + 1] << 8U));
  }
  int16_t s16(size_t offset) const { return static_cast<int16_t>(u16(offset)); }

  bool header() {
    records_ = recordsRemaining_ = u16(0);
    declaredPoints_ = u16(4) | (static_cast<uint32_t>(u16(6)) << 16U);
    state_ = records_ == 0 ? State::Complete : State::Record;
    return u16(2) == 0 && records_ <= maximumRecords_ &&
           declaredPoints_ <= maximumPoints_;
  }
  bool record() {
    declared_.minX = s16(8);
    declared_.minY = s16(10);
    declared_.maxX = s16(12);
    declared_.maxY = s16(14);
    actual_ = {};
    rings_ = u16(16);
    ring_ = 0;
    wallsHidden_ = (head_[1] & 2U) != 0;
    if (head_[0] != 100 || head_[1] > 2 || head_[2] >= provenance_.size() ||
        head_[3] != 0 || u16(6) >= u16(4) || declared_.minX > declared_.maxX ||
        declared_.minY > declared_.maxY || rings_ == 0 || rings_ > kMaximumRings)
      return false;
    ++provenance_[head_[2]];
    state_ = State::Ring;
    return true;
  }
  bool ring() {
    ringPoints_ = remaining_ = u16(0);
    if (ringPoints_ < 3 || ringPoints_ > declaredPoints_ - points_ ||
        head_[2] != (ring_ == 0 ? 0 : 1) || head_[3] != 0)
      return false;
    points_ += ringPoints_;
    state_ = State::Points;
    return true;
  }
  void point(const uint8_t *bytes) {
    const auto x = static_cast<int16_t>(bytes[0] | (bytes[1] << 8U));
    const auto y = static_cast<int16_t>(bytes[2] | (bytes[3] << 8U));
    actual_.include({x, y, x, y});
    if (--remaining_ == 0) {
      remaining_ = static_cast<uint16_t>((ringPoints_ + 7U) / 8U);
      state_ = State::WallMask;
    }
  }
  bool wallMask(const uint8_t *mask, size_t count) {
    if (wallsHidden_ &&
        std::any_of(mask, mask + count, [](uint8_t byte) { return byte != 0; }))
      return false;
    remaining_ -= static_cast<uint16_t>(count);
    if (remaining_ != 0)
      return true;
    // Bits past the last wall must be clear.
    const unsigned used = ringPoints_ % 8U;
    if (used != 0 && (mask[count - 1] >> used) != 0)
      return false;
    if (++ring_ != rings_) {
      state_ = State::Ring;
      return true;
    }
    bounds_.include(declared_);
    state_ = --recordsRemaining_ == 0 ? State::Complete : State::Record;
    return actual_ == declared_;
  }

  uint32_t maximumRecords_ = 0;
  uint32_t maximumPoints_ = 0;
  uint32_t declaredPoints_ = 0;
  uint32_t points_ = 0;
  uint32_t records_ = 0;
  uint32_t recordsRemaining_ = 0;
  std::array<uint32_t, 5> provenance_{};
  Bounds bounds_;
  Bounds declared_;
  Bounds actual_;
  size_t headBytes_ = 0;
  uint16_t rings_ = 0;
  uint16_t ring_ = 0;
  uint16_t ringPoints_ = 0;
  uint16_t remaining_ = 0;
  uint8_t head_[18] = {};
  bool wallsHidden_ = false;
  bool failed_ = false;
  State state_ = State::Header;
};
} // namespace map_building_format
