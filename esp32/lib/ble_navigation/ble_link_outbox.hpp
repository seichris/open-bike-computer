#pragma once

#include "ble_link_snapshot.hpp"
#include "deferred_notification_dispatch_policy.hpp"
#include <array>
#include <cstring>

// One FIFO per physical slot. The caller serializes the short copy operations.
// A retry retains the already encrypted head, never a plaintext re-encoding.
// The round-robin cursor advances even on a retry, so MTU or congestion on
// one connection cannot prevent progress on the other.
namespace ble_link_outbox {
using ble_link_snapshot::Link;
using ble_link_snapshot::Recipient;

constexpr uint8_t capacity = 8;
static_assert(ble_notification_dispatch_policy::canQueueChunk(capacity));
constexpr size_t payloadBytes = 256;
enum class Kind : uint8_t { Control, Bulk };

template <typename Characteristic, size_t Count>
class Queues {
public:
  struct Frame {
    Characteristic *characteristic = nullptr;
    Recipient recipient{};
    uint8_t slot = 0;
    uint32_t ticket = 0;
    uint16_t subscription = 0;
    uint16_t length = 0;
    uint8_t payload[payloadBytes]{};
  };

  struct Counters {
    uint32_t retries = 0;
    uint32_t drops = 0;
  };

  bool enqueue(const Link &link, Characteristic *characteristic, uint16_t mask,
               const uint8_t *data, size_t size, Kind kind, bool receipt = false) {
    if (!link.connected || link.slot >= Count || (!receipt && link.closing) ||
        !characteristic || !data || !mask || size == 0 || size > payloadBytes)
      return false;
    auto &q = queues_[link.slot];
    // Revocation clears the session before the host drain runs. The sealed
    // receipt belongs to this physical connection until sent or disconnected.
    if (q.link == link && q.depth && q.frames[q.head].recipient.finalReceipt)
      return false;
    if (q.link != link || q.session != link.session || receipt) {
      q.stats.drops += q.depth;
      q.head = q.depth = 0;
      q.link = link;
      q.session = link.session;
    }
    if (q.depth >= limit(kind)) {
      if (kind == Kind::Control) ++q.stats.drops;
      return false;
    }
    auto &item = q.frames[(q.head + q.depth) % capacity];
    item.characteristic = characteristic;
    item.recipient = link.recipient();
    item.recipient.finalReceipt = receipt;
    item.subscription = mask;
    item.slot = link.slot;
    item.ticket = ++ticket_;
    item.length = static_cast<uint16_t>(size);
    std::memcpy(item.payload, data, size);
    ++q.depth;
    return true;
  }

  static constexpr uint8_t limit(Kind kind) {
    return kind == Kind::Bulk
               ? capacity -
                     static_cast<uint8_t>(
                         ble_notification_dispatch_policy::kControlReplyReserve)
               : capacity;
  }
  uint8_t available(const Link &link, Kind kind) const {
    if (!link.connected || link.slot >= Count || link.closing) return 0;
    const auto &q = queues_[link.slot];
    if (q.link == link && q.depth && q.frames[q.head].recipient.finalReceipt)
      return 0;
    if (q.link != link || q.session != link.session) return limit(kind);
    return q.depth < limit(kind) ? limit(kind) - q.depth : 0;
  }
  // Called after the host drain has stopped. Keep ticket and counter
  // history, and avoid constructing an entire second set of queues on-stack.
  void discardPending() {
    for (auto &queue : queues_) {
      queue.stats.drops += queue.depth;
      queue.depth = queue.head = 0;
    }
  }
  // Retire queued frames for one disconnected link without disturbing the
  // other link or rewinding monotonic frame tickets.
  void retire(ble_link_snapshot::Key link) {
    if (!link.valid()) return;
    for (auto &queue : queues_) {
      if (queue.link != link) continue;
      queue.stats.drops += queue.depth;
      queue.depth = queue.head = 0;
      queue.link = {};
      queue.session = 0;
    }
  }

  uint8_t depth() const {
    uint8_t result = 0;
    for (const auto &q : queues_) result += q.depth;
    return result;
  }
  Counters counters(size_t slot) const {
    return slot < Count ? queues_[slot].stats : Counters{};
  }
  bool next(Frame &out) {
    for (size_t i = 0; i < Count; ++i) {
      const auto &q = queues_[cursor_];
      cursor_ = (cursor_ + 1) % Count;
      if (!q.depth) continue;
      out = q.frames[q.head];
      return true;
    }
    return false;
  }
  void complete(const Frame &out, bool consume, bool dropped) {
    if (out.slot >= Count) return;
    auto &q = queues_[out.slot];
    if (!q.depth || q.frames[q.head].ticket != out.ticket) return;
    if (!consume) {
      ++q.stats.retries;
      return;
    }
    if (dropped) ++q.stats.drops;
    q.head = (q.head + 1) % capacity;
    --q.depth;
  }

private:
  struct Queue {
    std::array<Frame, capacity> frames{};
    ble_link_snapshot::Key link{};
    uint64_t session = 0;
    Counters stats{};
    uint8_t head = 0;
    uint8_t depth = 0;
  };
  std::array<Queue, Count> queues_{};
  uint32_t ticket_ = 0;
  uint8_t cursor_ = 0;
};
} // namespace ble_link_outbox
