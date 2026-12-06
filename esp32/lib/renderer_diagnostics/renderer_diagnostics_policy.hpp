#pragma once

#include "renderer_delivery_timing.hpp"

#include "../renderer_tuning/renderer_tuning.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <limits>

namespace renderer_diagnostics {

constexpr uint8_t kSchemaVersion = 1;
constexpr size_t kIdentityTextBytes = 49;
constexpr size_t kSha256TextBytes = 65;

template <size_t Capacity> struct BoundedText {
  static_assert(Capacity > 1, "bounded text needs space for a terminator");
  std::array<char, Capacity> bytes{};

  bool assign(const char *value) {
    if (value == nullptr)
      return false;
    const size_t length = std::strlen(value);
    if (length >= Capacity)
      return false;
    bytes.fill(0);
    std::memcpy(bytes.data(), value, length);
    return true;
  }

  const char *c_str() const { return bytes.data(); }
  bool empty() const { return bytes[0] == '\0'; }

  bool operator==(const BoundedText &other) const {
    return bytes == other.bytes;
  }
};

struct BuildIdentity {
  BoundedText<17> deviceId;
  BoundedText<kIdentityTextBytes> firmwareCommit;
  BoundedText<kIdentityTextBytes> board;
  BoundedText<kIdentityTextBytes> buildProfile;
  uint32_t bootId = 0;
  uint32_t resetReason = 0;
};

struct RunIdentity {
  BoundedText<kIdentityTextBytes> runId;
  BoundedText<kIdentityTextBytes> mapFixtureId;
  BoundedText<kSha256TextBytes> mapFixtureSha256;
  BoundedText<kIdentityTextBytes> routeFixtureId;
  BoundedText<kSha256TextBytes> routeFixtureSha256;
  BoundedText<33> routeMode;
  uint16_t repeat = 0;
};

struct MemorySample {
  uint32_t internalFree = 0;
  uint32_t internalMinimumEverFree = 0;
  uint32_t internalLargest = 0;
  uint32_t psramFree = 0;
  uint32_t psramLargest = 0;
  uint32_t dmaFree = 0;
  uint32_t dmaMinimumEverFree = 0;
  uint32_t dmaLargest = 0;
  uint32_t cryptoHeadroomRejections = 0;
  uint32_t cryptoOperationFailures = 0;
};

enum class MemoryObservationPhase : uint8_t {
  Unknown = 0,
  SessionStart,
  SessionEnd,
  WindowStart,
  Periodic,
  RenderComplete,
  MetricsSnapshot,
};

inline const char *memoryObservationPhaseName(MemoryObservationPhase phase) {
  switch (phase) {
  case MemoryObservationPhase::SessionStart:
    return "session_start";
  case MemoryObservationPhase::SessionEnd:
    return "session_end";
  case MemoryObservationPhase::WindowStart:
    return "window_start";
  case MemoryObservationPhase::Periodic:
    return "periodic";
  case MemoryObservationPhase::RenderComplete:
    return "render_complete";
  case MemoryObservationPhase::MetricsSnapshot:
    return "metrics_snapshot";
  case MemoryObservationPhase::Unknown:
  default:
    return "unknown";
  }
}

struct MemoryMinimumAttribution {
  MemoryObservationPhase phase = MemoryObservationPhase::Unknown;
  uint32_t observedAtMs = 0;
  uint32_t value = 0;
  bool frameTransferActive = false;
};

struct TimingSummary {
  uint32_t count = 0;
  uint32_t lastMs = 0;
  uint32_t p50Ms = 0;
  uint32_t p95Ms = 0;
  uint32_t maximumMs = 0;
};

class TimingHistogram {
public:
  void reset() {
    buckets_.fill(0);
    count_ = 0;
    lastMs_ = 0;
    maximumMs_ = 0;
  }

  void note(uint32_t milliseconds) {
    ++count_;
    lastMs_ = milliseconds;
    maximumMs_ = std::max(maximumMs_, milliseconds);
    for (size_t index = 0; index < kUpperBoundsMs.size(); ++index) {
      if (milliseconds <= kUpperBoundsMs[index]) {
        ++buckets_[index];
        return;
      }
    }
    ++buckets_.back();
  }

  TimingSummary summary() const {
    return {count_, lastMs_, percentile(50), percentile(95), maximumMs_};
  }

private:
  static constexpr std::array<uint32_t, 28> kUpperBoundsMs{{
      1,    2,    4,    8,    12,   16,   24,   32,   48,
      64,   80,   100,  125,  150,  200,  250,  350,  500,
      750,  1000, 1250, 1500, 2000, 3000, 5000, 7500, 10000,
      std::numeric_limits<uint32_t>::max(),
  }};

