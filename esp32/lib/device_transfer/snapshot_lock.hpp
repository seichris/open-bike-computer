#pragma once

namespace device_transfer {
// A snapshot can allocate while a server mutex is held. Always release it
// on exceptions, and release before taking a different lock on success.
template <typename Unlock>
class SnapshotLock {
public:
  explicit SnapshotLock(Unlock unlock) : unlock_(unlock) {}
  SnapshotLock(const SnapshotLock &) = delete;
  SnapshotLock &operator=(const SnapshotLock &) = delete;
  ~SnapshotLock() { release(); }
  void release() {
    if (!held_) return;
    held_ = false;
    unlock_();
  }
private:
  Unlock unlock_;
  bool held_ = true;
};
} // namespace device_transfer
