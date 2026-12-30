#pragma once

#include "ble_link_snapshot.hpp"
#include <array>
#include <atomic>
#include <cstdint>

namespace map_status_work {

enum class Kind : uint8_t { None, Status, Entry };
enum class Result : uint8_t { Pending, Paused, Ready, NoCard, Busy, Unwritable, Failed };
using Revision = std::array<uint64_t, 4>; // selection, library, capability, activation

// One UI producer and one storage worker. A cancellation invalidates the
// consumer, never the worker's slot. The result (including the active-map
// snapshot) remains exclusively owned by the worker until it publishes done.
class Mailbox {
public:
  using Recipient = ble_link_snapshot::Recipient;
  void request(Kind kind, Recipient owner, uint32_t now) {
    if (!owner.session) return;
    if (owner == owner_ && (kind == wanted_ || entering())) return;
    cancel();
    owner_ = owner;
    wanted_ = kind;
    since_ = now;
  }

  void cancel() {
    wanted_ = Kind::None;
    obsolete_ = true;
    resuming_ = false;
  }

  bool entering() const { return wanted_ == Kind::Entry; }
  bool pending() const { return wanted_ != Kind::None || running_; }
  bool resuming() const { return resuming_; }
  Recipient owner() const { return owner_; }

  // The UI retries a busy storage slot at normal BLE housekeeping cadence.
  // Never wait on the worker or reuse live storage on timeout.
  template <class Submit>
  Result poll(uint32_t now, Revision revision, bool card, Submit submit) {
    if (running_) {
      if (!done_.load(std::memory_order_acquire)) return Result::Pending;
      running_ = false;
      resuming_ = false;
      if (!obsolete_ && (job_ == Kind::Entry || revision_ == revision)) {
        if (!card) return Result::NoCard;
        if (result_ != Result::Paused) return result_;
        // A completed slice made progress. Only time waiting to acquire
        // the next slot counts against queue admission.
        resuming_ = true;
        since_ = now;
      }
    }
    if (wanted_ == Kind::None) return Result::Pending;
    if (!card) return Result::NoCard;
    if (revision_ != revision) resuming_ = false;
    job_ = wanted_;
    revision_ = revision;
    obsolete_ = false;
    done_.store(false, std::memory_order_relaxed);
    running_ = submit();
    if (!running_ && now - since_ >= 3000U) return Result::Busy;
    return Result::Pending;
  }

  // Worker only. The scheduler publishes job_ before calling the worker.
  Kind job() const { return job_; }
  void finish(Result result) {
    result_ = result;
    done_.store(true, std::memory_order_release);
  }

private:
  Recipient owner_{};
  std::atomic<Kind> wanted_{Kind::None}; // Also read by owner admission.
  uint32_t since_ = 0;
  bool running_ = false, obsolete_ = false, resuming_ = false;
  Revision revision_{};
  Kind job_ = Kind::None;
  Result result_ = Result::Pending;
  std::atomic<bool> done_{false};
};
} // namespace map_status_work