  uint32_t percentile(uint32_t percent) const {
    if (count_ == 0)
      return 0;
    const uint64_t target =
        (static_cast<uint64_t>(count_) * percent + 99U) / 100U;
    uint64_t cumulative = 0;
    for (size_t index = 0; index < buckets_.size(); ++index) {
      cumulative += buckets_[index];
      if (cumulative >= target) {
        return index + 1U == buckets_.size() ? maximumMs_
                                             : kUpperBoundsMs[index];
      }
    }
    return maximumMs_;
  }

  std::array<uint32_t, kUpperBoundsMs.size()> buckets_{};
  uint32_t count_ = 0;
  uint32_t lastMs_ = 0;
  uint32_t maximumMs_ = 0;
};

enum BuildingLimiter : uint8_t {
  LimiterNone = 0,
  LimiterRecords = 1U << 0,
  LimiterPoints = 1U << 1,
  LimiterProjectedPixels = 1U << 2,
  LimiterExtrudedRecords = 1U << 3,
  LimiterExtrudedPoints = 1U << 4,
  LimiterExtrudedPixels = 1U << 5,
};

struct BuildingPassSample {
  uint32_t candidates = 0;
  uint32_t selected = 0;
  uint32_t extruded = 0;
  uint32_t flat = 0;
  uint32_t deferred = 0;
  uint32_t oversized = 0;
  uint32_t rendered = 0;
  uint32_t extrudedP90DistancePx = 0;
  uint32_t extrudedFarthestDistancePx = 0;
  uint8_t limiterFlags = LimiterNone;
  bool allocationFallback = false;
};

struct PoiPassSample {
  uint32_t candidates = 0;
  uint32_t accepted = 0;
  uint32_t collisionRejected = 0;
  uint32_t offscreen = 0;
  uint32_t capacityDeferred = 0;
  uint32_t decodedRecords = 0;
  uint32_t decodedBytes = 0;
  std::array<uint32_t, 5> acceptedCategories{};
};

struct DrawStageSample {
  uint32_t groundMs = 0;
  uint32_t roadsMs = 0;
  uint32_t canopySetupMs = 0;
  uint32_t buildingsAndCanopiesMs = 0;
  uint32_t annotationsMs = 0;
  bool measured = false;
  struct BuildingSurfaces {
    uint32_t projectionUs = 0;
    uint32_t polygonFillUs = 0;
    uint32_t windowDrawUs = 0;
    bool measured = false;
  } buildingSurfaces{};
  struct RoadPass {
    uint32_t projectionUs = 0;
    uint32_t rasterizationUs = 0;
  };
  struct RoadTiming {
    RoadPass casing{};
    RoadPass fill{};
    uint32_t residentBlocks = 0;
    uint32_t activeBlocks = 0;
    bool measured = false;
    uint32_t reusedFillStrokes = 0;
    uint32_t fillWorkspaceBytes = 0;
  } roadTiming{};
};

struct RenderSample {
  uint32_t totalMs = 0;
  uint32_t blockLoadMs = 0;
  uint32_t drawMs = 0;
  uint32_t buildingProjectionMs = 0;
  uint32_t buildingDrawMs = 0;
  uint32_t poiGatherMs = 0;
  uint32_t poiLayoutMs = 0;
  uint32_t poiDrawMs = 0;
  BuildingPassSample buildings{};
  PoiPassSample pois{};
  DrawStageSample drawStages{};
};

struct JobCounters {
  uint32_t requested = 0;
  uint32_t started = 0;
  uint32_t completed = 0;
  uint32_t published = 0;
  uint32_t stale = 0;
  uint32_t cancelled = 0;
  uint32_t invariantFailed = 0;
};

enum class JobEvent : uint8_t {
  Requested,
  Started,
  Completed,
  Published,
  Stale,
  Cancelled,
  InvariantFailed,
};

struct RemoteDebugOverhead {
  bool active = false;
  uint32_t snapshotBytes = 0;
  uint32_t captured = 0;
  uint32_t skippedCadence = 0;
  uint32_t skippedLocked = 0;
  uint32_t captureErrors = 0;
  uint32_t lastCopyUs = 0;
  uint32_t maximumCopyUs = 0;
  uint32_t lastHttpResponseMs = 0;
  uint32_t maximumHttpResponseMs = 0;
  uint32_t lastFrameSnapshotWaitUs = 0;
  uint32_t maximumFrameSnapshotWaitUs = 0;
  uint32_t lastFrameCrcUs = 0;
  uint32_t maximumFrameCrcUs = 0;
  uint32_t lastHttpExpectedBytes = 0;
  uint32_t lastHttpActualBytes = 0;
  uint32_t lastHttpWriteCalls = 0;
  uint32_t lastHttpZeroWriteCalls = 0;
  uint32_t lastHttpShortWriteCalls = 0;
  uint32_t lastHttpActiveTlsWriteUs = 0;
  uint32_t lastHttpNoProgressWaitMs = 0;
  uint32_t lastHttpIntentionalDelayMs = 0;
  uint32_t freeBefore = 0;
  uint32_t largestBefore = 0;
  uint32_t freeAfterAllocate = 0;
  uint32_t largestAfterAllocate = 0;
};

struct RouteMarker {
  std::array<uint8_t, 32> fixtureSha256{};
  uint16_t sampleIndex = 0;
  uint16_t sampleCount = 0;
  uint32_t loop = 0;
  uint32_t receivedAtMs = 0;
  uint32_t accepted = 0;
  uint32_t rejected = 0;
  bool valid = false;
};

enum class ReplayMarkerResult : uint8_t {
  None,
  Accepted,
  Invalid,
  NoActiveWindow,
  ActiveFixtureUnavailable,
  FixtureMismatch,
};

inline const char *replayMarkerResultName(ReplayMarkerResult result) {
  switch (result) {
  case ReplayMarkerResult::Accepted:
    return "accepted";
  case ReplayMarkerResult::Invalid:
    return "invalid";
  case ReplayMarkerResult::NoActiveWindow:
    return "no_active_window";
  case ReplayMarkerResult::ActiveFixtureUnavailable:
    return "active_fixture_unavailable";
  case ReplayMarkerResult::FixtureMismatch:
    return "fixture_mismatch";
  case ReplayMarkerResult::None:
  default:
    return "none";
  }
}

// Session-scoped, non-secret transport evidence. Unlike RouteMarker, this is
// deliberately not cleared by beginWindow(), so an RBS1 received before the
// first measurement window remains observable after that window is created.
struct ReplayTransportDiagnostics {
  uint32_t gpsAuthenticationAccepted = 0;
  uint32_t gpsAuthenticationRejected = 0;
  uint32_t rbs1Detected = 0;
  uint32_t rbs1Decoded = 0;
  uint32_t rbs1Malformed = 0;
  uint32_t rbs1Unnegotiated = 0;
  uint32_t gpsMailboxAccepted = 0;
  uint32_t gpsMailboxRejected = 0;
  uint32_t markerAccepted = 0;
  uint32_t markerRejectedInvalid = 0;
  uint32_t markerRejectedNoActiveWindow = 0;
  uint32_t markerRejectedActiveFixtureUnavailable = 0;
  uint32_t markerRejectedFixtureMismatch = 0;
  uint32_t lastTransportEventAtMs = 0;
  uint32_t lastMarkerAtMs = 0;
  uint32_t lastActiveWindowId = 0;
  uint16_t lastSampleIndex = 0;
  uint16_t lastSampleCount = 0;
  uint32_t lastLoop = 0;
  uint32_t lastCandidateFixtureTag = 0;
  uint32_t lastExpectedFixtureTag = 0;
  bool lastCandidateFixtureTagValid = false;
  bool lastExpectedFixtureTagValid = false;
  ReplayMarkerResult lastMarkerResult = ReplayMarkerResult::None;
};

struct CameraSample {
  uint32_t frameSequence = 0;
  uint32_t sceneGeneration = 0;
  uint32_t requestedAtMs = 0;
  uint32_t observedAtMs = 0;
  uint32_t lagMs = 0;
  int16_t displayedBearingTenths = 0;
  int16_t targetBearingTenths = 0;
  uint16_t markerAngleTenths = 0;
  uint16_t effectiveTopScalePermille = 0;
  uint8_t requestedMode = 0;
  uint8_t effectiveMode = 0;
  uint8_t labelDensity = 0;
  uint8_t labelOrientation = 0;
  bool enabled = false;
  bool hidden = false;
  bool updateRequired = false;
  bool sceneReused = false;
};
static_assert(sizeof(CameraSample) <= 40, "bounded camera telemetry");

struct Snapshot {
  uint8_t schema = kSchemaVersion;
  uint32_t sequence = 0;
  uint32_t timestampMs = 0;
  uint32_t measurementWindowId = 0;
  uint32_t windowStartedAtMs = 0;
  uint32_t visibleRouteMaskBytes = 0;
  BuildIdentity build{};
  RunIdentity run{};
  renderer_tuning::Profile profile = renderer_tuning::Profile::Current;
  renderer_tuning::Definition tuning = renderer_tuning::kCurrent;
  MemorySample memory{};
  uint32_t windowMinimumInternalFree = 0;
  uint32_t windowMinimumInternalLargest = 0;
  uint32_t windowMinimumPsramFree = 0;
  uint32_t windowMinimumPsramLargest = 0;
  uint32_t windowMinimumDmaFree = 0;
  uint32_t windowMinimumDmaLargest = 0;
  MemoryMinimumAttribution windowMinimumDmaFreeAttribution{};
  MemoryMinimumAttribution windowMinimumDmaLargestAttribution{};
  TimingSummary totalRender{};
  TimingSummary blockLoad{};
  TimingSummary draw{};
  TimingSummary buildingProjection{};
  TimingSummary buildingDraw{};
  TimingSummary buildingTotal{};
  TimingSummary poiGather{};
  TimingSummary poiLayout{};
  TimingSummary poiDraw{};
  TimingSummary poiTotal{};
  TimingSummary displayFlush{};
  CameraSample camera{};
  TimingSummary cameraLag{};
  uint16_t maximumMarkerResidualTenths = 0;
  BuildingPassSample buildings{};
  PoiPassSample pois{};
  DrawStageSample drawStages{};
  std::array<uint32_t, 6> limiterPasses{};
  JobCounters jobs{};
  uint32_t interrupted = 0;
  uint32_t coverageRejected = 0;
  uint32_t maximumUiGapMs = 0;
  uint32_t gpsPackets = 0;
  uint32_t latestGpsPacketGapMs = 0;
  uint32_t maximumGpsPacketGapMs = 0;
  uint32_t predictionGraceEntries = 0;
  uint32_t predictionExhaustionEntries = 0;
  RouteMarker routeMarker{};
  bool routeFixtureMatches = false;
  ReplayTransportDiagnostics replayTransport{};
  RemoteDebugOverhead remoteDebug{};
#if defined(DEVICE_REMOTE_DEBUG) && DEVICE_REMOTE_DEBUG
  DeliveryTimingSnapshot deliveryTiming{};
#endif
};

class State {
public:
  void configureBuild(const BuildIdentity &identity) { build_ = identity; }

