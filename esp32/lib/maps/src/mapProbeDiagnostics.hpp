#pragma once

#include <cstdint>

namespace map_probe_diagnostics {

enum class Code : uint8_t {
  NotRun = 0,
  Ok,
  WorkerStopFailed,
  RootUnavailable,
  BlockNotFound,
  BlockInvalid,
  FontOpenFailed,
  FontProfileMismatch,
  FontReferencesInvalid,
  RootSwitchFailed,
  WorkerRestartFailed,
  ResourceRejected,
  Cancelled,
  BlockOpenFailed,
};

constexpr const char *name(Code code) {
  switch (code) {
  case Code::NotRun:
    return "not_run";
  case Code::Ok:
    return "ok";
  case Code::WorkerStopFailed:
    return "worker_stop_failed";
  case Code::RootUnavailable:
    return "root_unavailable";
  case Code::BlockNotFound:
    return "block_not_found";
  case Code::BlockOpenFailed:
    return "block_open_failed";
  case Code::BlockInvalid:
    return "block_invalid";
  case Code::FontOpenFailed:
    return "font_open_failed";
  case Code::FontProfileMismatch:
    return "font_profile_mismatch";
  case Code::FontReferencesInvalid:
    return "font_references_invalid";
  case Code::RootSwitchFailed:
    return "root_switch_failed";
  case Code::ResourceRejected:
    return "resource_rejected";
  case Code::Cancelled:
    return "cancelled";
  case Code::WorkerRestartFailed:
    return "worker_restart_failed";
  }
  return "unknown";
}

struct Result {
  Code code = Code::NotRun;
  uint32_t elapsedMs = 0;
  uint32_t visitedEntries = 0;
  uint8_t formatVersion = 0;
  // Storage-owner time attribution for one activation. elapsedMs also covers
  // render-worker handoff when the activation started on the UI task.
  uint32_t blockLookupMs = 0;
  uint32_t blockLoadMs = 0;
  uint32_t fontValidationMs = 0;
  uint32_t rootSwitchMs = 0;
  // The root switch adopted the probe's validated label font instead of
  // validating the same file a second time.
  bool fontValidationReused = false;

  constexpr bool loaded() const { return code == Code::Ok; }
};

constexpr unsigned kBootProbeMaxRetries = 1U;

constexpr bool isTransientBootProbeCode(Code code) {
  return code == Code::ResourceRejected || code == Code::Cancelled;
}

// Genuine shutdown stops probing immediately. Otherwise ResourceRejected and
// Cancelled get a bounded fresh retry after the prior attempt releases all
// probe allocations.
constexpr bool shouldRetryBootProbe(Code code, bool shutdownPending) {
  return !shutdownPending && isTransientBootProbeCode(code);
}

// Defer only on genuine shutdown or for an already committed map so transient
// pressure never rolls back or marks a valid map corrupt. A pending activation
// whose bounded retries are exhausted falls through to the existing rollback
// and acknowledgement path instead of hanging across reboots.
constexpr bool shouldDeferBootProbe(Code code, bool pendingActivation,
                                    bool shutdownPending) {
  if (!isTransientBootProbeCode(code))
    return false;
  return shutdownPending || !pendingActivation;
}

} // namespace map_probe_diagnostics