  void beginSession(bool remoteDebugActive) {
    sessionActive_ = true;
    profile_ = renderer_tuning::Profile::Current;
    remoteDebug_ = {};
    remoteDebug_.active = remoteDebugActive;
    replayTransport_ = {};
    resetWindowState();
  }

  void endSession() {
    sessionActive_ = false;
    profile_ = renderer_tuning::Profile::Current;
    remoteDebug_ = {};
    replayTransport_ = {};
    resetWindowState();
  }

  bool sessionActive() const { return sessionActive_; }

  bool beginWindow(uint32_t windowId, const RunIdentity &identity,
                   renderer_tuning::Profile profile, uint32_t nowMs,
                   uint32_t currentGpsPacketSequence) {
    if (!sessionActive_ || windowId == 0)
      return false;
    resetWindowState();
    measurementWindowId_ = windowId;
    windowStartedAtMs_ = nowMs;
    run_ = identity;
    profile_ = profile;
    jobs_ = {};
    lastGpsPacketSequence_ = currentGpsPacketSequence;
    return true;
  }

  void setProfile(renderer_tuning::Profile profile) { profile_ = profile; }

  renderer_tuning::Profile profile() const { return profile_; }

  uint32_t measurementWindowId() const { return measurementWindowId_; }

  JobCounters currentJobs() const { return jobs_; }

  bool noteCameraForWindow(uint32_t windowId, const CameraSample &sample) {
    if (!sessionActive_ || windowId == 0 || windowId != measurementWindowId_)
      return false;
    camera_ = sample;
    if (sample.updateRequired)
      cameraLag_.note(sample.lagMs);
    if (sample.effectiveMode == 1) {
      maximumMarkerResidualTenths_ = std::max<uint16_t>(
          maximumMarkerResidualTenths_,
          std::min<uint16_t>(sample.markerAngleTenths,
                             3600 - sample.markerAngleTenths));
    }
    return true;
  }

  void noteMemory(
      const MemorySample &sample,
      MemoryObservationPhase phase = MemoryObservationPhase::Unknown,
      uint32_t nowMs = 0, bool frameTransferActive = false) {
    memory_ = sample;
    const MemoryMinimumAttribution freeAttribution{
        phase, nowMs, sample.dmaFree, frameTransferActive};
    const MemoryMinimumAttribution largestAttribution{
        phase, nowMs, sample.dmaLargest, frameTransferActive};
    if (!memoryObserved_) {
      cryptoHeadroomRejectionsBaseline_ = sample.cryptoHeadroomRejections;
      cryptoOperationFailuresBaseline_ = sample.cryptoOperationFailures;
      windowMinimumInternalFree_ = sample.internalFree;
      windowMinimumInternalLargest_ = sample.internalLargest;
      windowMinimumPsramFree_ = sample.psramFree;
      windowMinimumPsramLargest_ = sample.psramLargest;
      windowMinimumDmaFree_ = sample.dmaFree;
      windowMinimumDmaLargest_ = sample.dmaLargest;
      windowMinimumDmaFreeAttribution_ = freeAttribution;
      windowMinimumDmaLargestAttribution_ = largestAttribution;
      memoryObserved_ = true;
      return;
    }
    windowMinimumInternalFree_ =
        std::min(windowMinimumInternalFree_, sample.internalFree);
    windowMinimumInternalLargest_ =
        std::min(windowMinimumInternalLargest_, sample.internalLargest);
    windowMinimumPsramFree_ =
        std::min(windowMinimumPsramFree_, sample.psramFree);
    windowMinimumPsramLargest_ =
        std::min(windowMinimumPsramLargest_, sample.psramLargest);
    if (sample.dmaFree < windowMinimumDmaFree_) {
      windowMinimumDmaFree_ = sample.dmaFree;
      windowMinimumDmaFreeAttribution_ = freeAttribution;
    }
    if (sample.dmaLargest < windowMinimumDmaLargest_) {
      windowMinimumDmaLargest_ = sample.dmaLargest;
      windowMinimumDmaLargestAttribution_ = largestAttribution;
    }
  }

  bool noteRenderForWindow(uint32_t windowId,
                           renderer_tuning::Profile profile,
                           const RenderSample &sample) {
    if (!sessionActive_ || windowId == 0 ||
        windowId != measurementWindowId_ || profile != profile_) {
      return false;
    }
    noteRenderUnchecked(sample);
    return true;
  }

  bool noteJobForWindow(uint32_t windowId, JobEvent event) {
    if (!sessionActive_ || windowId == 0 ||
        windowId != measurementWindowId_) {
      return false;
    }
    switch (event) {
    case JobEvent::Requested:
      ++jobs_.requested;
      break;
    case JobEvent::Started:
      ++jobs_.started;
      break;
    case JobEvent::Completed:
      ++jobs_.completed;
      break;
    case JobEvent::Published:
      ++jobs_.published;
      break;
    case JobEvent::Stale:
      ++jobs_.stale;
      break;
    case JobEvent::Cancelled:
      ++jobs_.cancelled;
      break;
    case JobEvent::InvariantFailed:
      ++jobs_.invariantFailed;
      break;
    }
    return true;
  }

  void noteInterruptedForWindow(uint32_t windowId) {
    if (sessionActive_ && windowId != 0 &&
        windowId == measurementWindowId_) {
      ++interrupted_;
    }
  }
  void noteCoverageRejectedForWindow(uint32_t windowId) {
    if (sessionActive_ && windowId != 0 &&
        windowId == measurementWindowId_) {
      ++coverageRejected_;
    }
  }

  void noteUiLoopGap(uint32_t milliseconds) {
    maximumUiGapMs_ = std::max(maximumUiGapMs_, milliseconds);
  }

  void noteDisplayFlushUs(uint32_t microseconds) {
    displayFlush_.note((microseconds + 999U) / 1000U);
  }

  void noteGpsPacket(uint32_t packetSequence, uint32_t packetGapMs) {
    if (packetSequence == 0 || packetSequence == lastGpsPacketSequence_)
      return;
    const uint32_t delta = packetSequence - lastGpsPacketSequence_;
    if (delta >= 0x80000000U)
      return;
    lastGpsPacketSequence_ = packetSequence;
    gpsPackets_ += delta;
    latestGpsPacketGapMs_ = packetGapMs;
    maximumGpsPacketGapMs_ = std::max(maximumGpsPacketGapMs_, packetGapMs);
  }

  void notePrediction(bool graceActive, bool exhausted) {
    if (graceActive && !lastPredictionGraceActive_)
      ++predictionGraceEntries_;
    if (exhausted && !lastPredictionExhausted_)
      ++predictionExhaustionEntries_;
    lastPredictionGraceActive_ = graceActive;
    lastPredictionExhausted_ = exhausted;
  }

  void noteGpsAuthentication(bool accepted, uint32_t nowMs) {
    if (!sessionActive_)
      return;
    if (accepted)
      ++replayTransport_.gpsAuthenticationAccepted;
    else
      ++replayTransport_.gpsAuthenticationRejected;
    replayTransport_.lastTransportEventAtMs = nowMs;
  }

  void noteReplaySampleDetected(uint32_t nowMs) {
    if (!sessionActive_)
      return;
    ++replayTransport_.rbs1Detected;
    replayTransport_.lastTransportEventAtMs = nowMs;
  }

  void noteReplaySampleDecoded(bool accepted, uint32_t nowMs) {
    if (!sessionActive_)
      return;
    if (accepted)
      ++replayTransport_.rbs1Decoded;
    else
      ++replayTransport_.rbs1Malformed;
    replayTransport_.lastTransportEventAtMs = nowMs;
  }

  void noteReplaySampleUnnegotiated(uint32_t nowMs) {
    if (!sessionActive_)
      return;
    ++replayTransport_.rbs1Unnegotiated;
    replayTransport_.lastTransportEventAtMs = nowMs;
  }

  void noteReplayGpsMailbox(bool accepted, uint32_t nowMs) {
    if (!sessionActive_)
      return;
    if (accepted)
      ++replayTransport_.gpsMailboxAccepted;
    else
      ++replayTransport_.gpsMailboxRejected;
    replayTransport_.lastTransportEventAtMs = nowMs;
  }

  ReplayTransportDiagnostics replayTransportDiagnostics() const {
    return replayTransport_;
  }

  bool noteRouteMarker(const uint8_t *fixtureSha256, size_t hashBytes,
                       uint16_t sampleIndex, uint16_t sampleCount,
                       uint32_t loop, uint32_t nowMs) {
    if (!sessionActive_)
      return false;
    replayTransport_.lastTransportEventAtMs = nowMs;
    replayTransport_.lastMarkerAtMs = nowMs;
    replayTransport_.lastActiveWindowId = measurementWindowId_;
    replayTransport_.lastSampleIndex = sampleIndex;
    replayTransport_.lastSampleCount = sampleCount;
    replayTransport_.lastLoop = loop;
    replayTransport_.lastCandidateFixtureTagValid =
        fixtureSha256 != nullptr &&
        hashBytes == routeMarker_.fixtureSha256.size();
    replayTransport_.lastCandidateFixtureTag =
        replayTransport_.lastCandidateFixtureTagValid
            ? fixtureTag(fixtureSha256)
            : 0;
    uint32_t expectedFixtureTag = 0;
    replayTransport_.lastExpectedFixtureTagValid =
        expectedRouteHashTag(expectedFixtureTag);
    replayTransport_.lastExpectedFixtureTag = expectedFixtureTag;

    auto reject = [this](ReplayMarkerResult result, uint32_t &counter) {
      ++routeMarker_.rejected;
      ++counter;
      replayTransport_.lastMarkerResult = result;
      return false;
    };
    if (fixtureSha256 == nullptr ||
        hashBytes != routeMarker_.fixtureSha256.size() || sampleCount == 0 ||
        sampleIndex >= sampleCount) {
      return reject(ReplayMarkerResult::Invalid,
                    replayTransport_.markerRejectedInvalid);
    }
    if (measurementWindowId_ == 0) {
      return reject(ReplayMarkerResult::NoActiveWindow,
                    replayTransport_.markerRejectedNoActiveWindow);
    }
    if (!replayTransport_.lastExpectedFixtureTagValid) {
      return reject(
          ReplayMarkerResult::ActiveFixtureUnavailable,
          replayTransport_.markerRejectedActiveFixtureUnavailable);
    }
    if (!routeHashMatches(fixtureSha256)) {
      return reject(ReplayMarkerResult::FixtureMismatch,
                    replayTransport_.markerRejectedFixtureMismatch);
    }
    std::copy(fixtureSha256, fixtureSha256 + hashBytes,
              routeMarker_.fixtureSha256.begin());
    routeMarker_.sampleIndex = sampleIndex;
    routeMarker_.sampleCount = sampleCount;
    routeMarker_.loop = loop;
    routeMarker_.receivedAtMs = nowMs;
    ++routeMarker_.accepted;
    routeMarker_.valid = true;
    ++replayTransport_.markerAccepted;
    replayTransport_.lastMarkerResult = ReplayMarkerResult::Accepted;
    return true;
  }

  void noteRemoteDebug(const RemoteDebugOverhead &overhead) {
    remoteDebug_ = overhead;
  }

  Snapshot snapshot(uint32_t nowMs) {
    Snapshot result;
    result.sequence = ++snapshotSequence_;
    result.timestampMs = nowMs;
    result.measurementWindowId = measurementWindowId_;
    result.windowStartedAtMs = windowStartedAtMs_;
    result.build = build_;
    result.run = run_;
    result.profile = profile_;
    result.tuning = renderer_tuning::definition(profile_);
    result.memory = memory_;
    result.memory.cryptoHeadroomRejections = subtract(
        memory_.cryptoHeadroomRejections,
        cryptoHeadroomRejectionsBaseline_);
    result.memory.cryptoOperationFailures = subtract(
        memory_.cryptoOperationFailures, cryptoOperationFailuresBaseline_);
    result.windowMinimumInternalFree = windowMinimumInternalFree_;
    result.windowMinimumInternalLargest = windowMinimumInternalLargest_;
    result.windowMinimumPsramFree = windowMinimumPsramFree_;
    result.windowMinimumPsramLargest = windowMinimumPsramLargest_;
    result.windowMinimumDmaFree = windowMinimumDmaFree_;
    result.windowMinimumDmaLargest = windowMinimumDmaLargest_;
    result.windowMinimumDmaFreeAttribution =
        windowMinimumDmaFreeAttribution_;
    result.windowMinimumDmaLargestAttribution =
        windowMinimumDmaLargestAttribution_;
    result.totalRender = totalRender_.summary();
    result.blockLoad = blockLoad_.summary();
    result.draw = draw_.summary();
    result.buildingProjection = buildingProjection_.summary();
    result.buildingDraw = buildingDraw_.summary();
    result.buildingTotal = buildingTotal_.summary();
    result.poiGather = poiGather_.summary();
    result.poiLayout = poiLayout_.summary();
    result.poiDraw = poiDraw_.summary();
    result.poiTotal = poiTotal_.summary();
    result.displayFlush = displayFlush_.summary();
    result.camera = camera_;
    result.cameraLag = cameraLag_.summary();
    result.maximumMarkerResidualTenths = maximumMarkerResidualTenths_;
    result.buildings = buildings_;
    result.buildings.allocationFallback = allocationFallbackObserved_;
    result.pois = pois_;
    result.drawStages = drawStages_;
    result.limiterPasses = limiterPasses_;
    result.jobs = jobs_;
    result.interrupted = interrupted_;
    result.coverageRejected = coverageRejected_;
    result.maximumUiGapMs = maximumUiGapMs_;
    result.gpsPackets = gpsPackets_;
    result.latestGpsPacketGapMs = latestGpsPacketGapMs_;
    result.maximumGpsPacketGapMs = maximumGpsPacketGapMs_;
    result.predictionGraceEntries = predictionGraceEntries_;
    result.predictionExhaustionEntries = predictionExhaustionEntries_;
    result.routeMarker = routeMarker_;
    result.routeFixtureMatches = routeHashMatches();
    result.replayTransport = replayTransport_;
    result.remoteDebug = remoteDebug_;
    return result;
  }

private:
  void noteRenderUnchecked(const RenderSample &sample) {
    totalRender_.note(sample.totalMs);
    blockLoad_.note(sample.blockLoadMs);
    draw_.note(sample.drawMs);
    buildingProjection_.note(sample.buildingProjectionMs);
    buildingDraw_.note(sample.buildingDrawMs);
    buildingTotal_.note(sample.buildingProjectionMs + sample.buildingDrawMs);
    poiGather_.note(sample.poiGatherMs);
    poiLayout_.note(sample.poiLayoutMs);
    poiDraw_.note(sample.poiDrawMs);
    poiTotal_.note(sample.poiGatherMs + sample.poiLayoutMs + sample.poiDrawMs);
    buildings_ = sample.buildings;
    pois_ = sample.pois;
    drawStages_ = sample.drawStages;
    allocationFallbackObserved_ =
        allocationFallbackObserved_ || sample.buildings.allocationFallback;
    for (size_t index = 0; index < limiterPasses_.size(); ++index) {
      if ((sample.buildings.limiterFlags & (1U << index)) != 0)
        ++limiterPasses_[index];
    }
  }

  static uint32_t subtract(uint32_t value, uint32_t baseline) {
    return value >= baseline ? value - baseline : 0;
  }

  static int hexNibble(char value) {
    if (value >= '0' && value <= '9')
      return value - '0';
    if (value >= 'a' && value <= 'f')
      return value - 'a' + 10;
    if (value >= 'A' && value <= 'F')
      return value - 'A' + 10;
    return -1;
  }

  static uint32_t fixtureTag(const uint8_t *hash) {
    if (hash == nullptr)
      return 0;
    return (static_cast<uint32_t>(hash[0]) << 24U) |
           (static_cast<uint32_t>(hash[1]) << 16U) |
           (static_cast<uint32_t>(hash[2]) << 8U) |
           static_cast<uint32_t>(hash[3]);
  }

  bool expectedRouteHashTag(uint32_t &tag) const {
    const char *expected = run_.routeFixtureSha256.c_str();
    if (std::strlen(expected) != 64)
      return false;
    tag = 0;
    for (size_t index = 0; index < 32; ++index) {
      const int high = hexNibble(expected[index * 2]);
      const int low = hexNibble(expected[index * 2 + 1]);
      if (high < 0 || low < 0)
        return false;
      if (index < 4) {
        tag = (tag << 8U) |
              static_cast<uint32_t>((high << 4) | low);
      }
    }
    return true;
  }

  bool routeHashMatches(const uint8_t *candidate) const {
    if (candidate == nullptr)
      return false;
    const char *expected = run_.routeFixtureSha256.c_str();
    if (std::strlen(expected) != 64)
      return false;
    for (size_t index = 0; index < routeMarker_.fixtureSha256.size(); ++index) {
      const int high = hexNibble(expected[index * 2]);
      const int low = hexNibble(expected[index * 2 + 1]);
      if (high < 0 || low < 0 ||
          candidate[index] != static_cast<uint8_t>((high << 4) | low))
        return false;
    }
    return true;
  }

  bool routeHashMatches() const {
    return routeMarker_.valid &&
           routeHashMatches(routeMarker_.fixtureSha256.data());
  }

  void resetWindowState() {
    measurementWindowId_ = 0;
    windowStartedAtMs_ = 0;
    run_ = {};
    memory_ = {};
    memoryObserved_ = false;
    cryptoHeadroomRejectionsBaseline_ = 0;
    cryptoOperationFailuresBaseline_ = 0;
    windowMinimumInternalFree_ = 0;
    windowMinimumInternalLargest_ = 0;
    windowMinimumPsramFree_ = 0;
    windowMinimumPsramLargest_ = 0;
    windowMinimumDmaFree_ = 0;
    windowMinimumDmaLargest_ = 0;
    windowMinimumDmaFreeAttribution_ = {};
    windowMinimumDmaLargestAttribution_ = {};
    totalRender_.reset();
    blockLoad_.reset();
    draw_.reset();
    buildingProjection_.reset();
    buildingDraw_.reset();
    buildingTotal_.reset();
    poiGather_.reset();
    poiLayout_.reset();
    poiDraw_.reset();
    poiTotal_.reset();
    displayFlush_.reset();
    camera_ = {};
    cameraLag_.reset();
    maximumMarkerResidualTenths_ = 0;
    buildings_ = {};
    pois_ = {};
    drawStages_ = {};
    allocationFallbackObserved_ = false;
    limiterPasses_.fill(0);
    jobs_ = {};
    interrupted_ = 0;
    coverageRejected_ = 0;
    maximumUiGapMs_ = 0;
    lastGpsPacketSequence_ = 0;
    gpsPackets_ = 0;
    latestGpsPacketGapMs_ = 0;
    maximumGpsPacketGapMs_ = 0;
    predictionGraceEntries_ = 0;
    predictionExhaustionEntries_ = 0;
    lastPredictionGraceActive_ = false;
    lastPredictionExhausted_ = false;
    routeMarker_ = {};
  }

  bool sessionActive_ = false;
  uint32_t snapshotSequence_ = 0;
  uint32_t measurementWindowId_ = 0;
  uint32_t windowStartedAtMs_ = 0;
  BuildIdentity build_{};
  RunIdentity run_{};
  renderer_tuning::Profile profile_ = renderer_tuning::Profile::Current;
  MemorySample memory_{};
  bool memoryObserved_ = false;
  uint32_t cryptoHeadroomRejectionsBaseline_ = 0;
  uint32_t cryptoOperationFailuresBaseline_ = 0;
  uint32_t windowMinimumInternalFree_ = 0;
  uint32_t windowMinimumInternalLargest_ = 0;
  uint32_t windowMinimumPsramFree_ = 0;
  uint32_t windowMinimumPsramLargest_ = 0;
  uint32_t windowMinimumDmaFree_ = 0;
  uint32_t windowMinimumDmaLargest_ = 0;
  MemoryMinimumAttribution windowMinimumDmaFreeAttribution_{};
  MemoryMinimumAttribution windowMinimumDmaLargestAttribution_{};
  TimingHistogram totalRender_{};
  TimingHistogram blockLoad_{};
  TimingHistogram draw_{};
  TimingHistogram buildingProjection_{};
  TimingHistogram buildingDraw_{};
  TimingHistogram buildingTotal_{};
  TimingHistogram poiGather_{};
  TimingHistogram poiLayout_{};
  TimingHistogram poiDraw_{};
  TimingHistogram poiTotal_{};
  TimingHistogram displayFlush_{};
  CameraSample camera_{};
  TimingHistogram cameraLag_{};
  uint16_t maximumMarkerResidualTenths_ = 0;
  BuildingPassSample buildings_{};
  PoiPassSample pois_{};
  DrawStageSample drawStages_{};
  bool allocationFallbackObserved_ = false;
  std::array<uint32_t, 6> limiterPasses_{};
  JobCounters jobs_{};
  uint32_t interrupted_ = 0;
  uint32_t coverageRejected_ = 0;
  uint32_t maximumUiGapMs_ = 0;
  uint32_t lastGpsPacketSequence_ = 0;
  uint32_t gpsPackets_ = 0;
  uint32_t latestGpsPacketGapMs_ = 0;
  uint32_t maximumGpsPacketGapMs_ = 0;
  uint32_t predictionGraceEntries_ = 0;
  uint32_t predictionExhaustionEntries_ = 0;
  bool lastPredictionGraceActive_ = false;
  bool lastPredictionExhausted_ = false;
  RouteMarker routeMarker_{};
  ReplayTransportDiagnostics replayTransport_{};
  RemoteDebugOverhead remoteDebug_{};
};

} // namespace renderer_diagnostics
