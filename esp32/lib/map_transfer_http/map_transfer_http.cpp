#include "../firmware_update/firmware_metadata_compatibility.hpp"
#include "map_transfer_http.hpp"
#include "../power_management/power_management.hpp"
#include "../firmware_update/device_operation_owner.hpp"

#include "../firmware_metadata/firmware_metadata.hpp"
#include "map_stream_compiled_trust.hpp"
#include "map_reader_capabilities.hpp"
#include "map_activation_workspace.hpp"
#include "../ride_diagnostics/ride_diagnostics.hpp"
#include "../ui_scheduler/ui_scheduler.hpp"
#include "../map_transfer/map_renderer_status.hpp"

#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <fcntl.h>
#include <memory>
#include <new>
#include <sstream>
#include <sys/stat.h>
#include <unistd.h>
#include <freertos/task.h>
#include <esp_heap_caps.h>
#include <esp_random.h>

namespace map_transfer {
namespace {

constexpr const char *kStatusPath = "/map-transfer/status";
constexpr const char *kSessionPrefix = "/map-transfer/sessions/";
constexpr const char *kInstallStreamAction = "install-stream";
constexpr const char *kMapStreamMediaType =
    "application/vnd.openbikecomputer.map-stream";

struct ActivationTaskContext {
  MapTransferHttpServer *server = nullptr;
  std::string sessionId;
  bool automaticExit = false;
};

static std::string joinPath(const std::string &a, const std::string &b) {
  if (a.empty())
    return b;
  if (b.empty())
    return a;
  if (a.back() == '/')
    return a + (b.front() == '/' ? b.substr(1) : b);
  return a + "/" + (b.front() == '/' ? b.substr(1) : b);
}

static bool startsWith(const std::string &value, const std::string &prefix) {
  return value.size() >= prefix.size() &&
         value.compare(0, prefix.size(), prefix) == 0;
}

static bool safeId(const std::string &value) {
  if (value.empty() || value.size() > 80 || value[0] == '.')
    return false;
  for (char c : value) {
    if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
          (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.')) {
      return false;
    }
  }
  return value.find("..") == std::string::npos;
}

static bool mkdirs(const std::string &path) {
  if (path.empty())
    return false;
  std::string current;
  size_t i = 0;
  if (path[0] == '/') {
    current = "/";
    i = 1;
  }
  while (i <= path.size()) {
    size_t slash = path.find('/', i);
    std::string part =
        path.substr(i, slash == std::string::npos ? slash : slash - i);
    if (!part.empty()) {
      if (current.size() > 1)
        current += "/";
      current += part;
      if (::mkdir(current.c_str(), 0755) != 0 && errno != EEXIST)
        return false;
    }
    if (slash == std::string::npos)
      break;
    i = slash + 1;
  }
  return true;
}

static std::string urlDecode(const std::string &value) {
  std::string out;
  out.reserve(value.size());
  for (size_t i = 0; i < value.size(); i++) {
    char c = value[i];
    if (c == '%' && i + 2 < value.size()) {
      char hex[3] = {value[i + 1], value[i + 2], '\0'};
      char *end = nullptr;
      long decoded = strtol(hex, &end, 16);
      if (end && *end == '\0') {
        out.push_back(static_cast<char>(decoded));
        i += 2;
        continue;
      }
    }
    out.push_back(c == '+' ? ' ' : c);
  }
  return out;
}

static bool parseSessionPath(const std::string &path, std::string &sessionId,
                             std::string &relativePath) {
  if (!startsWith(path, kSessionPrefix))
    return false;
  std::string rest = path.substr(strlen(kSessionPrefix));
  size_t slash = rest.find('/');
  if (slash == std::string::npos)
    return false;
  sessionId = urlDecode(rest.substr(0, slash));
  relativePath = urlDecode(rest.substr(slash + 1));
  return safeId(sessionId);
}

static std::string jsonEscape(const std::string &value) {
  std::string out;
  out.reserve(value.size() + 8);
  for (char c : value) {
    if (c == '"' || c == '\\') {
      out.push_back('\\');
      out.push_back(c);
    } else if (c == '\n') {
      out += "\\n";
    } else if (c == '\r') {
      out += "\\r";
    } else {
      out.push_back(c);
    }
  }
  return out;
}

} // namespace

void MapTransferHttpServer::bindStorageRoot(std::string storageRoot) {
  storageRoot_ = std::move(storageRoot);
  if (!storageRoot_.empty() && storageRoot_.back() == '/')
    storageRoot_.pop_back();
  installer_ = MapTransferInstaller(storageRoot_);
  installer_.setOperationDeviceID(operationDeviceID_);
}

void MapTransferHttpServer::configure(
    uint16_t port, device_transfer::HttpTransferServer *sharedServer) {
  installer_.setStorageProgressCallback([](void *context) {
    auto *server = static_cast<MapTransferHttpServer *>(context);
    server->storageProgressSequence_.fetch_add(1, std::memory_order_relaxed);
    // Hashing runs on the storage owner; yield only after verified byte progress.
    vTaskDelay(1);
  }, this);
  streamTrustStore_ = compiledMapStreamTrustStore();
  if (stateMutex_ == nullptr)
    stateMutex_ = xSemaphoreCreateMutexStatic(&stateMutexStorage_);
  configASSERT(stateMutex_ != nullptr);
  if (operationStoreMutex_ == nullptr)
    operationStoreMutex_ = xSemaphoreCreateRecursiveMutexStatic(&operationStoreMutexStorage_);
  configASSERT(operationStoreMutex_ != nullptr);
  transferServer_ = sharedServer == nullptr ? &ownedTransferServer_ : sharedServer;
  if (sharedServer == nullptr)
    transferServer_->configure(port,
                               device_transfer::kTransferAccessPointSsid);
  transferServer_->registerHandler("/map-transfer", this);
}

void MapTransferHttpServer::setStreamTrustStore(
    MapStreamTrustStore trustStore) {
  lockState();
  streamTrustStore_ = std::move(trustStore);
  unlockState();
}

void MapTransferHttpServer::setStreamStorageAvailable(bool available) {
  lockState();
  streamStorageAvailable_ = available;
  unlockState();
}

void MapTransferHttpServer::setStreamStorageProbe(
    std::function<bool()> probe) {
  lockState();
  streamStorageProbe_ = std::move(probe);
  unlockState();
}

bool MapTransferHttpServer::streamStoragePathAccessible() const {
  power_management::ScopedLock powerLock(
      power_management::LockDomain::Storage);
  struct stat storage = {};
  struct stat mapNamespace = {};
  return ::stat(storageRoot_.c_str(), &storage) == 0 &&
         S_ISDIR(storage.st_mode) &&
         ::stat(joinPath(storageRoot_, "VECTMAP").c_str(), &mapNamespace) ==
             0 &&
         S_ISDIR(mapNamespace.st_mode);
}

bool MapTransferHttpServer::streamStoragePathWritable() const {
  power_management::ScopedLock powerLock(
      power_management::LockDomain::Storage);
  struct stat storage = {};
  if (::stat(storageRoot_.c_str(), &storage) != 0 ||
      !S_ISDIR(storage.st_mode))
    return false;
  const std::string mapNamespace = joinPath(storageRoot_, "VECTMAP");
  if (!mkdirs(mapNamespace))
    return false;
  const std::string probePath =
      joinPath(mapNamespace, ".stream-write-probe");
  const int descriptor =
      ::open(probePath.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0600);
  if (descriptor < 0)
    return false;
  const uint8_t marker = 1;
  const bool wrote = ::write(descriptor, &marker, sizeof(marker)) ==
                     static_cast<ssize_t>(sizeof(marker));
  const bool synced = wrote && ::fsync(descriptor) == 0;
  const bool closed = ::close(descriptor) == 0;
  const bool removed = ::unlink(probePath.c_str()) == 0;
  return wrote && synced && closed && removed;
}

bool MapTransferHttpServer::refreshStreamStorageCapability(
    bool requireWritable) {
  lockState();
  const std::function<bool()> probe = streamStorageProbe_;
  unlockState();
  const bool mounted = !probe || probe();
  const bool available =
      mounted && (requireWritable ? streamStoragePathWritable()
                                  : streamStoragePathAccessible());
  setStreamStorageAvailable(available);
  return available;
}

std::array<uint64_t, 4> MapTransferHttpServer::statusStorageRevision() const {
  StateGuard guard(*this);
  return {selectionHealth_.revision, libraryRevision_, streamStorageAvailable_,
          static_cast<uint64_t>(activationState_.status())};
}

bool MapTransferHttpServer::streamInstallSupported() const {
  lockState();
  const bool available = streamStorageAvailable_;
  const bool trusted = streamTrustStore_.size() > 0;
  const std::function<bool()> probe = streamStorageProbe_;
  unlockState();
  return firmware_metadata::hasImmutableGitIdentity() && available && trusted &&
         (!probe || probe()) &&
         streamStoragePathAccessible();
}

bool MapTransferHttpServer::setEnabled(bool enabled) {
  bool blocked = false;
  if (enabled) {
    StateGuard guard(*this);
    blocked = libraryShuttingDown_ || rollbackKind_ != RollbackKind::None ||
        pendingRendererAcknowledgement_ ||
        (libraryActionSubmittedLocked() && !libraryNeedsNextSlice_) ||
        (!libraryAction_.empty() && libraryAction_ != "refresh");
    if (!blocked) {
      discardIdleLibraryRefreshLocked("library_busy");
      // Wi-Fi and TLS need the memory of a parked check, so not on the next tick.
      dropLibraryFileCheckLocked();
    }
  }
  if (blocked) {
    setLastError("library_busy", "device map selection is still finishing; try again shortly");
    return false;
  }
  return transferServer_->setEnabled(enabled, enabled ? "map" : "");
}

void MapTransferHttpServer::setLastError(const std::string &code,
                                         const std::string &message) {
  transferServer_->setLastError(code, message);
}

void MapTransferHttpServer::process() {
  transferServer_->process();
  submitPendingRollback();
  submitPendingOperationTask();
  submitLibraryTask();
}

void MapTransferHttpServer::discardIdleLibraryRefreshLocked(const char *code) {
  if (libraryAction_ != "refresh" ||
      (libraryActionSubmittedLocked() && !libraryNeedsNextSlice_))
    return;
  if (!libraryRequestID_.empty()) {
    libraryCommandID_ = std::move(libraryRequestID_);
    libraryCommandError_ = code;
  }
  libraryAction_.clear();
  librarySession_.clear();
  libraryReceipt_.clear();
  libraryRequestID_.clear();
  libraryScan_.reset();
  libraryScanPolicyError_.clear();
  // Transfer mode only interrupts a refresh. Without the retry, a list that
  // was never read would stay unknown until the rider asks for it.
  libraryRefreshOwed_ = true;
  libraryNeedsNextSlice_ = false;
  if (!libraryFileCheckSubmitted_) librarySubmitted_ = false;
  ++libraryRevision_;
  libraryPageOffset_ = 0;
  operationStatusNotification_ = true;
}

// The card holds something the list may not show yet. There is one action slot,
// and a position check can wait in it for as long as a transfer runs. The
// refresh then stays owed: dropping it would hide an installed map, and the app
// would upload it again.
void MapTransferHttpServer::queueLibraryRefreshLocked() {
  if (libraryAction_.empty()) libraryAction_ = "refresh";
  else if (libraryAction_ != "refresh" || librarySubmitted_) libraryRefreshOwed_ = true;
}

void MapTransferHttpServer::beginShutdown() {
  StateGuard guard(*this);
  libraryShuttingDown_ = true;
  discardIdleLibraryRefreshLocked("library_shutdown");
}

bool MapTransferHttpServer::shutdownQuiescent() const {
  lockState();
  const bool quiet = !librarySubmitted_ && terminalOperationID_.empty() && operationQuery_.empty() &&
      !operationTaskSubmitted_ && !commitRecovery_.pending() && pendingCommitGrant_ == 0 && !deferredActivation_.pending() &&
      !activationState_.snapshot().running && !pendingRendererAcknowledgement_ &&
      pendingMapRoot_.empty() && rollbackKind_ == RollbackKind::None &&
      !(streamStatusActive_ &&
        (streamInstallState_.state == MapStreamInstallState::Receiving ||
         streamInstallState_.state == MapStreamInstallState::Finalizing));
  unlockState();
  return quiet;
}

bool MapTransferHttpServer::hasActiveSleepHoldWork() const {
  StateGuard guard(*this);
  const bool activeUserLibraryAction =
      !libraryAction_.empty() && libraryAction_ != "refresh" &&
      libraryAction_ != "suggest";
  return activeUserLibraryAction || !terminalOperationID_.empty() ||
         commitRecovery_.pending() || pendingCommitGrant_ != 0 ||
         deferredActivation_.pending() ||
         activationState_.snapshot().running ||
         pendingRendererAcknowledgement_ || !pendingMapRoot_.empty() ||
         rollbackKind_ != RollbackKind::None ||
         (streamStatusActive_ &&
          (streamInstallState_.state == MapStreamInstallState::Receiving ||
           streamInstallState_.state == MapStreamInstallState::Finalizing));
}

bool MapTransferHttpServer::requestMapLibrary(const std::string &action,
    const std::string &session, const std::string &receipt, const std::string &requestID) {
  if (!requestID.empty() && (requestID.size() != 32 || !std::all_of(requestID.begin(), requestID.end(),
      [](char c) { return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'); }))) return false;
  if (action != "refresh" && action != "select" && action != "remove" &&
      action != "auto" && action != "manual") return false;
  if ((action == "select" || action == "remove") &&
      (session.empty() || session.size() > 80 || receipt.size() != 64)) return false;
  const bool transferEnabled = transferServer_->isSessionEnabled();
  StateGuard guard(*this);
  const bool replacingPausedRefresh = action != "refresh" &&
      libraryAction_ == "refresh" && libraryNeedsNextSlice_;
  if (libraryShuttingDown_ || transferEnabled ||
      (libraryActionSubmittedLocked() && !replacingPausedRefresh) ||
      (!libraryAction_.empty() && libraryAction_ != "refresh") ||
      pendingCommitGrant_ != 0 || !activationState_.acceptsUploads() ||
      pendingRendererAcknowledgement_ || rollbackKind_ != RollbackKind::None) {
    if (!requestID.empty()) {
      libraryCommandID_ = requestID; libraryCommandError_ = "library_busy";
      ++libraryRevision_; libraryPageOffset_ = 0; operationStatusNotification_ = true;
    }
    return false;
  }
  if (replacingPausedRefresh) {
    libraryScan_.reset();
    libraryNeedsNextSlice_ = librarySubmitted_ = false;
  }
  if (libraryAction_ == "refresh" && !libraryRequestID_.empty() &&
      libraryRequestID_ != requestID) {
    libraryCommandID_ = std::move(libraryRequestID_);
    libraryCommandError_ = "library_busy";
    ++libraryRevision_; libraryPageOffset_ = 0; operationStatusNotification_ = true;
  }
  // An explicit refresh compares every map with the card again. The verdicts
  // stay on show until then, so nothing flickers when nothing changed.
  if (action == "refresh") {
    for (auto &map : libraryMaps_) map.filesChecked = false;
    dropLibraryFileCheckLocked();
  } else if (libraryAction_ == "refresh") {
    // This command takes the refresh's slot. Only a removal lists the card too.
    libraryRefreshOwed_ = true;
  }
  librarySelectionStarted_ = false;
  libraryAction_ = action; librarySession_ = session; libraryReceipt_ = receipt; libraryRequestID_ = requestID;
  libraryError_.clear(); libraryRejectedSessions_.clear(); libraryAutomaticBlockKnown_ = false; libraryCoverageKnown_ = false;
  libraryRetryAfterMs_ = 0; libraryRetryStreak_ = 0;
  return true;
}

namespace {
constexpr uint32_t kLibraryMaximumRetryMs = 300000U;
}

// Wrap-safe: a deadline is pending only inside its bounded future window.
bool MapTransferHttpServer::libraryRetryPending() {
  if (!libraryRetryAfterMs_) return false;
  const uint32_t remaining = libraryRetryAfterMs_ - millis();
  if (remaining && remaining <= kLibraryMaximumRetryMs) return true;
  libraryRetryAfterMs_ = 0;
  return false;
}

// Consecutive failures back off exponentially up to five minutes, so a refused
// owner or persistent allocation failure cannot cancel rendering every probe.
void MapTransferHttpServer::scheduleLibraryRetry(uint32_t baseMs) {
  const uint32_t shift = libraryRetryStreak_ < 4 ? libraryRetryStreak_ : 4;
  const uint64_t delay = std::min<uint64_t>(uint64_t(baseMs) << shift, kLibraryMaximumRetryMs);
  if (libraryRetryStreak_ < UINT8_MAX) ++libraryRetryStreak_;
  libraryRetryAfterMs_ = millis() + static_cast<uint32_t>(delay);
  if (!libraryRetryAfterMs_) libraryRetryAfterMs_ = 1;
}

bool MapTransferHttpServer::requestMapLibraryPage(size_t offset) {
  StateGuard guard(*this);
  if (!libraryKnown_ || libraryActionSubmittedLocked() || offset % 4 != 0 ||
      (offset != 0 && offset >= libraryMaps_.size())) return false;
  libraryPageOffset_ = offset;
  operationStatusNotification_ = true;
  return true;
}

std::string MapTransferHttpServer::mapLibraryJson(bool paged) const {
  StateGuard guard(*this);
  std::string json;
  json.reserve(8192);
  json = "{\"schemaVersion\":1,\"known\":" + std::string(libraryKnown_ ? "true" : "false") +
      ",\"automatic\":" + (libraryAutomatic_ && !libraryManualPending_ ? "true" : "false") +
      ",\"filesChecked\":" + (libraryKnown_ && !libraryFilesUncheckedLocked() ? "true" : "false") +
      ",\"busy\":" + (libraryActionSubmittedLocked() || !libraryAction_.empty() || pendingRendererAcknowledgement_ ? "true" : "false") +
      ",\"revision\":" + std::to_string(libraryRevision_) +
      ",\"error\":\"" + jsonEscape(libraryError_) + "\",\"selectedSessionID\":\"" +
      jsonEscape(selectionHealth_.state == "ready" ? selectionHealth_.sessionID : "") + "\",";
  const size_t offset = paged && libraryPageOffset_ < libraryMaps_.size() ? libraryPageOffset_ : 0;
  const size_t end = paged ? std::min(offset + 4, libraryMaps_.size()) : libraryMaps_.size();
  // Four-map BLE pages leave headroom for ordinary status even at a reduced
  // ATT MTU. HTTPS consumers receive the complete bounded inventory.
  json += "\"commandID\":\"" + jsonEscape(libraryCommandID_) + "\",\"commandError\":\"" +
      jsonEscape(libraryCommandError_) + "\",\"coverage\":{\"known\":" +
      (libraryCoverageKnown_ ? "true" : "false") + ",\"currentCovered\":" +
      (libraryCurrentCovered_ ? "true" : "false") + ",\"blockX\":" +
      std::to_string(int32_t(uint32_t(libraryAutomaticBlock_ >> 32))) + ",\"blockY\":" +
      std::to_string(int32_t(uint32_t(libraryAutomaticBlock_))) + ",\"selectedSessionID\":\"" +
      jsonEscape(libraryCoverageSelection_) + "\",\"suggestedSessionID\":\"" +
      jsonEscape(libraryCoveringSession_) + "\",\"boundsMask\":" + std::to_string(libraryCoverageBoundsMask_) +
      "},\"offset\":" + std::to_string(offset) + ",\"total\":" +
      std::to_string(libraryMaps_.size()) + ",\"maps\":[";
  bool comma = false;
  for (size_t index = offset; index < end; ++index) {
    const auto &map = libraryMaps_[index];
    if (comma) json += ',';
    comma = true;
    json += "{\"sessionID\":\"" + jsonEscape(map.sessionId) + "\",\"mapID\":\"" +
        jsonEscape(map.mapId) + "\",\"manifestReceipt\":\"" + map.manifestReceipt +
        "\",\"signedManifestReceipt\":\"" + map.signedManifestReceipt +
        "\",\"displayName\":\"" + jsonEscape(map.presentation.displayName) +
        "\",\"payloadBytes\":" + std::to_string(map.payloadBytes) +
        ",\"available\":" + (map.available ? "true" : "false");
    if (map.presentation.hasBoundsE7) {
      json += ",\"boundsE7\":[";
      for (size_t i = 0; i < 4; ++i) {
        if (i) json += ',';
        json += std::to_string(map.presentation.boundsE7[i]);
      }
      json += ']';
    }
    json += '}';
  }
  return json + "]}";
}

void MapTransferHttpServer::considerAutomaticMap(int32_t latitudeE7, int32_t longitudeE7, bool) {
  if (latitudeE7 < -850511287 || latitudeE7 > 850511287 ||
      longitudeE7 < -1800000000 || longitudeE7 > 1800000000) return;
  StateGuard guard(*this);
  if (!libraryKnown_ || !libraryAutomatic_ || libraryManualPending_ || libraryActionSubmittedLocked() ||
      !libraryAction_.empty() || pendingRendererAcknowledgement_ ||
      !activationState_.acceptsUploads() || rollbackKind_ != RollbackKind::None) return;
  const auto block = libraryPositionBlockKey(latitudeE7, longitudeE7);
  if (libraryRetryPending()) return;
  if (libraryAutomaticBlockKnown_ && libraryAutomaticBlock_ == block) return;
  const auto *best = coveringLibraryMap(libraryMaps_, "", latitudeE7, longitudeE7, libraryRejectedSessions_);
  if (best) {
    libraryLatitudeE7_ = latitudeE7; libraryLongitudeE7_ = longitudeE7;
    libraryAction_ = "automatic-select";
    librarySession_ = best->sessionId; libraryReceipt_ = best->manifestReceipt;
  }
}

void MapTransferHttpServer::considerMapSuggestion(int32_t latitudeE7, int32_t longitudeE7, bool) {
  if (latitudeE7 < -850511287 || latitudeE7 > 850511287 ||
      longitudeE7 < -1800000000 || longitudeE7 > 1800000000) return;
  StateGuard guard(*this);
  if (!libraryKnown_ || libraryManualPending_ || libraryActionSubmittedLocked() ||
      !libraryAction_.empty() || pendingRendererAcknowledgement_ ||
      !activationState_.acceptsUploads() || rollbackKind_ != RollbackKind::None ||
      libraryRetryPending()) return;
  const auto block = libraryPositionBlockKey(latitudeE7, longitudeE7);
  uint32_t boundsMask = 0;
  for (size_t i = 0; i < libraryMaps_.size() && i < 32; ++i) {
    if (libraryMaps_[i].contains(latitudeE7, longitudeE7)) boundsMask |= uint32_t(1) << i;
  }
  if (libraryCoverageKnown_ && libraryAutomaticBlockKnown_ && libraryAutomaticBlock_ == block &&
      libraryCoverageBoundsMask_ == boundsMask) return;
  libraryCoverageBoundsMask_ = boundsMask;
  libraryLatitudeE7_ = latitudeE7; libraryLongitudeE7_ = longitudeE7;
  libraryCoverageKnown_ = false;
  // Probe on the storage worker, including corridor holes, without moving the
  // canonical pointer. Only the rider's explicit Saved Maps action selects.
  libraryAction_ = "suggest";
}

bool MapTransferHttpServer::libraryFilesUncheckedLocked() const {
  return std::any_of(libraryMaps_.begin(), libraryMaps_.end(),
                     [](const InstalledMap &map) { return !map.filesChecked; });
}

// Frees the memory of both background checks. The size check starts its map
// over; the contents check keeps the files it has read.
void MapTransferHttpServer::releaseLibraryChecks() {
  libraryFileCheck_.reset();
  if (libraryContentsCheck_) libraryContentsCheck_->park();
}

// A submitted slice uses the checks without the lock, so it releases them
// itself before its next read.
void MapTransferHttpServer::dropLibraryFileCheckLocked() {
  if (librarySubmitted_) libraryFileCheckStale_ = true;
  else releaseLibraryChecks();
}

// The card may no longer hold this listed map as published.
void MapTransferHttpServer::recheckLibraryMapLocked(const std::string &session) {
  for (auto &map : libraryMaps_)
    if (map.sessionId == session) {
      map.filesChecked = false;
      map.contents = root_state::ContentsState::Settled;
    }
}

// The listed map that the renderer shows and the pointer names.
const InstalledMap *MapTransferHttpServer::shownLibraryMapLocked() const {
  if (selectionHealth_.state != "ready" || pendingRendererAcknowledgement_) return nullptr;
  const auto shown = std::find_if(libraryMaps_.begin(), libraryMaps_.end(),
      [this](const InstalledMap &map) { return map.root == selectionHealth_.root; });
  return shown == libraryMaps_.end() ? nullptr : &*shown;
}

// Its contents are read only after the sizes of every listed map are known.
bool MapTransferHttpServer::libraryContentsDueLocked() const {
  const auto *map = shownLibraryMapLocked();
  return map && map->filesChecked && map->contents == root_state::ContentsState::Pending;
}

// Also after a restart between the verdict and the switch back.
bool MapTransferHttpServer::libraryFallbackDueLocked() const {
  const auto *map = shownLibraryMapLocked();
  return map && map->contents == root_state::ContentsState::Damaged &&
      map->sessionId != libraryNoFallbackSession_;
}

// Work for the storage worker: a queued action first, then the payload files
// of listed maps that nobody has compared with their manifests yet, then the
// contents of the shown map if its selection left them unread.
bool MapTransferHttpServer::libraryWorkQueuedLocked() const {
  return !libraryShuttingDown_ && (!librarySubmitted_ || libraryNeedsNextSlice_) &&
      (!libraryAction_.empty() ||
       (libraryKnown_ && (libraryFilesUncheckedLocked() || libraryContentsDueLocked())));
}

void MapTransferHttpServer::submitLibraryTask() {
  if (transferServer_->isSessionEnabled()) {
    // Any transfer needs the memory, a firmware update too. The check starts
    // that map again later.
    StateGuard guard(*this);
    if (!librarySubmitted_) releaseLibraryChecks();
    return;
  }
  std::function<bool()> probe;
  {
    StateGuard guard(*this);
    if (libraryRefreshOwed_ && !libraryShuttingDown_ && libraryAction_.empty()) {
      libraryRefreshOwed_ = false;
      libraryAction_ = "refresh";
    }
    // Queued only when it can run: the library reports busy until it is done.
    if (libraryAction_.empty() && !librarySubmitted_ && !libraryShuttingDown_ &&
        libraryKnown_ && libraryFallbackDueLocked() && !libraryRetryPending())
      libraryAction_ = "fallback";
    if (!libraryWorkQueuedLocked()) return;
    probe = streamStorageProbe_;
  }
  // The probe names this boot's card. Storage pins its backend at startup and
  // never remounts, so a card that was missing or failed stays so until the
  // Bicino restarts. A card that only failed a write check (full or locked)
  // is still that card: it lists, and removal, the remedy for a full card,
  // runs. So the write check does not gate the library.
  const bool mounted = probe ? probe() : streamStorageAvailable_;
  StateGuard guard(*this);
  if (!libraryWorkQueuedLocked()) return;
  if (!mounted) {
    libraryScan_.reset(); releaseLibraryChecks(); libraryNeedsNextSlice_ = librarySubmitted_ = false;
    // Nothing can list, use or remove a map. Answer the queued action now: a
    // list that only reports busy never ends, hides the cause and holds back
    // the app's map prompts.
    libraryMaps_.clear(); libraryKnown_ = false; libraryError_ = "library_storage_unavailable";
    libraryRefreshOwed_ = false;
    if (!libraryRequestID_.empty()) {
      libraryCommandID_ = std::move(libraryRequestID_); libraryCommandError_ = libraryError_;
    }
    libraryAction_.clear(); librarySession_.clear(); libraryReceipt_.clear(); libraryRequestID_.clear();
    librarySelectionStarted_ = false;
    ++libraryRevision_; libraryPageOffset_ = 0; operationStatusNotification_ = true;
    return;
  }
  const bool checkFiles = libraryAction_.empty();
  // Suggestions only inspect the library. Like refresh, they can wait for
  // the first frame and need not supersede an in-flight camera update.
  const bool deferrable = checkFiles || libraryAction_ == "refresh" ||
                          libraryAction_ == "suggest";
  if (!libraryRetryPending() &&
      pendingCommitGrant_ == 0 && !operationTaskSubmitted_ && operationQuery_.empty() &&
      terminalOperationID_.empty() && !commitRecovery_.pending() &&
      !pendingRendererAcknowledgement_ && pendingMapRoot_.empty() &&
      activationState_.acceptsUploads() && rollbackKind_ == RollbackKind::None &&
      storageControlSubmit_ && operationOwner_) {
    if (!storageControlSubmit_(libraryTask, this, deferrable)) {
      // Do not let a deferred GPS probe hold the command slot. Coverage
      // remains unknown, so the next position tick can request it again.
      if (libraryAction_ == "suggest") libraryAction_.clear();
      return;
    }
    librarySubmitted_ = true;
    libraryFileCheckSubmitted_ = checkFiles;
    libraryNeedsNextSlice_ = false;
  }
}

void MapTransferHttpServer::libraryTask(void *context) {
  auto *server = static_cast<MapTransferHttpServer *>(context);
  bool issued = false;
  const auto result = server->operationOwner_->runMapActivation(ownedLibraryTask, context, "library", false, &issued);
  if (result != ESP_OK && (result != ESP_ERR_TIMEOUT || !issued)) {
    StateGuard guard(*server);
    if (server->libraryFileCheckSubmitted_) {
      // The list stands without this slice. An action queued meanwhile runs next.
      server->librarySubmitted_ = server->libraryFileCheckSubmitted_ = false;
      if (server->libraryAction_.empty()) server->scheduleLibraryRetry(30000U);
      return;
    }
    // The owner refused or could not allocate before running the task. Back off
    // instead of cancelling rendering on every five-second automatic probe, and
    // keep an internal inventory refresh queued for that later retry.
    const std::string failed = std::move(server->libraryAction_);
    const bool quiet = failed == "fallback" ||
                       ((failed == "automatic-select" || failed == "suggest") && server->libraryRequestID_.empty()) ||
                       (failed == "refresh" && server->libraryError_ == "library_owner");
    server->librarySubmitted_ = false;
    server->libraryNeedsNextSlice_ = false;
    server->libraryScan_.reset();
    server->libraryAction_ = failed == "refresh" ? "refresh" : "";
    server->librarySession_.clear(); server->libraryReceipt_.clear();
    server->librarySelectionStarted_ = false;
    server->scheduleLibraryRetry(30000U);
    if (quiet) return; // Inventory and outcome are unchanged: no revision churn.
    server->libraryError_ = "library_owner";
    if (!server->libraryRequestID_.empty()) {
      server->libraryCommandID_ = server->libraryRequestID_; server->libraryCommandError_ = "library_owner";
    }
    server->libraryRequestID_.clear(); ++server->libraryRevision_; server->libraryPageOffset_ = 0;
    server->operationStatusNotification_ = true;
  }
  // A timeout retains ownership until the internal callback actually returns.
}

void MapTransferHttpServer::ownedLibraryTask(void *context, const char *, bool) {
  auto *server = static_cast<MapTransferHttpServer *>(context);
  bool checkFiles, fallback;
  {
    StateGuard guard(*server);
    checkFiles = server->libraryFileCheckSubmitted_;
    fallback = server->libraryAction_ == "fallback";
  }
  if (checkFiles) server->executeLibraryFileCheck();
  else if (fallback) server->executeLibraryFallback();
  else server->executeLibraryTask();
}

namespace {
// Even without a map to draw, a slice ends soon: nearby searches use the same
// worker.
constexpr uint32_t kLibraryFileCheckSliceMs = 250U;
}

// Compares the listed maps with the card, one map after the other, and then
// reads the shown map in full if that is still owed. Neither holds back the
// list or a command. Writes only the saved index and that map's marker.
void MapTransferHttpServer::executeLibraryFileCheck() {
  const uint32_t startedAtMs = millis();
  const MapTransferInstaller::InventoryYield shouldYield = [this, startedAtMs] {
    if (millis() - startedAtMs >= kLibraryFileCheckSliceMs ||
        (inventoryYield_ && inventoryYield_()))
      return true;
    StateGuard guard(*this);
    return libraryShuttingDown_ || libraryFileCheckStale_ || !libraryAction_.empty();
  };
  bool failed = false;
  try {
    while (!shouldYield()) {
      if (!libraryFileCheck_) {
        std::string session;
        {
          StateGuard guard(*this);
          const auto next = std::find_if(libraryMaps_.begin(), libraryMaps_.end(),
              [](const InstalledMap &map) { return !map.filesChecked; });
          if (next != libraryMaps_.end()) session = next->sessionId;
        }
        if (session.empty()) {
          resumeLibraryContentsCheck(shouldYield);
          break;
        }
        libraryFileCheck_ = std::make_unique<MapTransferInstaller::LibraryFileCheck>();
        libraryFileCheck_->sessionId = std::move(session);
      }
      const auto status = installer_.resumeInstalledMapCheck(*libraryFileCheck_, shouldYield);
      if (status.code == "library_deferred") break;
      const auto check = std::move(libraryFileCheck_);
      finishLibraryFileCheck(check->sessionId, status.ok ? &check->map : nullptr);
    }
  } catch (...) {
    failed = true;
  }
  StateGuard guard(*this);
  if (failed || libraryFileCheckStale_) releaseLibraryChecks();
  if (failed && libraryAction_.empty()) scheduleLibraryRetry(5000U);
  librarySubmitted_ = libraryFileCheckSubmitted_ = libraryFileCheckStale_ = false;
}

void MapTransferHttpServer::resumeLibraryContentsCheck(
    const MapTransferInstaller::InventoryYield &shouldYield) {
  std::string session;
  {
    StateGuard guard(*this);
    if (libraryContentsDueLocked()) session = shownLibraryMapLocked()->sessionId;
  }
  if (session.empty()) return;
  if (!libraryContentsCheck_ || libraryContentsCheck_->sessionId != session) {
    libraryContentsCheck_ = std::make_unique<MapTransferInstaller::ContentsCheck>();
    libraryContentsCheck_->sessionId = session;
  }
  const auto status = installer_.resumeContentsCheck(*libraryContentsCheck_, shouldYield);
  if (status.code == "library_deferred") return;
  const bool damaged = status.ok && status.code == "library_contents_damaged";
  if (status.ok) libraryContentsCheck_.reset();
  {
    StateGuard guard(*this);
    if (!status.ok) {
      // No verdict. Compare the map with the card again before reading on.
      recheckLibraryMapLocked(session);
      if (libraryAction_.empty()) scheduleLibraryRetry(30000U);
      return;
    }
    libraryRetryStreak_ = 0;
    for (auto &map : libraryMaps_) {
      if (map.sessionId != session) continue;
      map.contents = damaged ? root_state::ContentsState::Damaged : root_state::ContentsState::Proven;
      if (damaged) map.available = false;
    }
    if (damaged) {
      libraryError_ = "library_integrity";
      ++libraryRevision_; libraryPageOffset_ = 0;
      libraryAutomaticBlockKnown_ = false; libraryCoverageKnown_ = false;
      operationStatusNotification_ = true;
    }
#if DEVICE_REMOTE_DEBUG
    Serial.printf("COLDLIBRARY contents damaged=%d t=%lu\n", damaged, (unsigned long)millis());
#endif
  }
  ui_scheduler::notify(ui_scheduler::WakeReason::Transfer);
}

// Shows the previous map again after the selected one turned out damaged. The
// renderer takes it over like any other library switch. Without an intact
// previous map the selection stays: blocks that fail their checksum are not
// drawn, which beats an empty screen.
void MapTransferHttpServer::executeLibraryFallback() {
  std::string code;
  try {
    std::string session;
    {
      StateGuard guard(*this);
      if (libraryFallbackDueLocked()) session = shownLibraryMapLocked()->sessionId;
      releaseLibraryChecks();
      libraryFileCheckStale_ = false;
    }
    InstallStatus result{false, "library_no_fallback", ""};
    ActiveMapSelection shown;
    if (!session.empty()) {
      installer_.clearStorageWriteFailure();
      result = installer_.leaveDamagedMap(session, shown);
      recordStorageWriteFailure(result.ok ? "library_selected" : result.code.c_str());
    }
    const bool contentsPending = result.ok &&
        installer_.contentsState(shown.root) == root_state::ContentsState::Pending;
    StateGuard guard(*this);
    if (result.ok) handOffLibrarySelectionLocked(shown, contentsPending, "");
    else if (result.code == "library_no_fallback" && !session.empty()) libraryNoFallbackSession_ = session;
    code = std::move(result.code);
  } catch (...) {
    // The pointer may have moved. The next attempt reports what it names.
    code = "library_memory";
  }
  StateGuard guard(*this);
  if (code == "library_memory") clearLibraryHandoffLocked();
  const bool settled = pendingRendererAcknowledgement_ || code == "library_no_fallback";
  libraryAction_.clear(); librarySubmitted_ = false;
  if (!settled) scheduleLibraryRetry(5000U);
  ++libraryRevision_; libraryPageOffset_ = 0; operationStatusNotification_ = true;
  ui_scheduler::notify(ui_scheduler::WakeReason::Transfer);
}

// Renderer acknowledgement is live selection evidence. Reusing a map never
// manufactures a new durable upload/installation result.
void MapTransferHttpServer::handOffLibrarySelectionLocked(
    const ActiveMapSelection &selected, bool contentsPending,
    const std::string &commandID) {
  activationState_.finish(ActivationStatus::Idle, "", "", "");
  activationState_.begin(selected.sessionId, 1);
  libraryNoFallbackSession_.clear();
  if (contentsPending) {
    for (auto &map : libraryMaps_)
      if (map.root == selected.root) map.contents = root_state::ContentsState::Pending;
  }
  pendingMapLibraryCommandID_ = commandID;
  pendingMapFromLibrary_ = true;
  pendingMapRoot_ = selected.root; pendingMapSessionId_ = selected.sessionId;
  pendingMapId_ = selected.mapId; pendingMapOperationID_.clear();
  pendingMapRootTaken_ = false; pendingRendererAcknowledgement_ = true;
  pendingRendererAutomaticExit_ = false;
}

// begin()/mailbox string copies can fail partway through. Release only this
// incomplete live handoff so the retained request can retry.
void MapTransferHttpServer::clearLibraryHandoffLocked() {
  activationState_.finish(ActivationStatus::Idle, "", "", "");
  pendingMapRoot_.clear(); pendingMapSessionId_.clear(); pendingMapId_.clear();
  pendingMapOperationID_.clear(); pendingMapLibraryCommandID_.clear(); pendingMapRootTaken_ = false;
  pendingRendererAcknowledgement_ = false; pendingMapFromLibrary_ = false;
}

// `found` is what the card holds for this listed map, or null when it is no
// installed map any more. Only a difference changes the published list.
void MapTransferHttpServer::finishLibraryFileCheck(const std::string &session,
                                                   InstalledMap *found) {
  std::vector<InstalledMap> maps;
  bool relisted = false;
  {
    StateGuard guard(*this);
    if (libraryFileCheckStale_) return;
    const auto listed = std::find_if(libraryMaps_.begin(), libraryMaps_.end(),
        [&](const InstalledMap &map) { return map.sessionId == session; });
    if (listed == libraryMaps_.end()) return;
    relisted = !found || !listed->sameInstallation(*found);
    const bool changed = relisted || listed->available != found->available;
    // The card stores only what is owed, not that this boot read it in full.
    if (!relisted && found->available && found->contents == root_state::ContentsState::Settled &&
        listed->contents == root_state::ContentsState::Proven)
      found->contents = root_state::ContentsState::Proven;
    if (!found) libraryMaps_.erase(listed);
    else *listed = std::move(*found);
    if (changed) {
      ++libraryRevision_; libraryPageOffset_ = 0;
      libraryAutomaticBlockKnown_ = false; libraryCoverageKnown_ = false;
    }
    if (changed || !libraryFilesUncheckedLocked()) {
      libraryRetryStreak_ = 0;
      operationStatusNotification_ = true;
#if DEVICE_REMOTE_DEBUG
      Serial.printf("COLDLIBRARY checked revision=%u complete=%d t=%lu\n", unsigned(libraryRevision_),
                    !libraryFilesUncheckedLocked(), (unsigned long)millis());
#endif
    }
    if (relisted) {
      // Memory can run out from here on. The list is published already, and
      // the next refresh writes an index that is not saved.
      libraryIndexSaved_ = false;
      maps = libraryMaps_;
    }
  }
  if (relisted) libraryIndexSaved_ = installer_.writeLibraryIndex(maps);
  ui_scheduler::notify(ui_scheduler::WakeReason::Transfer);
}

// The list this boot last published or, after a restart, the one the card
// saved. Both only spare reads: see MapTransferInstaller::LibraryScan.
std::vector<InstalledMap> MapTransferHttpServer::knownLibraryMaps(bool *saved) const {
  std::vector<InstalledMap> maps;
  {
    StateGuard guard(*this);
    if (libraryKnown_) return libraryMaps_;
  }
  const bool loaded = installer_.readLibraryIndex(maps);
  if (saved) *saved = loaded;
  return maps;
}

void MapTransferHttpServer::executeLibraryTask() try {
  std::string action, session, receipt, requestID;
  {
    StateGuard guard(*this);
    if (libraryShuttingDown_ && libraryAction_ == "refresh") {
      // A queued callback has reached its first safe checkpoint. There is
      // no storage work left for it to do once the old snapshot is retired.
      libraryNeedsNextSlice_ = true;
      discardIdleLibraryRefreshLocked("library_shutdown");
      return;
    }
    action = libraryAction_; session = librarySession_; receipt = libraryReceipt_; requestID = libraryRequestID_;
    // These read or change whole maps: a parked check would be outdated
    // afterwards, and hold a second manifest in memory meanwhile.
    if (action == "refresh" || action == "select" || action == "automatic-select" || action == "remove") {
      releaseLibraryChecks();
      libraryFileCheckStale_ = false;
    }
  }
#if DEVICE_REMOTE_DEBUG
  Serial.printf("COLDLIBRARY action=%s t=%lu\n", action.c_str(), (unsigned long)millis());
#endif
  const auto shouldYield = action == "refresh" ? firstViewYield_ : nullptr;
  const bool resumingInventory = action == "refresh" && libraryScan_;
  const auto deferRefresh = [this] {
    // Keep the queued action and its request ID. While there is a partial
    // scan, retain the library's admission fence so no map roots change
    // between slices. Publish only a completed scan.
    StateGuard guard(*this);
    libraryNeedsNextSlice_ = librarySubmitted_ = bool(libraryScan_);
    if (libraryShuttingDown_)
      discardIdleLibraryRefreshLocked("library_shutdown");
#if DEVICE_REMOTE_DEBUG
    Serial.printf("COLDLIBRARY deferred t=%lu\n", (unsigned long)millis());
#endif
  };
  if (shouldYield && shouldYield()) {
    deferRefresh();
    return;
  }
  InstallStatus result{true, "ok", ""};
  // Settle a journaled manual Use against the canonical pointer before anything
  // else. After its renderer ACK, rollback or a reboot this pins manual
  // selection only if that exact pointer survived; otherwise policy is unchanged.
  // A selection retried after allocation failure has not been acknowledged yet.
  std::string policyError = resumingInventory ? libraryScanPolicyError_ : std::string{};
  if (!resumingInventory && !librarySelectionStarted_) {
    const auto reconciled = installer_.reconcileManualSelectionIntent();
    if (!reconciled.ok) policyError = reconciled.code;
  }
  bool automatic = installer_.automaticMapSelection();
  bool currentCovers = false;
  if ((action == "automatic-select" || action == "suggest") && !librarySelectionStarted_) {
    ActiveMapSelection current;
    const auto active = installer_.readActiveMap(current);
    if (!active.ok && active.code != "active_missing") result = active;
    currentCovers = active.ok && installer_.mapRootHasBlock(current.root, libraryLatitudeE7_, libraryLongitudeE7_);
  }
  // A paused upload cannot force repeated probes when no switch is needed.
  if (result.ok && action != "refresh" && !currentCovers) {
    OperationStoreGuard guard(*this);
    struct Workspace {
      MapOperationStorage storage; operation::Store store;
      Workspace(const std::string &root, const std::string &device) : storage(root), store(storage, device) {}
    };
    const auto workspace = makeActivationWorkspace<Workspace>(storageRoot_, operationDeviceID_);
    auto &store = workspace->store;
    const auto restored = store.restore();
    // A card moved from another board keeps that board's ledger. None of its
    // operations can progress on this device, so they gate nothing here.
    const bool foreignLedger = restored == operation::Result::ForeignDevice;
    if (restored != operation::Result::Ok && !foreignLedger)
      result = {false, "library_operation_storage", ""};
    // Removal is the remedy for a full card, so a paused or rejected upload of
    // another map cannot block it. That upload's own root and committed
    // (accepted) activations still do; every other action keeps the full gate.
    const auto blocksRemoval = [&](const operation::Record &record) {
      return !record.identity.operation.empty() &&
          (record.phase == operation::Phase::Accepted ||
           ((record.phase == operation::Phase::Receiving || record.phase == operation::Phase::Prepared) &&
            record.identity.session == session));
    };
    if (result.ok && !foreignLedger && (action == "remove"
            ? std::any_of(store.records().begin(), store.records().end(), blocksRemoval)
            : store.hasUnresolvedOperation()))
      result = {false, "library_operation_pending", ""};
  }
  if (result.ok && (action == "auto" || action == "manual")) {
    automatic = action == "auto";
    // An explicit policy choice supersedes any unsettled manual-Use journal.
    if (!installer_.setAutomaticMapSelection(automatic) || !installer_.discardManualSelectionIntent())
      result = {false, "library_policy_write", ""};
  }
  bool selecting = (action == "select" || action == "automatic-select") && !currentCovers;
  if (result.ok && (action == "automatic-select" || action == "suggest") && !librarySelectionStarted_ && !currentCovers) {
    std::vector<InstalledMap> candidates;
    { StateGuard guard(*this); candidates = libraryMaps_; }
    candidates.erase(std::remove_if(candidates.begin(), candidates.end(), [&](const InstalledMap &map) {
      return std::find(libraryRejectedSessions_.begin(), libraryRejectedSessions_.end(), map.sessionId) != libraryRejectedSessions_.end() ||
          !installer_.installedMapCovers(map, libraryLatitudeE7_, libraryLongitudeE7_);
    }), candidates.end());
    const auto *candidate = coveringLibraryMap(candidates, "", libraryLatitudeE7_, libraryLongitudeE7_);
    if (candidate) { session = candidate->sessionId; receipt = candidate->manifestReceipt; }
    else selecting = false;
  }
  // Use journals its exact target before the pointer can move. If the journal
  // cannot be written, nothing is selected and the automatic policy is intact.
  if (result.ok && action == "select" &&
      !installer_.writeManualSelectionIntent(session, "/VECTMAP/.maps/" + session, receipt))
    result = {false, "library_policy_write", ""};
  // Settle before Use moves the pointer and before Refresh lists the library,
  // so a finished map whose consumed marker failed is listed again and is
  // settled before a Use can push it out of the pointer. Outside the pointer
  // its marker is pending work that refuses uploads and that boot selects, so
  // while the previous map's cleanup keeps failing, a switch to any other map
  // moves nothing and fails with stream_settle_previous; the next attempt
  // retries the cleanup. A Use of the selected map writes nothing, and a
  // switch back to the previous map keeps both maps in the pointer, so neither
  // is refused; switching back also lets uploads resume. A failed selected map
  // stays in the pointer as the previous map, and Refresh lists the library
  // whatever the result. A selection retried after allocation failure may
  // already have moved the pointer, so it still hands that map to the renderer.
  if (result.ok && (selecting || (action == "refresh" && !resumingInventory))) {
    auto settled = installer_.settleSelectionStreamMaps();
    if (selecting && !librarySelectionStarted_ && settled.code == "stream_settle_previous") {
      ActiveMapSelection current;
      const std::string targetRoot = std::string("/VECTMAP/.maps/") + session;
      const bool keepsPointerMaps = installer_.readActiveMap(current).ok &&
          (current.root == targetRoot || current.previousRoot == targetRoot);
      if (!keepsPointerMaps) result = std::move(settled);
    }
  }
  ActiveMapSelection selected;
  if (result.ok && selecting) {
    // Persist the chosen identity in RAM before any pointer write. A retry
    // after allocation failure must hand this exact map to the renderer,
    // even if automatic selection now sees its already-updated pointer.
    bool contentsProven = false;
    { StateGuard guard(*this);
      librarySession_ = session; libraryReceipt_ = receipt; librarySelectionStarted_ = true;
      contentsProven = std::any_of(libraryMaps_.begin(), libraryMaps_.end(), [&](const InstalledMap &map) {
        return map.sessionId == session && map.manifestReceipt == receipt &&
            map.contents == root_state::ContentsState::Proven;
      });
    }
    installer_.clearStorageWriteFailure();
    // A second SD read can fail after the pointer has already moved. Hand
    // the installer-verified selection directly to the renderer instead.
    result = installer_.selectInstalledMap(session, receipt, contentsProven, &selected);
    // Use reconciles a pointer that was written although the write reported
    // failure, so record the step even when the selection completed. A plain
    // C string: building a std::string here could fail a completed Use.
    recordStorageWriteFailure(result.ok ? "library_selected" : result.code.c_str());
  }
  // A refused or failed Use left (or recovery restored) the previous pointer,
  // so settling its journal now drops it without touching automatic mode.
  if (!result.ok && action == "select") {
    const auto settled = installer_.reconcileManualSelectionIntent();
    if (!settled.ok && policyError.empty()) policyError = settled.code;
  }
  if (result.ok && action == "remove") {
    // A map kept for recovery can go once the renderer shows the selected map.
    std::string shownRoot;
    { StateGuard guard(*this);
      if (selectionHealth_.root == "/VECTMAP/.maps/" + session)
        result = {false, "library_in_use", "live renderer still uses this map"};
      else if (selectionHealth_.state == "ready" && !pendingRendererAcknowledgement_)
        shownRoot = selectionHealth_.root;
    }
    if (result.ok) {
      installer_.clearStorageWriteFailure();
      result = installer_.removeInstalledMap(session, receipt, shownRoot);
      recordStorageWriteFailure(result.ok ? "library_removed" : result.code.c_str());
    }
  }
  std::vector<InstalledMap> maps, known;
  InstallStatus inventory{true, "ok", ""};
  if (action == "refresh") {
    if (shouldYield && shouldYield()) {
      deferRefresh();
      return;
    }
    if (!libraryScan_) {
#if DEVICE_REMOTE_DEBUG
      Serial.printf("COLDLIBRARY prune t=%lu\n", (unsigned long)millis());
#endif
      installer_.pruneObsoleteInstalledMaps("", shouldYield);
      if (shouldYield && shouldYield()) {
        deferRefresh();
        return;
      }
#if DEVICE_REMOTE_DEBUG
      Serial.printf("COLDLIBRARY inventory action=%s t=%lu\n", action.c_str(),
                    (unsigned long)millis());
#endif
      libraryScan_ = std::make_unique<MapTransferInstaller::LibraryScan>();
      libraryScan_->known = knownLibraryMaps(&libraryIndexSaved_);
      libraryScanPolicyError_ = policyError;
      StateGuard guard(*this);
      libraryRefreshOwed_ = false; // Everything owed so far is on the card already.
    }
    inventory = installer_.resumeMapLibrary(*libraryScan_, inventoryYield_);
    if (inventory.code == "library_deferred") {
      deferRefresh();
      return;
    }
    maps = std::move(libraryScan_->maps);
    known = std::move(libraryScan_->known);
    libraryScan_.reset();
  } else if (action == "remove") {
    known = knownLibraryMaps(&libraryIndexSaved_);
    inventory = installer_.readMapLibrary(maps, known);
  } else { StateGuard guard(*this); maps = libraryMaps_; }
  // Save before publishing, so a restart lists what the app was shown. A write
  // that fails costs the next restart time, never a wrong list.
  if ((action == "refresh" || action == "remove") && inventory.ok &&
      (!libraryIndexSaved_ || !std::equal(maps.begin(), maps.end(), known.begin(), known.end(),
          [](const InstalledMap &a, const InstalledMap &b) { return a.sameInstallation(b); })))
    libraryIndexSaved_ = installer_.writeLibraryIndex(maps);
  const bool changed = result.ok && selecting;
  const bool contentsPending = changed &&
      installer_.contentsState(selected.root) == root_state::ContentsState::Pending;
  const bool manualPending = installer_.manualSelectionIntentPending();
  {
    StateGuard guard(*this);
    libraryMaps_ = std::move(maps); libraryKnown_ = inventory.ok; libraryPageOffset_ = 0;
    libraryAutomatic_ = automatic; libraryManualPending_ = manualPending;
    if (action == "suggest") {
      libraryCoverageKnown_ = result.ok;
      libraryCurrentCovered_ = currentCovers;
      libraryCoveringSession_ = result.ok && !currentCovers ? session : "";
      libraryCoverageSelection_ = selectionHealth_.state == "ready" ? selectionHealth_.sessionID : "";
    }
    if (action == "refresh") { libraryAutomaticBlockKnown_ = false; libraryCoverageKnown_ = false; }
    if (action == "remove" && inventory.ok) libraryRefreshOwed_ = false;
    const std::string previousError = libraryError_;
    if (!result.ok) libraryError_ = result.code;
    else if (!inventory.ok) libraryError_ = inventory.code;
    else if (!policyError.empty()) libraryError_ = policyError;
    // A settled manual-Use journal clears its own pending policy error.
    else if (action != "refresh" || (libraryError_ == "library_policy_write" && !manualPending))
      libraryError_.clear();
    const bool invalidCandidate = result.code == "library_integrity" || result.code == "library_file" ||
        result.code == "library_manifest" || result.code == "library_receipt" ||
        result.code == "library_missing" || result.code == "library_identity" || result.code == "library_uncommitted" ||
        result.code.compare(0, 6, "label_") == 0;
    // The card contradicted the list. Read that map again in the background.
    if (invalidCandidate) recheckLibraryMapLocked(session);
    if (!result.ok && action == "automatic-select" && librarySelectionStarted_ && invalidCandidate &&
        libraryRejectedSessions_.size() < kMaximumLibraryMaps) libraryRejectedSessions_.push_back(session);
    const bool transientProbeFailure = (action == "automatic-select" || action == "suggest") && !result.ok && !invalidCandidate;
    if ((action == "automatic-select" || action == "suggest") && result.ok) {
      libraryAutomaticBlock_ = libraryPositionBlockKey(libraryLatitudeE7_, libraryLongitudeE7_);
      libraryAutomaticBlockKnown_ = true;
    }
    if (transientProbeFailure) scheduleLibraryRetry(30000U);
    else if (result.ok && inventory.ok) libraryRetryStreak_ = 0;
    if (changed) handOffLibrarySelectionLocked(selected, contentsPending, requestID);
    // A successful Use is pinned by its durable journal until the renderer ACK
    // settles it; a later policy-file retry is not this command's outcome.
    if (!requestID.empty()) {
      libraryCommandID_ = std::move(requestID);
      libraryCommandError_ = !result.ok ? result.code : "";
    }
    libraryAction_.clear(); librarySession_.clear(); libraryReceipt_.clear(); libraryRequestID_.clear(); librarySelectionStarted_ = false;
    librarySubmitted_ = false;
    libraryNeedsNextSlice_ = false;
    // A repeated transient probe failure changes neither inventory nor error:
    // do not make the phone reassemble its pages for it.
    const bool unchanged = transientProbeFailure && previousError == libraryError_;
    if ((action != "automatic-select" || changed || !result.ok) && !unchanged) {
      ++libraryRevision_; libraryPageOffset_ = 0;
    }
    operationStatusNotification_ = true; // Close any busy snapshot observed during this block's one probe.
  }
#if DEVICE_REMOTE_DEBUG
  Serial.printf("COLDLIBRARY %s t=%lu\n", action == "refresh" ? "listed" : "done",
                (unsigned long)millis());
#endif
  ui_scheduler::notify(ui_scheduler::WakeReason::Transfer);
} catch (const std::bad_alloc &) {
  recoverLibraryTask("library_memory");
} catch (...) {
  recoverLibraryTask("library_error");
}

void MapTransferHttpServer::recoverLibraryTask(const char *code) {
  StateGuard guard(*this);
  libraryKnown_ = false; libraryError_ = code;
  if (librarySelectionStarted_) clearLibraryHandoffLocked();
  // Selection may already have reached durable storage. Retain its identity
  // and retry the handoff after memory recovers instead of stranding a pointer
  // that the renderer has never been asked to load.
  if (libraryAction_ != "select" && libraryAction_ != "automatic-select") {
    if (!libraryRequestID_.empty()) {
      libraryCommandID_ = std::move(libraryRequestID_); libraryCommandError_ = code;
    }
    libraryRequestID_.clear(); libraryAction_ = "refresh";
  }
  libraryScan_.reset(); releaseLibraryChecks();
  libraryNeedsNextSlice_ = librarySubmitted_ = false;
  scheduleLibraryRetry(5000U);
  ++libraryRevision_; libraryPageOffset_ = 0; operationStatusNotification_ = true;
}

void MapTransferHttpServer::releaseCommitGrant() {
  lockState();
  const auto grant = pendingCommitGrant_;
  pendingCommitGrant_ = 0;
  commitRecovery_ = {};
  unlockState();
  if (grant != 0)
    transferServer_->endAuthorizedCommit(grant);
}

void MapTransferHttpServer::submitPendingRollback() {
  lockState();
  if (rollbackKind_ != RollbackKind::None && !rollbackSubmitted_ &&
      storageControlSubmit_ != nullptr)
    rollbackSubmitted_ = storageControlSubmit_(rollbackTask, this, false);
  unlockState();
}

void MapTransferHttpServer::setOperationOwner(firmware_update::DeviceOperationOwner *owner) {
  operationOwner_ = owner;
  // Verified storage progress keeps a long map command's caller waiting.
  if (owner != nullptr) owner->setMapActivationProgress(&storageProgressSequence_);
}

void MapTransferHttpServer::setOperationDeviceID(const std::string &device) {
  // Called once after ownership initialization, before request admission.
  StateGuard guard(*this);
  operationDeviceID_ = device;
  if (operationAdmission_.epoch().empty()) {
    uint8_t random[16]; esp_fill_random(random,sizeof(random));
    constexpr char hex[]="0123456789abcdef";
    std::string epoch; epoch.reserve(32);
    for (uint8_t byte : random) { epoch+=hex[byte>>4]; epoch+=hex[byte&15]; }
    operationAdmission_=operation::AdmissionFence(std::move(epoch));
  }
  installer_.setOperationDeviceID(device);
}

bool MapTransferHttpServer::observeOperationRevision(uint64_t revision) const {
  StateGuard guard(*this); return operationAdmission_.observe(revision);
}
bool MapTransferHttpServer::permitsOperationAdmission(const std::string &epoch,uint64_t revision) const {
  StateGuard guard(*this); return operationAdmission_.permits(epoch,revision);
}
bool MapTransferHttpServer::operationsSupported() const {
  StateGuard guard(*this);
  const bool supported = MAP_OPERATIONS_V1_ENABLED &&
      operationDeviceID_.size() == 32 && streamStorageAvailable_;
  return supported;
}

std::string MapTransferHttpServer::readOperationStatus(const std::string &id) const {
  OperationStoreGuard operationStoreGuard(*this);
  MapOperationStorage storage(storageRoot_);
  operation::Store store(storage, operationDeviceID_);
  operation::Record record;
  const auto restored = store.restore();
  const bool observed=restored==operation::Result::Ok && observeOperationRevision(store.admissionRevision());
  if (observed &&
      store.queryID(id,record) == operation::Result::Ok)
    return operationReceiptJson(record);
  return "{\"schemaVersion\":1,\"deviceID\":\"" + operationDeviceID_ +
      "\",\"operationID\":\"" + id + "\",\"status\":\"" +
      (observed ? "result_unavailable" : "storage_unavailable") + "\"}";
}

bool MapTransferHttpServer::requestOperationStatus(const std::string &id) {
  if (!operationsSupported() || id.size()!=32 ||
      !std::all_of(id.begin(),id.end(),[](char c) { return (c>='0' && c<='9') || (c>='a' && c<='f'); }))
    return false;
  StateGuard guard(*this);
  if (!operationQuery_.empty() || operationTaskSubmitted_) { return false; }
  operationQuery_ = id;
  // Never answer a new query with an earlier operation's cached receipt.
  operationStatus_.clear();
  return true;
}
std::string MapTransferHttpServer::operationStatusJson() const {
  StateGuard guard(*this); const auto result=operationStatus_; return result;
}
bool MapTransferHttpServer::takeOperationStatusNotification() {
  StateGuard guard(*this); const bool result=operationStatusNotification_;
  operationStatusNotification_=false; return result;
}
void MapTransferHttpServer::submitPendingOperationTask() {
  lockState();
  if ((!operationQuery_.empty() || !terminalOperationID_.empty() ||
       (commitRecovery_.armed && commitRecoveryDue())) &&
      !operationTaskSubmitted_ && storageControlSubmit_ != nullptr)
    operationTaskSubmitted_ = storageControlSubmit_(operationTask, this, false);
  unlockState();
}
void MapTransferHttpServer::operationTask(void *context) {
  static_cast<MapTransferHttpServer *>(context)->executeOperationTask();
}
void MapTransferHttpServer::executeOperationTask() try {
  CommitRecovery recovery;
  std::string terminal, session, map, query;
  bool automaticExit = false, failed = false, recoveryDue = false;
  {
    StateGuard guard(*this);
    recovery = commitRecovery_;
    recoveryDue = recovery.armed && commitRecoveryDue();
    terminal = terminalOperationID_;
    session = terminalSessionID_;
    map = terminalMapID_;
    automaticExit = terminalAutomaticExit_;
    failed = terminalFailed_;
    query = operationQuery_;
  }
  auto recoveryResult = CommitRecoveryResult::Failed;
  if (recoveryDue) {
    try {
      recoveryResult = recoverCommitDisposition(recovery);
    } catch (const std::bad_alloc &) {
      // Spend the attempt and back off, as an owner attempt that unwinds
      // does, rather than rereading the map next pass while memory is short.
      // The unwound attempt has already released its activation state.
      recoveryResult = CommitRecoveryResult::Failed;
    }
  }
  const bool recoveryCompleted = recoveryResult == CommitRecoveryResult::Completed;
  bool completed=terminal.empty();
  std::string body;
  if (!terminal.empty()) {
    OperationStoreGuard operationStoreGuard(*this);
    MapOperationStorage storage(storageRoot_);
    operation::Store store(storage,operationDeviceID_);
    operation::Record record;
    ActiveMapSelection selected;
    const bool restored=store.restore()==operation::Result::Ok &&
        observeOperationRevision(store.admissionRevision());
    bool found=restored && store.queryID(terminal,record)==operation::Result::Ok;
    if (restored && !found) {
      for (const auto &retained : store.records()) {
        if (retained.identity.operation==terminal && retained.acknowledged &&
            (retained.phase==operation::Phase::Installed || retained.phase==operation::Phase::Failed)) {
          record=retained; found=true; break;
        }
      }
    }
    if (found &&
        (failed || (installer_.readActiveMap(selected).ok && selected.sessionId==session &&
        selected.mapId==map && selected.manifestReceipt==record.identity.manifest &&
        selected.signedManifestReceipt==record.identity.signedManifest))) {
      const auto result=record.acknowledged ? operation::Result::Replay :
          (failed ? store.fail(record.identity) : store.rendererAcknowledged(record.identity,
          selected.manifestReceipt,selected.signedManifestReceipt));
      completed=result==operation::Result::Ok || result==operation::Result::Replay;
      if (completed) completed=observeOperationRevision(store.admissionRevision());
      if (completed && !failed && result==operation::Result::Ok) transferServer_->sampleResources("map_terminal");
      if (completed) {
        const auto cleanup = installer_.finalizeOperation(session,terminal);
        completed = cleanup.ok;
        bool report = false;
        if (!completed) {
          // Storage retries run back to back and each report pushes a full
          // status stream, so after the first failure report at most one
          // change per interval. A refused exit replaces the device's error
          // with commit_in_progress; compare with what it reports now.
          constexpr uint32_t kCleanupReportIntervalMs = 5000;
          const uint32_t now = millis();
          bool first = false, due = false;
          {
            StateGuard guard(*this);
            first = !terminalCleanupReported_;
            due = first || now - terminalCleanupReportedAtMs_ >= kCleanupReportIntervalMs;
          }
          report = first || (due && transferServer_->status().lastErrorCode != cleanup.code);
          if (report) {
            StateGuard guard(*this);
            terminalCleanupReported_ = true;
            terminalCleanupReportedAtMs_ = now;
          }
        }
        // Installed precedes cleanup. Retain its real failure instead of only
        // commit_in_progress.
        if (report) {
          rememberOwnerRecovery(cleanup.code.c_str());
          setLastError(cleanup.code,cleanup.message);
        }
      }
      if (completed && store.queryID(terminal,record)==operation::Result::Ok)
        body=operationReceiptJson(record);
    }
  }
  if (!query.empty()) body=readOperationStatus(query);
  lockState();
  if (!body.empty()) { operationStatus_=std::move(body); operationStatusNotification_=true; }
  if (!query.empty() && operationQuery_==query) operationQuery_.clear();
  if (recoveryCompleted && commitRecovery_.identity == recovery.identity)
    commitRecovery_ = {};
  else if (recoveryDue && commitRecovery_.armed && commitRecovery_.identity == recovery.identity) {
    if (recoveryResult == CommitRecoveryResult::Deferred) deferCommitRecoveryRetry();
    else scheduleCommitRecoveryRetry();
  }
  operationTaskSubmitted_=false;
  unlockState();
  if (completed && !terminal.empty()) {
    finishActivation(failed ? ActivationStatus::Failed : ActivationStatus::Installed,map,failed ? "renderer_reload" : "","");
    {
      StateGuard guard(*this);
      terminalOperationID_.clear(); terminalSessionID_.clear(); terminalMapID_.clear();
      terminalCleanupReported_ = false;
    }
    releaseCommitGrant();
    if (automaticExit) requestAutomaticExit();
  }
  // Failed persistence leaves activation pending and retains the grant. A
  // subsequent storage-control pass may recover an ambiguous accepted write.
  ui_scheduler::notify(ui_scheduler::WakeReason::Transfer);
}
 catch (const std::bad_alloc &) {
  // Preserve disposition and retry after memory pressure; never strand a mutex.
  { StateGuard guard(*this); operationTaskSubmitted_ = false; }
  ui_scheduler::notify(ui_scheduler::WakeReason::Transfer);
}

void MapTransferHttpServer::armCommitRecovery(
    const device_transfer::HttpRequest &request) {
  StateGuard guard(*this);
  if (commitRecovery_.pending() && !commitRecovery_.responseCompleted &&
      commitRecovery_.response.matches(request.transferGeneration, request.method,
                                      request.path, request.requestSequence)) {
    commitRecovery_.responseCompleted = true;
    const bool deferredOwnsDispatch = deferredActivation_.pending() &&
        deferredActivation_.response.matches(request.transferGeneration, request.method,
                                            request.path, request.requestSequence);
    // A duplicate response callback must not race the internal activation owner.
    if (!deferredOwnsDispatch) commitRecovery_.armed = true;
    ui_scheduler::notify(ui_scheduler::WakeReason::Transfer);
  }
}

namespace {
// Accepted work gets this many activation attempts, then resolves as failed.
constexpr uint8_t kCommitRecoveryAttempts = 3;
constexpr uint32_t kCommitRecoveryBackoffMs = 5000U;
constexpr uint32_t kCommitRecoveryMaximumBackoffMs = 60000U;
// A running attempt whose storage progress has not moved for this long is
// gone, as for the internal owner's own activation deadline.
constexpr uint32_t kCommitRecoveryStalledMs = 600000U;
} // namespace

// Each failed attempt waits longer (5, 10, 20 s, up to a minute) before the
// storage worker retries, instead of rereading a large map back to back.
void MapTransferHttpServer::scheduleCommitRecoveryRetry() {
  if (commitRecovery_.failures < UINT8_MAX) ++commitRecovery_.failures;
  commitRecovery_.waiting = false;
  const uint32_t shift = commitRecovery_.failures - 1U < 4U ? commitRecovery_.failures - 1U : 4U;
  const uint32_t delay = std::min<uint32_t>(kCommitRecoveryBackoffMs << shift,
                                            kCommitRecoveryMaximumBackoffMs);
  commitRecovery_.retryAfterMs = millis() + delay;
  if (!commitRecovery_.retryAfterMs) commitRecovery_.retryAfterMs = 1;
}

// Waiting for this session's running attempt is not a failed attempt: check
// again after the first interval without spending one. If that attempt fails,
// it re-arms with its own backoff. The wait restarts whenever storage
// progress moves; recoverCommitDisposition stops waiting once it has not.
void MapTransferHttpServer::deferCommitRecoveryRetry() {
  const uint32_t now = millis();
  const uint32_t progress = storageProgressSequence();
  if (!commitRecovery_.waiting || progress != commitRecovery_.waitingProgress) {
    commitRecovery_.waiting = true;
    commitRecovery_.waitingProgress = progress;
    commitRecovery_.waitingSinceMs = now;
  }
  commitRecovery_.retryAfterMs = now + kCommitRecoveryBackoffMs;
  if (!commitRecovery_.retryAfterMs) commitRecovery_.retryAfterMs = 1;
}

// Wrap-safe: a deadline is pending only inside its bounded future window.
bool MapTransferHttpServer::commitRecoveryDue() const {
  if (!commitRecovery_.retryAfterMs) return true;
  const uint32_t remaining = commitRecovery_.retryAfterMs - millis();
  return !remaining || remaining > kCommitRecoveryMaximumBackoffMs;
}

void MapTransferHttpServer::retryAcceptedActivation(const std::string &sessionId) {
  StateGuard guard(*this);
  if (commitRecovery_.pending() && commitRecovery_.identity.session == sessionId &&
      !pendingRendererAcknowledgement_) {
    // Allocation-free: the identity was reserved before granting authority.
    // Called only after the actual activation body has returned/unwound, never
    // merely because dispatch timed out while its owner might still be writing.
    commitRecovery_.responseCompleted = true;
    commitRecovery_.armed = true;
    scheduleCommitRecoveryRetry();
    ui_scheduler::notify(ui_scheduler::WakeReason::Transfer);
  }
}

MapTransferHttpServer::CommitRecoveryResult
MapTransferHttpServer::recoverCommitDisposition(const CommitRecovery &recovery) {
  // This session's attempt on the internal owner, or its renderer handoff,
  // still owns the map metadata. Neither activate nor dispose beside it while
  // its storage progress moves. A running state without progress for the
  // owner's own deadline belongs to no attempt: the retry then takes it over,
  // so the attempt limit still ends the work.
  bool stalled = false;
  {
    StateGuard guard(*this);
    if (activationState_.runningFor(recovery.identity.session)) {
      stalled = recovery.waiting &&
                storageProgressSequence() == recovery.waitingProgress &&
                millis() - recovery.waitingSinceMs >= kCommitRecoveryStalledMs;
      if (!stalled) return CommitRecoveryResult::Deferred;
    }
  }
  // ENOENT on an absent card must not be mistaken for verified cleanup.
  if (!refreshStreamStorageCapability(true)) return CommitRecoveryResult::Failed;
  const auto &identity = recovery.identity;
  OperationStoreGuard operationStoreGuard(*this);
  MapOperationStorage storage(storageRoot_);
  operation::Store store(storage, operationDeviceID_);
  operation::Record record;
  bool accepted = identity.operation.empty(); // Legacy grant is the authority.
  bool hasRecord = false;
  if (!identity.operation.empty()) {
    if (store.restore() != operation::Result::Ok ||
        !observeOperationRevision(store.admissionRevision()))
      return CommitRecoveryResult::Failed;
    const auto result = store.query(identity, record);
    if (result != operation::Result::Ok && result != operation::Result::Unavailable)
      return CommitRecoveryResult::Failed;
    hasRecord = result == operation::Result::Ok;
    accepted = hasRecord && (record.phase == operation::Phase::Accepted ||
                             record.phase == operation::Phase::Installed);
  }
  if (accepted && !identity.operation.empty()) {
    // Accepted precedes every boot-eligible mutation. A crash before promotion
    // leaves only .operation-prepared; finish that same granted transaction.
    const auto promoted=installer_.promotePreparedOperation(identity.session,identity.operation);
    if (!promoted.ok && promoted.code!="stream_ready_invalid" &&
        promoted.code!="stream_manifest_receipt" && promoted.code!="stream_installed_receipt")
      return CommitRecoveryResult::Failed;
  }
  ReadyStreamMap ready;
  const bool readyMatches = installer_.readReadyStreamMap(identity.session, ready).ok &&
      ready.operationID == identity.operation && ready.mapId == identity.map &&
      ready.manifestReceipt == identity.manifest &&
      ready.signedManifestReceipt == identity.signedManifest;
  // After the last allowed attempt the accepted work fails, so the phone can
  // retry, instead of rereading the map forever.
  bool exhausted = recovery.failures >= kCommitRecoveryAttempts;
  InstallStatus disposed{true, "", ""};
  if (!accepted || !readyMatches || exhausted) {
    // No pointer mutation was issued by the upload finalizer. Discard checks both
    // active and rollback roots and fails closed on unreadable selection metadata.
    // Cleanup precedes a failed receipt so reboot cannot reactivate a ready root.
    disposed = installer_.discardUnselectedStreamMap(identity.session);
    if (!disposed.ok && disposed.code == "stream_discard_active") {
      // A root that is still selected is never deleted. A completed version
      // that this attempt reused is kept and only the attempt fails. A new
      // version that the pointer already names keeps retrying activation:
      // its renderer handoff is the only way to finish it. Legacy work has
      // no receipt to hold, so its attempt fails either way.
      const auto kept = installer_.keepSelectedStreamMap(identity.session);
      if (kept.ok || identity.operation.empty()) disposed = {true, "library_kept", ""};
      else if (accepted && readyMatches) exhausted = false;
    }
  }
  if (accepted && readyMatches && !exhausted) {
    // This is the same serialized storage owner used by rollback and receipt
    // writes. Hand off to the renderer only after exact ready identity agrees.
    {
      StateGuard guard(*this);
      auto begun = activationState_.begin(identity.session, 3);
      if (begun == ActivationBeginResult::AlreadyInstalled && !identity.operation.empty()) {
        // As in beginDeferredActivation: the same content under a new
        // operation is a new installation; earlier renderer success cannot
        // complete its receipt. Legacy work keeps that success.
        activationState_.finish(ActivationStatus::Prepared, "", "", "");
        begun = activationState_.begin(identity.session, 3);
      }
      if (begun == ActivationBeginResult::AlreadyRunning && !stalled)
        return CommitRecoveryResult::Deferred;
      if (begun == ActivationBeginResult::Busy) return CommitRecoveryResult::Failed;
      // Report the activation step, as the first attempt does, not step 1.
      activationState_.updateProgress({3, 3, 0, 1});
      streamStatusActive_ = false;
    }
    try {
      return runStreamActivationTask(identity.session, false)
                 ? CommitRecoveryResult::Completed
                 : CommitRecoveryResult::Failed;
    } catch (const std::bad_alloc &) {
      finishUnwoundActivation(identity.session);
      throw;
    }
  }
  if (!disposed.ok) return CommitRecoveryResult::Failed;
  if (hasRecord && record.phase != operation::Phase::Failed &&
      record.phase != operation::Phase::Cancelled) {
    const auto result = store.fail(identity);
    if (result != operation::Result::Ok && result != operation::Result::Replay)
      return CommitRecoveryResult::Failed;
    if (!observeOperationRevision(store.admissionRevision()))
      return CommitRecoveryResult::Failed;
  }
  {
    StateGuard guard(*this);
    streamStatusActive_ = false;
  }
  if (exhausted)
    finishActivation(ActivationStatus::Failed, identity.map, "activation_retry_limit",
                     "map activation kept failing; upload the map again");
  else
    finishActivation(ActivationStatus::Failed, identity.map, "stream_finalization",
                     "map finalization failed; unselected staging was removed");
  releaseCommitGrant();
  return CommitRecoveryResult::Completed;
}

bool MapTransferHttpServer::admitReceivingOperation(
    const device_transfer::HttpRequest &request,
    const MapStreamInstallSnapshot &snapshot) {
  if (request.mapOperationID.empty()) return true;
  operation::Identity identity{operationDeviceID_, request.mapOperationID,
      snapshot.manifestReceipt, snapshot.signedManifestReceipt, request.mapStreamSHA256,
      request.contentLength, snapshot.sessionId, snapshot.mapId};
  OperationStoreGuard guard(*this);
  MapOperationStorage storage(storageRoot_);
  operation::Store store(storage,operationDeviceID_);
  if (store.restore()!=operation::Result::Ok || !observeOperationRevision(store.admissionRevision())) return false;
  operation::Record previous;
  const auto found=store.query(identity,previous);
  if (found==operation::Result::Ok)
    return previous.phase==operation::Phase::Receiving;
  if (found!=operation::Result::Unavailable ||
      !permitsOperationAdmission(request.mapOperationAdmissionEpoch,request.mapOperationAdmissionRevision)) return false;
  const auto admitted=store.admit(identity,request.mapOperationAdmissionRevision);
  return admitted==operation::Result::Ok && observeOperationRevision(store.admissionRevision());
}

// An upload refused before it wrote payload has nothing to resume, and a full
// card is only fixed by the rider removing a map. Keeping its operation in
// Receiving would block that removal and the client's reconciliation. Resolve
// exactly this request's Receiving identity as Failed and return its receipt;
// interrupted uploads with durable progress stay resumable.
std::string MapTransferHttpServer::resolveRejectedStreamOperation(
    const device_transfer::HttpRequest &request, const MapStreamInstallSnapshot &snapshot) {
  if (request.mapOperationID.empty() || snapshot.state != MapStreamInstallState::Failed ||
      snapshot.bytesWritten != 0 || snapshot.manifestReceipt.size() != 64 ||
      snapshot.signedManifestReceipt.size() != 64 || snapshot.mapId.empty())
    return {};
  const bool resumable = snapshot.completedPayloadBytes != 0 || snapshot.durableFilePrefix != 0;
  if (resumable && snapshot.errorCode != "stream_sd_full") return {};
  operation::Identity identity{operationDeviceID_, request.mapOperationID,
      snapshot.manifestReceipt, snapshot.signedManifestReceipt, request.mapStreamSHA256,
      request.contentLength, snapshot.sessionId, snapshot.mapId};
  OperationStoreGuard guard(*this);
  MapOperationStorage storage(storageRoot_);
  operation::Store store(storage, operationDeviceID_);
  operation::Record record;
  if (store.restore() != operation::Result::Ok || store.query(identity, record) != operation::Result::Ok ||
      record.phase != operation::Phase::Receiving || store.fail(identity) != operation::Result::Ok ||
      !observeOperationRevision(store.admissionRevision()) ||
      store.query(identity, record) != operation::Result::Ok)
    return {};
  return operationReceiptJson(record);
}

bool MapTransferHttpServer::handleOperationControl(
    const device_transfer::HttpRequest &request, device_transfer::TransferClient &client) {
  constexpr const char *prefix="/map-transfer/operations/";
  if (request.method!="POST" || !startsWith(request.path,prefix)) return false;
  const auto tail=request.path.substr(std::strlen(prefix));
  if (tail.size()!=39) return false;
  const auto suffix=tail.substr(32);
  const bool cancel=suffix=="/cancel";
  if (!cancel && suffix!="/commit") return false;
  const auto id=tail.substr(0,32);
  const auto hex=[](const std::string &value,size_t n) {
    return value.size()==n && std::all_of(value.begin(),value.end(),[](char c) {
      return (c>='0' && c<='9') || (c>='a' && c<='f'); });
  };
  if (!operationsSupported() || !hex(id,32) || request.mapOperationID!=id ||
      !hex(request.mapStreamSHA256,64) || (request.hasContentLength && request.contentLength!=0)) {
    sendError(client,400,"operation_control","invalid operation control identity"); return true;
  }
  if (!refreshStreamStorageCapability(true)) {
    sendError(client,503,"operation_storage","map operation storage unavailable"); return true;
  }
  OperationStoreGuard guard(*this);
  MapOperationStorage storage(storageRoot_);
  operation::Store store(storage,operationDeviceID_);
  if (store.restore()!=operation::Result::Ok || !observeOperationRevision(store.admissionRevision())) {
    sendError(client,503,"operation_storage","map operation history needs recovery"); return true;
  }
  operation::Record record;
  auto found=store.queryID(id,record);
  if (found==operation::Result::Unavailable && cancel) {
    bool busy=false;
    { StateGuard state(*this); busy=pendingCommitGrant_!=0 || commitRecovery_.pending() || !terminalOperationID_.empty(); }
    if (busy || installer_.hasInterruptedActivation()) {
      sendError(client,409,"operation_busy","accepted cleanup must finish before admitting cancellation"); return true;
    }
    for (const auto &pending : store.records()) {
      if (!pending.identity.operation.empty() &&
          (pending.phase==operation::Phase::Receiving || pending.phase==operation::Phase::Prepared || pending.phase==operation::Phase::Accepted)) {
        sendError(client,409,"operation_busy","another unresolved operation owns admission"); return true;
      }
    }
    // A stopped upload may not yet have reached its signed manifest. Consume
    // the original creation token into a full-identity cancelled tombstone so
    // a late original PUT cannot recreate Prepared state for this attempt.
    uint64_t streamBytes=0;
    if (!request.hasMapOperationAdmissionRevision ||
        !permitsOperationAdmission(request.mapOperationAdmissionEpoch,request.mapOperationAdmissionRevision) ||
        !device_transfer::parseHttpUint64(request.mapStreamBytes,streamBytes)) {
      sendJson(client,409,readOperationStatus(id)); return true;
    }
    operation::Identity identity{operationDeviceID_,id,request.mapManifestReceipt,
        request.mapSignedManifestReceipt,request.mapStreamSHA256,streamBytes,
        request.mapContentSession,request.mapLogicalID};
    if (store.admit(identity,request.mapOperationAdmissionRevision)!=operation::Result::Ok ||
        !observeOperationRevision(store.admissionRevision())) {
      sendJson(client,409,readOperationStatus(id)); return true;
    }
    found=store.queryID(id,record);
  }
  if (found!=operation::Result::Ok) { sendJson(client,409,readOperationStatus(id)); return true; }
  if (record.identity.stream!=request.mapStreamSHA256) {
    sendError(client,409,"operation_conflict","operation ID is bound to another artifact"); return true;
  }
  if (cancel) {
    const auto cancelled=store.cancel(record.identity);
    if (cancelled!=operation::Result::Ok && cancelled!=operation::Result::Replay) {
      sendJson(client,409,readOperationStatus(id)); return true;
    }
    if (!observeOperationRevision(store.admissionRevision())) {
      sendError(client,503,"operation_storage","cancellation receipt needs recovery"); return true;
    }
    // The durable cancellation already prevents promotion. Cleanup may be
    // retried without changing that fact and never deletes selected/rollback roots.
    (void)installer_.cancelOperationStaging(record.identity.session,id);
    updateStreamInstallState(MapStreamInstallSnapshot{},false);
    sendJson(client,200,readOperationStatus(id)); return true;
  }
  if (record.phase==operation::Phase::Accepted || record.phase==operation::Phase::Installed) {
    sendJson(client,200,operationReceiptJson(record)); return true;
  }
  if (record.phase!=operation::Phase::Prepared) {
    sendJson(client,409,operationReceiptJson(record)); return true;
  }
  ReadyStreamMap prepared;
  if (!installer_.readPreparedOperation(record.identity.session,prepared).ok ||
      prepared.operationID!=id || prepared.mapId!=record.identity.map ||
      prepared.manifestReceipt!=record.identity.manifest ||
      prepared.signedManifestReceipt!=record.identity.signedManifest) {
    sendError(client,409,"operation_prepared_missing","verified prepared map requires reconciliation"); return true;
  }
  bool busy=false;
  {
    StateGuard state(*this);
    busy=pendingCommitGrant_!=0 || commitRecovery_.pending() ||
        !activationState_.acceptsUploads() || rollbackKind_!=RollbackKind::None;
  }
  if (busy) { sendError(client,409,"operation_busy","another map commit is in progress"); return true; }
  if (operationOwner_ == nullptr || operationOwner_->protectMetadataReaderFloor(1) != ESP_OK) {
    firmware_update::metadata_compatibility::noteUncertain();
    sendError(client,503,"metadata_floor_unavailable","could not protect map metadata compatibility"); return true;
  }
  CommitRecovery recovery;
  recovery.identity=record.identity;
  recovery.response={request.transferGeneration,request.method,request.path,request.requestSequence};
  const auto grant=transferServer_->beginAuthorizedCommit(request,"map",request.path,record.identity.signedManifest);
  if (!grant) { sendError(client,409,"transfer_cancelled","map commit authorization was revoked"); return true; }
  {
    StateGuard state(*this);
    pendingCommitGrant_=grant; commitRecovery_=std::move(recovery);
  }
  client.requestHttpResponseClose();
  const auto accepted=store.accept(record.identity);
  if ((accepted!=operation::Result::Ok && accepted!=operation::Result::Replay) ||
      !observeOperationRevision(store.admissionRevision())) {
    sendError(client,503,"operation_acceptance","commit receipt requires recovery"); return true;
  }
  const auto promoted=installer_.promotePreparedOperation(record.identity.session,id);
  if (!promoted.ok) { sendError(client,503,promoted.code,promoted.message); return true; }
  if (!deferActivationUntilResponse(request,record.identity.session)) {
    sendError(client,503,"activation_handoff","accepted activation requires recovery"); return true;
  }
  // Keep the preallocated identity dormant until the renderer owns completion.
  sendJson(client,200,readOperationStatus(id));
  return true;
}

bool MapTransferHttpServer::recordPreparedOperation(
    const device_transfer::HttpRequest &request,
    const MapStreamInstallSnapshot &snapshot,const std::string &streamHash) {
  if (request.mapOperationID.empty()) return true;
  if (streamHash!=request.mapStreamSHA256) return false;
  operation::Identity identity{operationDeviceID_,request.mapOperationID,
      snapshot.manifestReceipt,snapshot.signedManifestReceipt,streamHash,
      request.contentLength,snapshot.sessionId,snapshot.mapId};
  OperationStoreGuard operationStoreGuard(*this);
  MapOperationStorage storage(storageRoot_); operation::Store store(storage,operationDeviceID_);
  if (store.restore()!=operation::Result::Ok || !observeOperationRevision(store.admissionRevision())) return false;
  operation::Record known;
  if (store.queryID(identity.operation,known)==operation::Result::Unavailable &&
      !permitsOperationAdmission(request.mapOperationAdmissionEpoch,request.mapOperationAdmissionRevision)) return false;
  const auto admitted=store.admit(identity,request.mapOperationAdmissionRevision);
  if (admitted!=operation::Result::Ok && admitted!=operation::Result::Replay) return false;
  operation::Record previous;
  if (store.query(identity,previous)==operation::Result::Ok &&
      previous.phase!=operation::Phase::Receiving && previous.phase!=operation::Phase::Prepared) return false;
  const auto prepared=store.prepare(identity);
  if (prepared!=operation::Result::Ok && prepared!=operation::Result::Replay) return false;
  observeOperationRevision(store.admissionRevision());
  operation::Record record;
  if (store.query(identity,record)!=operation::Result::Ok) return false;
  auto body=operationReceiptJson(record);
  { StateGuard guard(*this); operationStatus_=std::move(body); }
  return true;
}

HttpTransferStatus MapTransferHttpServer::status() const {
  return transferServer_->status();
}

bool MapTransferHttpServer::handleRequest(
    const device_transfer::HttpRequest &request, device_transfer::TransferClient &client) {
  if (status().mode != "map") {
    sendError(client, 403, "transfer_mode_mismatch",
              "map transfer mode is not active");
    return true;
  }
  if (!transferServer_->isRequestAuthorized(request)) {
    sendError(client, 401, "transfer_token_invalid",
              "map transfer token is missing or invalid");
    return true;
  }
  if (handleOperationControl(request,client)) return true;
  constexpr const char *operationPrefix = "/map-transfer/operations/";
  if (request.method == "GET" && request.path == "/map-transfer/operations/admission") {
    if (!operationsSupported()) { sendError(client,400,"operation_unsupported","map operation admission unavailable"); return true; }
    OperationStoreGuard operationStoreGuard(*this);
    MapOperationStorage storage(storageRoot_); operation::Store store(storage,operationDeviceID_);
    if (store.restore()!=operation::Result::Ok) { sendError(client,503,"operation_storage","map operation storage unavailable"); return true; }
    if (!observeOperationRevision(store.admissionRevision())) { sendError(client,503,"operation_storage","operation history regressed"); return true; }
    const bool capacity=std::any_of(store.records().begin(),store.records().end(),
        [](const operation::Record &record) { return record.identity.operation.empty() || record.acknowledged; });
    if (!capacity) { sendError(client,409,"operation_capacity","acknowledge a retained terminal result before starting another operation"); return true; }
    if (store.admissionRevision()==0) {
      const uint64_t seed=((uint64_t(esp_random())<<32)|esp_random()) & UINT64_C(0x7fffffffffffffff);
      if (store.initializeAdmission(seed ? seed : 1)!=operation::Result::Ok) {
        sendError(client,503,"operation_storage","map operation admission initialization failed"); return true;
      }
    }
    if (!observeOperationRevision(store.admissionRevision())) { sendError(client,503,"operation_storage","operation history regressed"); return true; }
    sendJson(client,200,"{\"schemaVersion\":1,\"deviceID\":\""+operationDeviceID_+
        "\",\"admissionEpoch\":\""+operationAdmission_.epoch()+"\",\"admissionRevision\":"+
        std::to_string(store.admissionRevision())+"}"); return true;
  }
  if (request.method == "POST" && startsWith(request.path,operationPrefix) &&
      request.path.size()==std::strlen(operationPrefix)+32+12 &&
      request.path.substr(request.path.size()-12)=="/acknowledge") {
    const auto id=request.path.substr(std::strlen(operationPrefix),32);
    if (!operationsSupported()) { sendError(client,400,"operation_unsupported","map operation acknowledgement unavailable"); return true; }
    OperationStoreGuard operationStoreGuard(*this);
    MapOperationStorage storage(storageRoot_); operation::Store store(storage,operationDeviceID_);
    operation::Record record;
    if (store.restore()!=operation::Result::Ok) { sendError(client,503,"operation_storage","map operation storage unavailable"); return true; }
    if (!observeOperationRevision(store.admissionRevision())) { sendError(client,503,"operation_storage","operation history regressed"); return true; }
    const auto found=store.queryID(id,record);
    if (found==operation::Result::Ok) {
      const auto acknowledged=store.acknowledgeResult(record.identity);
      if (acknowledged!=operation::Result::Ok && acknowledged!=operation::Result::Replay) {
        sendError(client,409,"operation_unresolved","only a terminal operation may be acknowledged"); return true;
      }
    } else if (found!=operation::Result::Unavailable) {
      sendError(client,400,"operation_id","invalid map operation ID"); return true;
    }
    observeOperationRevision(store.admissionRevision());
    sendJson(client,200,readOperationStatus(id)); return true;
  }

  if (request.method == "GET" && startsWith(request.path,operationPrefix)) {
    const auto id=request.path.substr(std::strlen(operationPrefix));
    if (!operationsSupported() || id.size()!=32 ||
        !std::all_of(id.begin(),id.end(),[](char c) { return (c>='0' && c<='9') || (c>='a' && c<='f'); }))
      sendError(client,400,"operation_unsupported","invalid or unsupported map operation query");
    else sendJson(client,200,readOperationStatus(id));
    return true;
  }
  if (request.method == "GET" && request.path == kStatusPath) {
    handleStatus(client);
    return true;
  }
  Serial.printf("MAP_TRANSFER_HTTP: %s %s length=%llu\n",
                request.method.c_str(), request.path.c_str(),
                static_cast<unsigned long long>(request.contentLength));
  if (request.method == "PUT" &&
      handleInstallStream(request, client))
    return true;
  if (startsWith(request.path, kSessionPrefix)) {
    sendError(client, 426, "signed_stream_required",
              "unsigned map archives are disabled; regenerate this map and "
              "install its signed stream");
    return true;
  }
  return false;
}

void MapTransferHttpServer::responseDidComplete(
    const device_transfer::HttpRequest &request, bool peerClosedCleanly) {
  armCommitRecovery(request);
  DeferredActivation deferred;
  lockState();
  if (deferredActivation_.pending() &&
      deferredActivation_.response.matches(
          request.transferGeneration, request.method, request.path,
          request.requestSequence)) {
    deferred = std::move(deferredActivation_);
    deferredActivation_ = {};
  }
  unlockState();
  if (!deferred.pending())
    return;
  Serial.printf("MAP_TRANSFER_HTTP: response complete session=%s peer_closed=%d\n",
                deferred.sessionId.c_str(), peerClosedCleanly ? 1 : 0);
  // If the peer did not complete the close handshake, keep the AP available.
  // The iPhone can still reconcile the durable activation over HTTP/BLE and
  // explicitly exit transfer mode; the ordinary inactivity timeout remains a
  // bounded fallback.
  beginDeferredActivation(deferred, peerClosedCleanly);
}

void MapTransferHttpServer::responseDidAbort(
    const device_transfer::HttpRequest &request) {
  armCommitRecovery(request);
  DeferredActivation deferred;
  lockState();
  if (deferredActivation_.pending() &&
      deferredActivation_.response.matches(
          request.transferGeneration, request.method, request.path,
          request.requestSequence)) {
    deferred = std::move(deferredActivation_);
    deferredActivation_ = {};
  }
  unlockState();
  if (!deferred.pending())
    return;
  // Response transport cannot revoke an accepted grant. The same owner
  // dispatches exactly once after either response outcome.
  beginDeferredActivation(deferred, false);
}

bool MapTransferHttpServer::handleInstallStream(
    const device_transfer::HttpRequest &request, device_transfer::TransferClient &client) {
  std::string sessionId;
  std::string action;
  if (!parseSessionPath(request.path, sessionId, action) ||
      action != kInstallStreamAction) {
    return false;
  }
  if (!refreshStreamStorageCapability(true)) {
    sendError(client, 503, "stream_storage_unavailable",
              "map stream storage is not mounted and writable");
    return true;
  }
  if (!streamInstallSupported()) {
    sendError(client, 503, "stream_capability_unavailable",
              "map stream trust keys are not provisioned");
    return true;
  }
  if (request.contentType != kMapStreamMediaType) {
    sendError(client, 415, "stream_content_type",
              "map stream content type is invalid");
    return true;
  }
  constexpr uint64_t kMaximumStreamBytes =
      MAP_STREAM_MAX_PAYLOAD_BYTES + MAP_STREAM_MAX_MANIFEST_BYTES + 1024;
  if (!request.hasContentLength || request.contentLength == 0 ||
      request.contentLength > kMaximumStreamBytes) {
    sendError(client, 413, "stream_content_length",
              "map stream content length is invalid");
    return true;
  }
  if (request.mapOperationHeadersPresent) {
    const auto hex=[](const std::string &value,size_t n) {
      return value.size()==n && std::all_of(value.begin(),value.end(),[](char c) {
        return (c>='0' && c<='9') || (c>='a' && c<='f'); });
    };
    if (!operationsSupported() || !hex(request.mapOperationID,32) ||
        !hex(request.mapStreamSHA256,64) || !hex(request.mapOperationAdmissionEpoch,32) || !request.hasMapOperationAdmissionRevision) {
      sendError(client,400,"operation_unsupported","map operation headers are invalid or unsupported");
      return true;
    }
    OperationStoreGuard operationStoreGuard(*this);
    MapOperationStorage storage(storageRoot_); operation::Store store(storage,operationDeviceID_);
    operation::Record existing;
    if (store.restore()!=operation::Result::Ok || !observeOperationRevision(store.admissionRevision())) {
      sendError(client,503,"operation_storage","map operation history needs recovery"); return true;
    }
    for (const auto &record : store.records()) {
      if (record.identity.operation==request.mapOperationID && record.acknowledged) {
        sendJson(client,409,readOperationStatus(request.mapOperationID)); return true;
      }
    }
    const auto existingResult=store.queryID(request.mapOperationID,existing);
    if (existingResult==operation::Result::Unavailable &&
        !std::any_of(store.records().begin(),store.records().end(),
            [](const operation::Record &record) { return record.identity.operation.empty() || record.acknowledged; })) {
      sendError(client,409,"operation_capacity","map operation history is full"); return true;
    }
    if (existingResult==operation::Result::Unavailable &&
        (!permitsOperationAdmission(request.mapOperationAdmissionEpoch,request.mapOperationAdmissionRevision))) {
      sendJson(client,409,readOperationStatus(request.mapOperationID)); return true;
    }
    if (existingResult==operation::Result::Ok) {
      if (existing.identity.stream!=request.mapStreamSHA256 ||
          existing.identity.streamBytes!=request.contentLength || existing.identity.session!=sessionId) {
        sendError(client,409,"operation_conflict","operation ID is bound to another artifact"); return true;
      }
      if (existing.phase!=operation::Phase::Receiving) {
        client.requestHttpResponseClose();
        sendJson(client,200,"{\"ok\":true,\"status\":\"operation_replay\",\"operation\":"+
            operationReceiptJson(existing)+"}"); return true;
      }
    }
    for (const auto &record : store.records()) {
      if (!record.identity.operation.empty() && record.identity.operation!=request.mapOperationID &&
          (record.phase==operation::Phase::Accepted || record.phase==operation::Phase::Prepared ||
           record.phase==operation::Phase::Receiving)) {
        sendError(client,409,"operation_busy","an unresolved map operation must be reconciled first"); return true;
      }
    }
  }
  if (!request.mapOperationHeadersPresent && !operationDeviceID_.empty()) {
    OperationStoreGuard operationStoreGuard(*this);
    MapOperationStorage storage(storageRoot_); operation::Store store(storage,operationDeviceID_);
    const auto restored=store.restore();
    if (restored!=operation::Result::Ok && restored!=operation::Result::ForeignDevice) {
      sendError(client,503,"operation_storage","map operation history needs recovery"); return true;
    }
    if (restored==operation::Result::Ok) for (const auto &record : store.records()) {
      if (!record.identity.operation.empty() && (record.phase==operation::Phase::Accepted || record.phase==operation::Phase::Prepared || record.phase==operation::Phase::Receiving)) {
        sendError(client,409,"operation_busy","an accepted operation must be reconciled first"); return true;
      }
    }
  }
  lockState();
  // Accepted work that is still being retried owns the card, even between
  // attempts and after a reboot released its grant.
  const bool acceptsUploads = pendingCommitGrant_ == 0 && !commitRecovery_.pending() &&
                              activationState_.acceptsUploads() &&
                              rollbackKind_ == RollbackKind::None &&
                              !libraryActionSubmittedLocked();
  MapStreamTrustStore trustStore = streamTrustStore_;
  unlockState();
  if (!acceptsUploads) {
    sendError(client, 409, "activation_busy",
              "map stream cannot change while activation is running");
    return true;
  }
  InstallStatus recovered = installer_.recoverInterruptedActivation();
  if (!recovered.ok) {
    sendError(client, 503, recovered.code, recovered.message);
    return true;
  }
  // The selected and previous maps are installed even when their consumed
  // marker failed, so they must not count as another pending upload. The scan
  // skips both while they stay in the pointer, as boot recovery does. This
  // upload's activation would push the previous map out, where an unsettled
  // marker is pending work that refuses uploads and that boot selects again:
  // refuse until its cleanup succeeds. A failed selected map stays protected
  // as the previous map, so its cleanup failure does not refuse.
  const InstallStatus settled = installer_.settleSelectionStreamMaps();
  if (settled.code == "stream_settle_previous") {
    sendError(client, 503, settled.code, settled.message);
    return true;
  }
  MapStreamInstallSnapshot recoverableStream;
  MapStreamRecoveryResult streamRecovery = readPendingStreamInstall(recoverableStream);
  if (streamRecovery == MapStreamRecoveryResult::Invalid) {
    const InstallStatus discarded =
        installer_.discardAllUnselectedStreamMaps();
    if (!discarded.ok) {
      sendError(client, 503, discarded.code, discarded.message);
      return true;
    }
    updateStreamInstallState(MapStreamInstallSnapshot(), false);
  } else if (streamRecovery == MapStreamRecoveryResult::Ambiguous) {
    sendError(client, 503, "stream_recovery_blocked",
              "existing map stream state must be reconciled first");
    return true;
  }
  if (!request.mapOperationID.empty() && streamRecovery==MapStreamRecoveryResult::Found &&
      recoverableStream.state==MapStreamInstallState::Ready) {
    ReadyStreamMap prior;
    if (!installer_.readReadyStreamMap(recoverableStream.sessionId,prior).ok ||
        prior.operationID!=request.mapOperationID) {
      sendError(client,409,"stream_ready_pending","a previously granted map must reconcile before a new operation");
      return true;
    }
  }
  if (streamRecovery == MapStreamRecoveryResult::Found &&
      recoverableStream.state == MapStreamInstallState::Ready &&
      recoverableStream.sessionId != sessionId) {
    sendError(client, 409, "stream_ready_pending",
              "another verified stream is pending activation");
    return true;
  }
  if (!installer_.pruneObsoleteInstalledMaps(sessionId)) {
    sendError(client, 500, "stream_prune",
              "could not prune obsolete stream installations");
    return true;
  }
  std::vector<InstalledMap> library;
  const auto libraryStatus = installer_.readMapLibrary(library, knownLibraryMaps());
  if (!libraryStatus.ok) {
    sendError(client, 503, "library_unavailable", "could not read the SD map inventory; refresh device maps and retry");
    return true;
  }
  if (library.size() >= kMaximumLibraryMaps &&
       std::none_of(library.begin(), library.end(), [&](const InstalledMap &map) {
         return map.sessionId == sessionId;
       })) {
    sendError(client, 409, "library_full", "remove a map from the SD library before installing another");
    return true;
  }

  constexpr size_t kMaximumParserWorkingBytes = 6U * 1024U * 1024U;
  constexpr uint64_t kProgressPublishBytes = 256U * 1024U;
  constexpr uint32_t kProgressPublishMilliseconds = 500;
  uint64_t lastPublishedBytes = 0;
  uint32_t lastPublishedAt = millis();
  uint8_t lastPublishedProgress = UINT8_MAX;
  bool operationAdmissionFailed = false;
  bool operationAdmitted = request.mapOperationID.empty();
  const auto publishProgress =
      [this, &request, &operationAdmissionFailed, &operationAdmitted, &lastPublishedBytes, &lastPublishedAt, &lastPublishedProgress](
          const MapStreamInstallSnapshot &snapshot) {
        if (!operationAdmitted && snapshot.manifestReceipt.size()==64 &&
            snapshot.signedManifestReceipt.size()==64 && !snapshot.mapId.empty()) {
          operationAdmitted=admitReceivingOperation(request,snapshot);
          operationAdmissionFailed=!operationAdmitted;
        }
        updateStreamInstallState(snapshot, true);
        lastPublishedBytes = snapshot.receivedPayloadBytes;
        lastPublishedAt = millis();
        lastPublishedProgress = snapshot.progress();
      };
  if (!request.mapOperationID.empty() &&
      (operationOwner_ == nullptr || operationOwner_->protectMetadataReaderFloor(1) != ESP_OK)) {
    firmware_update::metadata_compatibility::noteUncertain();
    sendError(client,503,"metadata_floor_unavailable","could not protect map metadata compatibility");
    return true;
  }
  auto receiver = std::unique_ptr<MapStreamReceiver>(
      new (std::nothrow) MapStreamReceiver(
          trustStore, storageRoot_, sessionId, request.contentLength,
          firmware_metadata::version(), kMaximumParserWorkingBytes, {}, {}, {},
          publishProgress, request.mapOperationID));
  if (!receiver) {
    sendError(client, 503, "stream_resource_unavailable",
              "could not allocate map stream receiver");
    return true;
  }
  receiver->setFreeSpaceProbe(streamStorageSpaceProbe_);
  receiver->setWriteMemoryLoan(streamWriteMemoryLoan_);
  // One read takes at most the rest of one TLS record. PSRAM is enough here:
  // the installer copies payload into its own card write buffer.
  constexpr size_t kReceiveBufferBytes = 4096;
  std::unique_ptr<std::array<uint8_t, kReceiveBufferBytes>, ActivationWorkspaceDeleter> receiveBuffer;
  try {
    receiveBuffer = makeActivationWorkspace<std::array<uint8_t, kReceiveBufferBytes>>();
  } catch (const std::bad_alloc &) {
    sendError(client, 503, "stream_resource_unavailable",
              "could not allocate map stream receiver");
    return true;
  }
  auto &buffer = *receiveBuffer;
  {
    // The upload may write into the folder of a listed map.
    StateGuard guard(*this);
    recheckLibraryMapLocked(sessionId);
  }
  updateStreamInstallState(receiver->snapshot(), true);
  Sha256Hasher operationHasher;
  uint64_t remaining = request.contentLength;
  uint32_t lastRead = millis();
  bool cancelled = false;
  client.resetReceiveStats();
  uint64_t decryptUs = 0, feedUs = 0;
  const uint32_t streamStarted = lastRead;
  StreamMemoryLow memoryLow;
  memoryLow.sample();
  while (remaining > 0 && !receiver->failed() && !operationAdmissionFailed) {
    if (!transferServer_->isRequestAuthorized(request)) {
      cancelled = true;
      break;
    }
    if (client.available() <= 0) {
      // A closed connection never delivers another byte. Waiting for one would
      // block the next attempt and count as network time.
      if (!client.connected() || millis() - lastRead > 10000)
        break;
      // Wakes with the data instead of polling; short enough to notice a
      // revoked authorization at once.
      client.waitReadable(20);
      continue;
    }
    // Ask for a full buffer. available() only knows about data that is already
    // decrypted and reports 1 for an unread record, so its value must not
    // limit the read: that split every record into misaligned slices.
    const size_t count = static_cast<size_t>(
        std::min<uint64_t>(remaining, buffer.size()));
    const uint64_t waitedUs = client.receiveStats().waitUs;
    const uint32_t readStartedUs = micros();
    const int read = client.read(buffer.data(), count);
    const uint32_t readUs = micros() - readStartedUs;
    const uint64_t socketUs = client.receiveStats().waitUs - waitedUs;
    if (readUs > socketUs) decryptUs += readUs - socketUs;
    if (read <= 0)
      continue;
    const uint32_t feedStartedUs = micros();
    const bool accepted = receiver->feed(buffer.data(), static_cast<size_t>(read));
    if (accepted && request.mapOperationHeadersPresent)
      operationHasher.update(buffer.data(), static_cast<size_t>(read));
    feedUs += static_cast<uint32_t>(micros() - feedStartedUs);
    if (!accepted)
      break;
    remaining -= static_cast<uint64_t>(read);
    lastRead = millis();
    const MapStreamInstallSnapshot &snapshot = receiver->snapshot();
    const uint8_t progress = snapshot.progress();
    const uint32_t now = millis();
    if (progress != lastPublishedProgress &&
        (snapshot.receivedPayloadBytes - lastPublishedBytes >=
             kProgressPublishBytes ||
         now - lastPublishedAt >= kProgressPublishMilliseconds)) {
      publishProgress(snapshot);
      memoryLow.sample();
    }
    delay(0);
  }
  memoryLow.sample(); // Short uploads end before the first periodic sample.
  const auto receiveStats = client.receiveStats();
  receiver->setTransportTimings({millis() - streamStarted, receiveStats.waitUs / 1000,
      receiveStats.longestWaitUs / 1000, receiveStats.reads, decryptUs / 1000, feedUs / 1000});
  recordStreamTiming(receiver->snapshot(), memoryLow, receiveStats.bytes);
  // A complete signed body is only prepared. Socket EOF/truncation and
  // cancellation must never finalize a truncated body. Legacy finish publishes
  // boot-eligible state under its grant; operation-aware finish is prepared-only.
  if (operationAdmissionFailed) {
    receiver->abort();
    sendError(client,409,"operation_admission","map operation admission was cancelled or conflicted");
    return true;
  }
  if (cancelled || !receiver->readyToFinish()) {
    const auto result = receiver->abort();
    updateStreamInstallState(receiver->snapshot(), true);
    const std::string resolved = cancelled ? std::string()
        : resolveRejectedStreamOperation(request, receiver->snapshot());
    if (!resolved.empty()) {
      transferServer_->setLastError(result.code, result.message);
      sendJson(client, result.httpStatus,
               "{\"ok\":false,\"error\":{\"code\":\"" + jsonEscape(result.code) +
               "\",\"message\":\"" + jsonEscape(result.message) +
               "\"},\"operation\":" + resolved + "}");
      return true;
    }
    sendError(client, cancelled ? 409 : result.httpStatus,
              cancelled ? "transfer_cancelled" : result.code,
              cancelled ? "map transfer authorization was revoked" : result.message);
    return true;
  }
  const std::string operationHash = request.mapOperationHeadersPresent ? operationHasher.finalHex() : "";
  if (request.mapOperationHeadersPresent && operationHash!=request.mapStreamSHA256) {
    receiver->abort();
    sendError(client,409,"operation_digest","map stream does not match operation digest");
    return true;
  }
  if (!request.mapOperationID.empty()) {
    if (!transferServer_->isRequestAuthorized(request)) {
      receiver->abort(); sendError(client,409,"transfer_cancelled","map preparation authorization was revoked"); return true;
    }
    const auto result=receiver->finish();
    updateStreamInstallState(receiver->snapshot(),true);
    if (!result.ok) { sendError(client,result.httpStatus,result.code,result.message); return true; }
    if (!recordPreparedOperation(request,receiver->snapshot(),operationHash)) {
      sendError(client,503,"operation_prepare","prepared receipt requires reconciliation"); return true;
    }
    client.requestHttpResponseClose();
    sendJson(client,200,"{\"ok\":true,\"status\":\"prepared\",\"operation\":"+
        readOperationStatus(request.mapOperationID)+"}");
    return true;
  }
  // Allocate the recovery identity before publishing a grant. Only the response
  // callback arms it, after this receiver (and its FILEs) has unwound.
  CommitRecovery recovery;
  const auto &preparedSnapshot = receiver->snapshot();
  recovery.identity = {operationDeviceID_, request.mapOperationID,
      preparedSnapshot.manifestReceipt, preparedSnapshot.signedManifestReceipt,
      operationHash, request.contentLength, sessionId, preparedSnapshot.mapId};
  recovery.response = {request.transferGeneration, request.method, request.path,
                      request.requestSequence};
  const auto grant = transferServer_->beginAuthorizedCommit(
      request, "map", request.path, receiver->snapshot().signedManifestReceipt);
  if (grant == 0) {
    receiver->abort();
    updateStreamInstallState(receiver->snapshot(), true);
    sendError(client, 409, "transfer_cancelled",
              "map commit authorization is unavailable");
    return true;
  }
  lockState();
  pendingCommitGrant_ = grant;
  commitRecovery_ = std::move(recovery);
  unlockState();
  // Every post-grant failure must reach its completion callback; a reusable
  // response skips that callback and would otherwise leave recovery unarmed.
  client.requestHttpResponseClose();
  const MapStreamReceiveResult result = receiver->finish();
  updateStreamInstallState(receiver->snapshot(), !result.ok);
  if (!result.ok) {
    // Finalization may have partially published recovery metadata. Retain
    // ownership until a verified disposition, rather than allow unsafe stop.
    refreshStreamStorageCapability(true);
    sendError(client, result.httpStatus, result.code, result.message);
    return true;
  }

  const MapStreamInstallSnapshot completed = receiver->snapshot();
  const uint32_t minimumActivationSequence =
      completed.sequence == UINT32_MAX ? UINT32_MAX : completed.sequence + 1;
  // Reserve the callback handoff BEFORE writing any response. Enqueue/write
  // failure reaches responseDidAbort and still dispatches the granted work.
  if (!deferActivationUntilResponse(request, sessionId,
                                    minimumActivationSequence)) {
    setLastError("activation_handoff",
                 "accepted map activation is pending recovery");
    return true;
  }
  // Deferred activation now owns disposition, including response write failure.
  // Keep the preallocated identity dormant until the renderer owns completion.
  client.requestHttpResponseClose();
  const bool responseQueued =
      sendJson(client, 200,
               std::string("{\"ok\":true,\"status\":\"ready\",\"sessionId\":\"") +
                   jsonEscape(sessionId) + "\",\"mapId\":\"" +
                   jsonEscape(completed.mapId) +
                   "\",\"manifestReceipt\":\"" + completed.manifestReceipt +
                   "\",\"signedManifestReceipt\":\"" +
                   completed.signedManifestReceipt + "\"" +
                   (request.mapOperationID.empty() ? std::string() : ",\"operation\":" + readOperationStatus(request.mapOperationID)) + "}");
  if (!responseQueued) {
    setLastError("http_response_write",
                 "verified map stream response could not be written");
    return true;
  }
  return true;
}

void MapTransferHttpServer::handleStatus(device_transfer::TransferClient &client) {
  ActiveMapSelection activeMap;
  InstallStatus active = installer_.readActiveMap(activeMap);
  HttpTransferStatus transferStatus = status();
  const bool streamSupported = streamInstallSupported();

  std::string body = std::string("{\"configured\":") +
                     (transferStatus.configured ? "true" : "false") +
                     ",\"enabled\":" +
                     (transferStatus.enabled ? "true" : "false") +
                     ",\"port\":" + std::to_string(transferStatus.port) +
                     ",\"firmwareVersion\":\"" +
                     jsonEscape(firmware_metadata::version()) +
                     "\",\"firmwareBuild\":" +
                     std::to_string(firmware_metadata::build()) +
                     ",\"firmwareGitSha\":\"" +
                     jsonEscape(firmware_metadata::gitSha()) + "\"" +
                     ",\"protocols\":" +
                     (streamSupported ? "[2]" : "[]");
  if (streamSupported) {
    body += ",\"streamFormatVersions\":[1],\"streamTrust\":" +
            compiledMapStreamTrustCapabilitiesJson() +
            ",\"mapReader\":" + mapReaderCapabilitiesJson();
  }
  if (!transferStatus.baseUrl.empty()) {
    body += ",\"baseUrl\":\"" + jsonEscape(transferStatus.baseUrl) + "\"";
  }
  if (!transferStatus.apSsid.empty()) {
    body += ",\"apSsid\":\"" + jsonEscape(transferStatus.apSsid) + "\"";
  }
  if (active.ok) {
    body += ",\"activeMapId\":\"" + jsonEscape(activeMap.mapId) + "\"";
    body += ",\"activeRoot\":\"" + jsonEscape(activeMap.root) + "\"";
    if (!activeMap.sessionId.empty()) {
      body += ",\"activeSessionId\":\"" +
              jsonEscape(activeMap.sessionId) + "\"";
    }
    if (!activeMap.manifestReceipt.empty()) {
      body += ",\"activeManifestReceipt\":\"" +
              jsonEscape(activeMap.manifestReceipt) + "\"";
    }
    if (activeMap.target.formatVersion != 0) {
      body += ",\"activeRendererFormat\":" +
              std::to_string(activeMap.target.formatVersion) +
              ",\"labelProfileVersion\":" +
              std::to_string(activeMap.target.labelProfileVersion) +
              ",\"labelLanguages\":[";
      for (size_t index = 0; index < activeMap.target.labelLanguages.size();
           ++index) {
        if (index != 0)
          body += ",";
        body +=
            "\"" + jsonEscape(activeMap.target.labelLanguages[index]) + "\"";
      }
      body += "]";
      appendRendererLayerStatus(body, activeMap.target,
          fontHealthy_ != nullptr && fontHealthy_(),
          poisHealthy_ != nullptr && poisHealthy_());
    }
  } else {
    body += ",\"activeError\":{\"code\":\"" + jsonEscape(active.code) +
            "\",\"message\":\"" + jsonEscape(active.message) + "\"}";
  }
  body += ",\"mapOperationsV1\":" + std::string(operationsSupported() ? "true" : "false");
  body += ",\"selectionHealth\":" + selectionHealthJson();
  body += ",\"mapLibrary\":" + mapLibraryJson();
  body += ",\"activation\":" + activationStatusJson();
  if (!transferStatus.lastErrorCode.empty()) {
    body += ",\"lastError\":{\"code\":\"" +
            jsonEscape(transferStatus.lastErrorCode) + "\",\"message\":\"" +
            jsonEscape(transferStatus.lastErrorMessage) + "\"}";
  }
  body += "}";
  sendJson(client, 200, body);
}

bool MapTransferHttpServer::sendJson(device_transfer::TransferClient &client, int status,
                                     const std::string &body) {
  return device_transfer::sendHttpJson(client, status, body);
}

void MapTransferHttpServer::sendError(device_transfer::TransferClient &client, int status,
                                      const std::string &code,
                                      const std::string &message) {
  transferServer_->setLastError(code, message);
  device_transfer::sendHttpError(client, status, code, message);
}

void MapTransferHttpServer::lockState() const {
  if (stateMutex_ != nullptr)
    xSemaphoreTake(stateMutex_, portMAX_DELAY);
}

void MapTransferHttpServer::unlockState() const {
  if (stateMutex_ != nullptr)
    xSemaphoreGive(stateMutex_);
}

std::string MapTransferHttpServer::activationStatusJson(bool compact) const {
  lockState();
  const bool activationRunning = activationState_.snapshot().running;
  std::string body = streamStatusActive_ && !activationRunning
                         ? streamInstallState_.json(compact)
                         : activationState_.json(compact);
  unlockState();
  return body;
}

MapActivationSnapshot MapTransferHttpServer::activationSnapshot() const {
  lockState();
  MapActivationSnapshot snapshot = activationState_.snapshot();
  if (streamStatusActive_ && !snapshot.running) {
    snapshot.running = streamInstallState_.state ==
                           MapStreamInstallState::Receiving ||
                       streamInstallState_.state ==
                           MapStreamInstallState::Finalizing;
    snapshot.sequence = streamInstallState_.sequence;
    snapshot.status = mapStreamInstallStateCode(streamInstallState_.state);
    snapshot.sessionId = streamInstallState_.sessionId;
    snapshot.mapId = streamInstallState_.mapId;
    snapshot.step = streamInstallState_.step();
    snapshot.totalSteps = streamInstallState_.totalSteps();
    snapshot.progress = streamInstallState_.progress();
    snapshot.errorCode = streamInstallState_.errorCode;
    snapshot.errorMessage = streamInstallState_.errorMessage;
    snapshot.ownerRecoveryCode.fill(0);
    snapshot.terminalCode.fill(0);
  }
  unlockState();
  return snapshot;
}

bool MapTransferHttpServer::activationHasError() const {
  lockState();
  const MapActivationSnapshot activation = activationState_.snapshot();
  const bool hasError = streamStatusActive_ && !activation.running
                            ? !streamInstallState_.errorCode.empty()
                            : !activation.errorCode.empty();
  unlockState();
  return hasError;
}

void MapTransferHttpServer::updateStreamInstallState(
    const MapStreamInstallSnapshot &snapshot, bool active) {
  lockState();
  streamInstallState_ = snapshot;
  streamStatusActive_ = active;
  unlockState();
}

bool MapTransferHttpServer::takeActivatedMapRoot(ActivatedMapRoot &activated) {
  lockState();
  if (pendingMapRoot_.empty() ||
      (pendingRendererAcknowledgement_ && pendingMapRootTaken_)) {
    unlockState();
    return false;
  }
  activated.root = pendingMapRoot_;
  activated.mapId = pendingMapId_;
  activated.sessionPresent = !pendingMapSessionId_.empty();
  if (pendingRendererAcknowledgement_)
    pendingMapRootTaken_ = true;
  else
    pendingMapRoot_.clear();
  unlockState();
  return true;
}

void MapTransferHttpServer::acknowledgeActivatedMapRoot(
    const std::string &root, bool loaded) {
  lockState();
  if (!pendingRendererAcknowledgement_ || !pendingMapRootTaken_ ||
      pendingMapRoot_ != root) {
    unlockState();
    return;
  }
  libraryAutomaticBlockKnown_ = false; libraryCoverageKnown_ = false; libraryRetryAfterMs_ = 0;
  std::string commandID = std::move(pendingMapLibraryCommandID_);
  std::string sessionId = std::move(pendingMapSessionId_);
  std::string mapId = std::move(pendingMapId_);
  const bool automaticExit = pendingRendererAutomaticExit_;
  const bool librarySelection = pendingMapFromLibrary_;
  pendingMapFromLibrary_ = false;
  std::string operationID=std::move(pendingMapOperationID_);
  // A failed folder probe leaves the renderer on its previous root
  // (Maps::takeVectorMapFolderActivationResult). For a library switch, keep
  // that acknowledged identity live rather than naming a root never loaded.
  if (loaded || !librarySelection)
    selectionHealth_.select(root,operationID,mapId,sessionId,loaded);
  operationStatusNotification_=true;
  const bool hasOperation=!operationID.empty();
  if (loaded && !operationID.empty()) {
    terminalOperationID_=std::move(operationID); terminalSessionID_=std::move(sessionId);
    terminalMapID_=std::move(mapId); terminalAutomaticExit_=automaticExit; terminalFailed_=false;
  }
  pendingMapRoot_.clear();
  pendingMapSessionId_.clear();
  pendingMapId_.clear();
  pendingMapRootTaken_ = false;
  pendingRendererAcknowledgement_ = false;
  pendingRendererAutomaticExit_ = false;
  if (loaded) queueLibraryRefreshLocked();
  if (!loaded) {
    libraryError_ = "library_renderer";
    if (!commandID.empty()) {
      libraryCommandID_ = std::move(commandID); libraryCommandError_ = "library_renderer";
    }
    ++libraryRevision_; libraryPageOffset_ = 0;
    if (libraryRejectedSessions_.size() < kMaximumLibraryMaps) libraryRejectedSessions_.push_back(sessionId);
  }
  unlockState();

  if (loaded && hasOperation) {
    return; // process() persists the renderer receipt on the storage worker
  }
  if (loaded) {
    finishActivation(ActivationStatus::Installed, mapId, "", "");
    releaseCommitGrant();
    if (automaticExit)
      requestAutomaticExit();
  } else {
    lockState();
    rollbackKind_ = RollbackKind::Transfer;
    rollbackOperationID_=std::move(operationID);
    rollbackSession_ = std::move(sessionId);
    rollbackAutomaticExit_ = automaticExit;
    rollbackFromLibrary_ = librarySelection;
    rollbackSubmitted_ = false;
    unlockState();
    // process() retries command admission; no filesystem work on the UI.
  }
}

std::string MapTransferHttpServer::selectionOperationID(const ActiveMapSelection &selected) const {
  OperationStoreGuard guard(*this);
  MapOperationStorage storage(storageRoot_);
  operation::Store store(storage,operationDeviceID_);
  if (store.restore()!=operation::Result::Ok) return {};
  std::string latest;
  uint64_t revision=0;
  for (const auto &record : store.records()) {
    if (record.phase==operation::Phase::Installed && record.revision>revision &&
        record.identity.session==selected.sessionId && record.identity.map==selected.mapId &&
        record.identity.manifest==selected.manifestReceipt &&
        record.identity.signedManifest==selected.signedManifestReceipt) {
      latest=record.identity.operation; revision=record.revision;
    }
  }
  return latest;
}
void MapTransferHttpServer::observeBootSelection(const ActiveMapSelection &selected, bool loaded, bool preserveAffected) {
  const auto operation=selectionOperationID(selected);
  StateGuard guard(*this);
  selectionHealth_.select(selected.root,operation,selected.mapId,selected.sessionId,loaded,preserveAffected);
  if (!loaded && !selected.root.empty()) {
    if (selectionHealth_.affectedOperationID.empty()) selectionHealth_.affectedOperationID=operation;
    selectionHealth_.failRollback();
  }
}
void MapTransferHttpServer::markSelectionDegraded() {
  StateGuard guard(*this);
  if (selectionHealth_.degrade(selectionHealth_.root)) operationStatusNotification_=true;
}
void MapTransferHttpServer::acknowledgeRuntimeRollback(const std::string &root,bool loaded) {
  StateGuard guard(*this);
  if (selectionHealth_.acknowledge(root,loaded)) operationStatusNotification_=true;
}
std::string MapTransferHttpServer::selectionHealthJson() const {
  StateGuard guard(*this);
  const auto &health=selectionHealth_;
  return "{\"schemaVersion\":1,\"bootID\":\""+jsonEscape(operationAdmission_.epoch())+
      "\",\"revision\":"+std::to_string(health.revision)+
      ",\"state\":\""+health.state+"\",\"root\":\""+jsonEscape(health.root)+
      "\",\"operationID\":\""+jsonEscape(health.operationID)+
      "\",\"mapID\":\""+jsonEscape(health.mapID)+
      "\",\"sessionID\":\""+jsonEscape(health.sessionID)+
      "\",\"affectedOperationID\":\""+jsonEscape(health.affectedOperationID)+"\"}";
}

bool MapTransferHttpServer::requestRuntimeRollback() {
  // UI owns mode changes; do not race a live upload or an enabled listener.
  if (transferServer_->isSessionEnabled())
    return false;
  lockState();
  if (rollbackKind_ != RollbackKind::None ||
      !activationState_.acceptsUploads() || streamStatusActive_) {
    unlockState();
    return false;
  }
  selectionHealth_.beginRollback();
  rollbackKind_ = RollbackKind::Runtime;
  rollbackSubmitted_ = false;
  rollbackComplete_ = false;
  rollbackSession_.clear();
  unlockState();
  return true;
}

bool MapTransferHttpServer::takeRuntimeRollback(ActiveMapSelection &restored,
                                               bool &succeeded) {
  lockState();
  if (rollbackKind_ != RollbackKind::Runtime || !rollbackComplete_) {
    unlockState();
    return false;
  }
  restored = std::move(rollbackRestored_);
  succeeded = rollbackSucceeded_;
  rollbackKind_ = RollbackKind::None;
  rollbackComplete_ = false;
  unlockState();
  return true;
}

void MapTransferHttpServer::rollbackTask(void *context) {
  static_cast<MapTransferHttpServer *>(context)->executeRollback();
}

void MapTransferHttpServer::executeRollback() {
  // A single admitted command owns these fields until completion. Admission
  // blocks uploads and the UI only polls the completion under stateMutex_.
  bool succeeded = false;
  ActiveMapSelection restored;
  std::string restoredOperation;
  try {
    std::string session = rollbackSession_;
    if (session.empty()) {
      ActiveMapSelection failed;
      if (installer_.readActiveMap(failed).ok)
        session = std::move(failed.sessionId);
    }
    succeeded = !session.empty() && installer_.rollbackActiveMap(session).ok;
    if (rollbackKind_ == RollbackKind::Runtime) {
      succeeded = succeeded && installer_.readActiveMap(restored).ok;
      if (succeeded) restoredOperation = selectionOperationID(restored);
    }
  } catch (const std::bad_alloc &) {
    succeeded = false;
    Serial.println("MAP_RESOURCE_REJECTED: rollback");
  }
  lockState();
  const bool transfer = rollbackKind_ == RollbackKind::Transfer;
  libraryAutomaticBlockKnown_ = false; libraryCoverageKnown_ = false; libraryRetryAfterMs_ = 0;
  if (transfer && rollbackFromLibrary_) {
    // Health still names the renderer's live previous root. If the canonical
    // pointer could not follow it back, that divergence is a rollback failure
    // and both roots stay protected. A refresh settles any manual-Use journal
    // against the restored pointer, preserving the earlier policy.
    if (!succeeded) selectionHealth_.failRollback();
    operationStatusNotification_ = true;
    queueLibraryRefreshLocked();
  }
  rollbackFromLibrary_ = false;
  if (!transfer) {
    operationStatusNotification_=true;
    if (succeeded) selectionHealth_.select(restored.root,restoredOperation,
        restored.mapId,restored.sessionId,false,true);
    else selectionHealth_.failRollback();
  }
  const bool automaticExit = rollbackAutomaticExit_;
  rollbackSucceeded_ = succeeded;
  rollbackRestored_ = std::move(restored);
  rollbackComplete_ = true;
  const bool needsReceipt=transfer && succeeded && !rollbackOperationID_.empty();
  if (needsReceipt) {
    terminalOperationID_=std::move(rollbackOperationID_);
    terminalSessionID_=rollbackSession_; terminalMapID_.clear();
    terminalAutomaticExit_=automaticExit; terminalFailed_=true;
  }
  if (transfer) {
    // Short fixed error text stays within string small-buffer storage.
    if (!needsReceipt) activationState_.finish(ActivationStatus::Failed, "", "renderer_reload", "");
    rollbackKind_ = RollbackKind::None;
  }
  unlockState();
  Serial.printf("MAP_ROLLBACK completed=1 restored=%u\n", succeeded ? 1U : 0U);
  if (transfer && succeeded && !needsReceipt)
    releaseCommitGrant();
  if (transfer && automaticExit && succeeded && !needsReceipt)
    requestAutomaticExit();
  ui_scheduler::notify(ui_scheduler::WakeReason::Transfer);
}

bool MapTransferHttpServer::takeAutomaticExitRequest() {
  lockState();
  const bool requested = pendingAutomaticExit_;
  pendingAutomaticExit_ = false;
  unlockState();
  return requested;
}

// A ready marker left by a failed consumed-marker write on the installed
// selection, or on its previous root after another map was chosen, belongs
// to a finished install. It is neither pending upload work nor something boot
// resumes: activating a previous root cannot succeed, would refuse uploads
// meanwhile and could select it again. Settle retries the cleanup of both at
// boot, on each upload, and on each library selection or refresh.
MapStreamRecoveryResult MapTransferHttpServer::readPendingStreamInstall(
    MapStreamInstallSnapshot &snapshot) const {
  ActiveMapSelection selection;
  const bool selectionKnown = installer_.readActiveMap(selection).ok;
  return readRecoverableMapStreamInstall(
      storageRoot_, snapshot, [&](const MapStreamInstallSnapshot &ready) {
        const std::string root = "/VECTMAP/.maps/" + ready.sessionId;
        return selectionKnown &&
               ((selection.root == root &&
                 selection.signedManifestReceipt == ready.signedManifestReceipt) ||
                selection.previousRoot == root);
      });
}

bool MapTransferHttpServer::resumePendingStreamActivation(
    const MapStreamInstallSnapshot *recovered) {
  MapStreamInstallSnapshot snapshot;
  if (recovered != nullptr) {
    snapshot = *recovered;
  } else {
    const MapStreamRecoveryResult recovery = readPendingStreamInstall(snapshot);
    if (recovery != MapStreamRecoveryResult::Found)
      return false;
  }
  updateStreamInstallState(snapshot, true);
  if (snapshot.state != MapStreamInstallState::Ready)
    return false;

  // A legacy upload has no grant after a reboot. Reserve the same bounded
  // disposition for every legacy resume, so a failed one retries and finally
  // resolves instead of refusing every other upload until next boot or
  // reporting recovering with no retry coming. Boot never resumes a finished
  // selection's marker; a root the pointer names anyway is kept while only
  // the attempt fails.
  CommitRecovery recovery;
  {
    ReadyStreamMap ready;
    if (installer_.readReadyStreamMap(snapshot.sessionId, ready).ok &&
        ready.operationID.empty()) {
      recovery.identity = {operationDeviceID_, "", ready.manifestReceipt,
          ready.signedManifestReceipt, "", 0, ready.sessionId, ready.mapId};
      recovery.responseCompleted = true;
    }
  }
  lockState();
  const ActivationBeginResult beginResult =
      activationState_.begin(
          snapshot.sessionId, 3,
          snapshot.sequence == UINT32_MAX ? UINT32_MAX : snapshot.sequence + 1);
  if (beginResult == ActivationBeginResult::Started) {
    activationState_.updateProgress({3, 3, 0, 1});
    streamStatusActive_ = false;
    if (recovery.pending() && !commitRecovery_.pending())
      commitRecovery_ = std::move(recovery);
  }
  unlockState();
  if (beginResult == ActivationBeginResult::Started) {
    Serial.printf("MAP_TRANSFER_HTTP: resuming ready stream session=%s\n",
                  snapshot.sessionId.c_str());
    if (startActivationTask(snapshot.sessionId, true)) return true;
    // False means the dedicated task was never created, so no activation body
    // runs; the storage worker can retry safely.
    retryAcceptedActivation(snapshot.sessionId);
  }
  return false;
}

void MapTransferHttpServer::resumePendingActivations() {
  // Latch copied/earlier experimental new-format state before any later OTA
  // maintenance boot, which deliberately does not mount the SD card.
  bool newMetadata = false;
  for (const char *slot : {"/VECTMAP/.operations-v1-0", "/VECTMAP/.operations-v1-1"}) {
    struct stat info = {};
    if (::stat((storageRoot_ + slot).c_str(), &info) == 0) newMetadata = true;
    else if (errno != ENOENT) {
      firmware_update::metadata_compatibility::noteUncertain();
      setLastError("metadata_floor_unavailable", "map metadata presence is unknown");
      return;
    }
  }
  const bool floorOwnerWasStarted = operationOwner_ != nullptr && operationOwner_->started();
  if (newMetadata && (operationOwner_ == nullptr ||
      operationOwner_->protectMetadataReaderFloor(1) != ESP_OK)) {
    firmware_update::metadata_compatibility::noteUncertain();
    setLastError("metadata_floor_unavailable", "could not protect existing map metadata");
    return;
  }
  if (newMetadata && !floorOwnerWasStarted && operationOwner_ != nullptr &&
      operationOwner_->started() && !operationOwner_->release()) {
    firmware_update::metadata_compatibility::noteUncertain();
    setLastError("metadata_floor_unavailable", "metadata protection owner could not drain");
    return;
  }
  if (!operationDeviceID_.empty()) {
    OperationStoreGuard operationStoreGuard(*this);
    MapOperationStorage storage(storageRoot_); operation::Store store(storage,operationDeviceID_);
    if (store.restore()==operation::Result::Ok) {
      for (const auto &record : store.records()) {
        if (record.phase!=operation::Phase::Accepted || record.identity.operation.empty()) continue;
        CommitRecovery recovery;
        recovery.identity=record.identity;
        recovery.armed=true;
        { StateGuard guard(*this); commitRecovery_=std::move(recovery); }
        submitPendingOperationTask();
        return;
      }
    }
  }
  // A selected or previous map whose consumed marker failed needs cleanup,
  // not another activation with a full block scan. If this cleanup fails
  // again, the scan skips both, as upload admission does. Boot has no request
  // to refuse on stream_settle_previous, though: a pending upload resumed
  // below still pushes an unsettled previous map out of the pointer, where
  // its marker becomes pending work again.
  (void)installer_.settleSelectionStreamMaps();
  MapStreamInstallSnapshot streamSnapshot;
  const MapStreamRecoveryResult streamRecovery = readPendingStreamInstall(streamSnapshot);
  if (streamRecovery == MapStreamRecoveryResult::Found) {
    updateStreamInstallState(streamSnapshot, true);
  } else if (streamRecovery != MapStreamRecoveryResult::None) {
    setLastError(streamRecovery == MapStreamRecoveryResult::Ambiguous
                     ? "stream_recovery_ambiguous"
                     : "stream_recovery_invalid",
                 "map stream recovery state requires a new matching upload");
  }

  std::string archiveSessionId;
  const bool archivePending =
      installer_.readPendingArchiveActivation(archiveSessionId);
  const bool readyStream = streamRecovery == MapStreamRecoveryResult::Found &&
                           streamSnapshot.state == MapStreamInstallState::Ready;
  if (archivePending) {
    const bool stagedDiscarded =
        installer_.discardStagedSession(archiveSessionId);
    const bool markerCleared = installer_.clearPendingArchiveActivation();
    setLastError(
        stagedDiscarded && markerCleared ? "legacy_archive_disabled"
                                         : "legacy_archive_cleanup",
        stagedDiscarded && markerCleared
            ? "an unsigned pending map archive was discarded; regenerate it "
              "as a signed stream"
            : "an unsigned pending map archive could not be fully discarded");
  }
  if (readyStream)
    resumePendingStreamActivation(&streamSnapshot);
}

void MapTransferHttpServer::requestAutomaticExit() {
  lockState();
  pendingAutomaticExit_ = true;
  unlockState();
  ui_scheduler::notify(ui_scheduler::WakeReason::Transfer);
}

void MapTransferHttpServer::finishActivation(ActivationStatus status, std::string mapId,
              std::string errorCode, std::string errorMessage) {
  // Reserve report copies before entering the state mutex. Moving the
  // prepared fields into the state is allocation-free.
  std::string stateCode = errorCode;
  std::string stateMessage = errorMessage;
  const bool terminal = status == ActivationStatus::Failed || status == ActivationStatus::Installed;
  const std::string phase = activationStatusName(status);
  lockState();
  activationState_.finish(status, std::move(mapId),
                          std::move(stateCode), std::move(stateMessage));
  unlockState();
  if (terminal) recordActivationOutcome(phase, errorCode);
  if (!errorCode.empty()) {
    transferServer_->setLastError(errorCode, errorMessage);
  }
  ui_scheduler::notify(ui_scheduler::WakeReason::Transfer);
}

void MapTransferHttpServer::rememberOwnerRecovery(const char *code) noexcept {
  StateGuard guard(*this);
  activationState_.rememberOwnerRecovery(code);
}

void MapTransferHttpServer::recordActivationOutcome(const std::string &phase,
                                                     const std::string &code) try {
  struct Workspace {
    std::array<char, 64> first{}, terminal{};
    std::array<char, 33> operation{};
    char fields[384]{};
  };
  const auto workspace = makeActivationWorkspace<Workspace>();
  {
    StateGuard guard(*this);
    workspace->first = activationState_.ownerRecoveryCode();
    workspace->terminal = activationState_.terminalCode();
    const auto &operation = !terminalOperationID_.empty() ? terminalOperationID_ :
        commitRecovery_.identity.operation;
    std::copy_n(operation.data(), std::min(operation.size(), workspace->operation.size() - 1),
                workspace->operation.data());
  }
  const int bytes = std::snprintf(workspace->fields, sizeof(workspace->fields),
      "{\"operationId\":\"%s\",\"phase\":\"%s\",\"code\":\"%s\",\"reason\":\"%s\"}",
      workspace->operation.data(), phase.c_str(), workspace->terminal.data(), workspace->first.data());
  if (bytes > 0 && static_cast<size_t>(bytes) < sizeof(workspace->fields))
    (void)ride_diagnostics::record(code.empty() ? ride_diagnostics::Level::Info : ride_diagnostics::Level::Error,
        "transfer", "map_activation_result", workspace->fields);
} catch (const std::bad_alloc &) {
  // Authenticated status retains the bounded codes even if recording is lost.
}

// Names the failed metadata write step behind an activation failure such as
// stream_active_write. Step names are fixed tokens from the installer.
void MapTransferHttpServer::recordStorageWriteFailure(const char *code) try {
  const auto failure = installer_.storageWriteFailure();
  if (failure.first == nullptr) return;
  struct Workspace { char fields[192]{}; };
  const auto workspace = makeActivationWorkspace<Workspace>();
  const int bytes = std::snprintf(workspace->fields, sizeof(workspace->fields),
      "{\"code\":\"%s\",\"phase\":\"%s\",\"reason\":\"%s\",\"errorCode\":%d}",
      code, failure.first, failure.last, failure.firstError);
  if (bytes > 0 && static_cast<size_t>(bytes) < sizeof(workspace->fields))
    (void)ride_diagnostics::record(ride_diagnostics::Level::Error, "transfer",
                                   "map_storage_write_failed", workspace->fields);
} catch (const std::bad_alloc &) {
  // The activation result still records its bounded codes.
}

void MapTransferHttpServer::StreamMemoryLow::sample() {
  constexpr uint32_t caps = MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT;
  freeBytes = std::min(freeBytes, heap_caps_get_free_size(caps));
  largestBytes = std::min(largestBytes, heap_caps_get_largest_free_block(caps));
}

// One record per phase, so that a slow upload names its own cause. Also written
// for interrupted uploads; finalization follows later and is in the status JSON.
void MapTransferHttpServer::recordStreamTiming(const MapStreamInstallSnapshot &snapshot,
                                               const StreamMemoryLow &memory,
                                               uint64_t networkBytes) {
  const auto &transport = snapshot.transport;
  char fields[256];
  const auto record = [&fields](int bytes) {
    if (bytes <= 0 || static_cast<size_t>(bytes) >= sizeof(fields)) return;
    Serial.printf("MAP_TRANSFER_TIMING: %s\n", fields);
    (void)ride_diagnostics::record(ride_diagnostics::Level::Info, "transfer",
                                   "map_stream_timing", fields);
  };
  const auto number = [](uint64_t value) { return static_cast<unsigned long long>(value); };
  record(std::snprintf(fields, sizeof(fields),
      "{\"phase\":\"total\",\"durationMs\":%llu,\"bytes\":%llu,\"minimumFreeBytes\":%llu,"
      "\"minimumLargestBytes\":%llu,\"queueBytes\":%llu}",
      number(transport.streamMilliseconds), number(snapshot.receivedPayloadBytes),
      number(memory.freeBytes), number(memory.largestBytes), number(snapshot.writeBufferBytes)));
  record(std::snprintf(fields, sizeof(fields),
      "{\"phase\":\"network_wait\",\"durationMs\":%llu,\"eventCount\":%llu,"
      "\"maximumGapMs\":%llu,\"bytes\":%llu}",
      number(transport.networkWaitMilliseconds), number(transport.networkReads),
      number(transport.longestNetworkWaitMilliseconds), number(networkBytes)));
  const auto step = [&](const char *phase, uint64_t milliseconds, uint64_t count, uint64_t bytes) {
    record(std::snprintf(fields, sizeof(fields),
        "{\"phase\":\"%s\",\"durationMs\":%llu,\"eventCount\":%llu,\"bytes\":%llu}",
        phase, number(milliseconds), number(count), number(bytes)));
  };
  step("decrypt", transport.decryptMilliseconds, 0, networkBytes);
  step("hash", snapshot.hashMilliseconds(), 0, snapshot.receivedPayloadBytes);
  step("validate", snapshot.validationMilliseconds, 0, snapshot.bytesWritten);
  step("sd_write", snapshot.sdWriteMilliseconds, snapshot.sdWrites, snapshot.bytesWritten);
  step("file_commit", snapshot.fileCommitMilliseconds, snapshot.committedFiles, 0);
  step("checkpoint", snapshot.checkpointMilliseconds, 0, 0);
}

void MapTransferHttpServer::updateActivationProgress(
    const ActivationProgress &progress) {
  lockState();
  activationState_.updateProgress(progress);
  unlockState();
  ui_scheduler::notify(ui_scheduler::WakeReason::Transfer);
  // Stream finalization can otherwise keep a priority-1 worker runnable long
  // enough to starve the CPU0 idle task and trip the task WDT.
  vTaskDelay(pdMS_TO_TICKS(1));
}

bool MapTransferHttpServer::startActivationTask(const std::string &sessionId,
                                                bool automaticExit) try {
  auto *context =
      new ActivationTaskContext{this, sessionId, automaticExit};
  BaseType_t created = xTaskCreate(activationTaskThunk, "map_activate", 16384,
                                   context, 1, nullptr);
  if (created != pdPASS) {
    delete context;
    finishActivation(ActivationStatus::Failed, "", "activation_task",
                     "could not start activation task");
    if (automaticExit)
      requestAutomaticExit();
    return false;
  }
  Serial.printf("MAP_TRANSFER_HTTP: signed activation queued session=%s "
                "automatic=%d protocol=2\n",
                sessionId.c_str(), automaticExit);
  return true;
}

catch (const std::bad_alloc &) {
  finishActivation(ActivationStatus::Failed, "", "out_of_memory", "");
  return false;
}

bool MapTransferHttpServer::deferActivationUntilResponse(
    const device_transfer::HttpRequest &request, const std::string &sessionId,
    uint32_t minimumSequence) try {
  // Allocate before the mutex so an OOM cannot strand the accepted owner.
  DeferredActivation pending;
  pending.response = {request.transferGeneration, request.method, request.path,
                      request.requestSequence};
  pending.sessionId = sessionId;
  pending.minimumSequence = minimumSequence;
  lockState();
  if (deferredActivation_.pending()) {
    unlockState();
    return false;
  }
  deferredActivation_ = std::move(pending);
  unlockState();
  return true;
} catch (const std::bad_alloc &) {
  return false;
}

void MapTransferHttpServer::beginDeferredActivation(
    const DeferredActivation &activation, bool peerClosedCleanly) {
  ActivationBeginResult beginResult;
  try {
    StateGuard guard(*this);
    beginResult = activationState_.begin(activation.sessionId, 3, activation.minimumSequence);
    if (beginResult == ActivationBeginResult::AlreadyInstalled &&
        !commitRecovery_.identity.operation.empty()) {
      // Same content is a different logical installation when its operation ID
      // is new. Historical renderer success cannot complete this new receipt.
      activationState_.finish(ActivationStatus::Prepared, "", "", "");
      beginResult = activationState_.begin(activation.sessionId, 3, activation.minimumSequence);
    }
    if (beginResult == ActivationBeginResult::Started) {
      activationState_.updateProgress({3, 3, 0, 1});
      streamStatusActive_ = false;
    }
  } catch (const std::bad_alloc &) {
    retryAcceptedActivation(activation.sessionId);
    return; // No owner command was issued.
  }

  if (beginResult == ActivationBeginResult::Started) {
    // The HTTP response and stream parser have unwound. Only the internal
    // operation owner may now run the durable activation/rollback transaction;
    // the TLS worker's stack is in PSRAM and must never be the flash caller.
    transferServer_->sampleResources("before_map_activation");
    bool issued = false;
    const esp_err_t dispatch = operationOwner_ == nullptr
        ? ESP_ERR_INVALID_STATE
        : operationOwner_->runMapActivation(ownedActivation, this,
                                            activation.sessionId,
                                            peerClosedCleanly, &issued);
    if (dispatch == ESP_ERR_TIMEOUT && issued) {
      // The internal task may still be committing the journal. Keep its
      // activation state live and poison the owner; a late completion must
      // never be reported as a cancelled or safely retryable map switch.
      setLastError("activation_owner_timeout",
                   "map activation is still resolving on the device");
    } else if (dispatch != ESP_OK) {
      // Refused, or timed out before the owner received the command: no
      // activation body runs, so the storage worker retries it.
      retryAcceptedActivation(activation.sessionId);
      rememberOwnerRecovery("activation_owner");
      finishActivation(ActivationStatus::Recovering, "", "activation_owner",
                       "accepted map activation requires recovery");
    }
    transferServer_->sampleResources("after_map_activation");
    return;
  }
  if (beginResult == ActivationBeginResult::AlreadyInstalled) {
    bool issued = false;
    const esp_err_t dispatch = operationOwner_ == nullptr
        ? ESP_ERR_INVALID_STATE
        : operationOwner_->runMapActivation(ownedInstalledCleanup, this,
                                            activation.sessionId,
                                            peerClosedCleanly, &issued);
    if (dispatch != ESP_OK) {
      // Only an issued command can still be running on the owner.
      const bool live = dispatch == ESP_ERR_TIMEOUT && issued;
      if (!live) retryAcceptedActivation(activation.sessionId);
      setLastError(live ? "activation_cleanup_timeout" : "activation_cleanup_owner",
                   "installed map cleanup could not complete safely");
    }
    return;
  }
  if (beginResult == ActivationBeginResult::Busy) {
    setLastError("activation_busy",
                 "another map activation started after upload completion");
  }
}

void MapTransferHttpServer::ownedActivation(void *context,
                                            const char *sessionId,
                                            bool automaticExit) {
  static_cast<MapTransferHttpServer *>(context)->executeActivation(
      sessionId, automaticExit);
}

void MapTransferHttpServer::ownedInstalledCleanup(void *context,
                                                  const char *sessionId,
                                                  bool automaticExit) {
  auto *server = static_cast<MapTransferHttpServer *>(context);
  const InstallStatus cleaned = server->installer_.activateReadyStreamMap(sessionId);
  if (!cleaned.ok) {
    server->rememberOwnerRecovery(cleaned.code.c_str());
    server->retryAcceptedActivation(sessionId);
    server->setLastError(cleaned.code, cleaned.message);
  } else {
    server->releaseCommitGrant();
    if (automaticExit) server->requestAutomaticExit();
  }
}

void MapTransferHttpServer::executeActivation(const std::string &sessionId,
                                              bool automaticExit) try {
  power_management::ScopedLock powerLock(
      power_management::LockDomain::Transfer);
  const bool waitingForRenderer =
      runStreamActivationTask(sessionId, automaticExit, true);
  if (waitingForRenderer) {
    StateGuard guard(*this);
    if (commitRecovery_.identity.session == sessionId) commitRecovery_ = {};
    return;
  }
  retryAcceptedActivation(sessionId);
  // Failure before renderer ownership is not terminal; do not request exit.
}

catch (const std::bad_alloc &) {
  rememberOwnerRecovery("out_of_memory");
  finishUnwoundActivation(sessionId);
  retryAcceptedActivation(sessionId);
  // Do not allocate another error report while recovering from allocation
  // failure. Durable accepted state remains queryable and the worker retries.
}

// An attempt that unwound on allocation failure no longer runs. Left marked
// running, it would make every storage-worker retry wait for it. Short fixed
// text stays within string small-buffer storage, so this cannot allocate.
void MapTransferHttpServer::finishUnwoundActivation(
    const std::string &sessionId) noexcept {
  StateGuard guard(*this);
  if (activationState_.runningFor(sessionId) && !pendingRendererAcknowledgement_)
    activationState_.finish(ActivationStatus::Recovering, "", "out_of_memory", "");
}

bool MapTransferHttpServer::runStreamActivationTask(
    const std::string &sessionId, bool automaticExit, bool internalOwner) {
  const auto onProgress = [this](const ActivationProgress &progress) {
    updateActivationProgress(progress);
  };
  const auto onRecovery = [](void *context, const char *code) {
    static_cast<MapTransferHttpServer *>(context)->rememberOwnerRecovery(code);
  };
  installer_.clearStorageWriteFailure();
  InstallStatus activated = installer_.recoverPendingStreamActivation(onProgress,
      internalOwner ? +onRecovery : nullptr, this);
  if (!activated.ok) {
    recordStorageWriteFailure(activated.code.c_str());
    if (internalOwner) rememberOwnerRecovery(activated.code.c_str());
    finishActivation(ActivationStatus::Recovering, "", activated.code, activated.message);
    return false;
  }
  ActiveMapSelection selected;
  InstallStatus active = installer_.readActiveMap(selected);
  if (!active.ok || selected.sessionId != sessionId) {
    if (internalOwner) rememberOwnerRecovery(active.ok ? "stream_activation_identity" : active.code.c_str());
    finishActivation(ActivationStatus::Recovering, active.ok ? selected.mapId : "",
                     active.ok ? "stream_activation_identity" : active.code,
                     active.ok ? "activated stream session does not match"
                               : active.message);
    return false;
  }
  ReadyStreamMap ready;
  const auto readyStatus=installer_.readReadyStreamMap(sessionId,ready);
  if (!readyStatus.ok) {
    if (internalOwner) rememberOwnerRecovery(readyStatus.code.c_str());
    finishActivation(ActivationStatus::Recovering,"",readyStatus.code,readyStatus.message); return false;
  }
  std::string operationID = ready.operationID; // Allocate before taking the mutex.
  StateGuard guard(*this);
  pendingMapOperationID_=std::move(operationID);
  pendingMapRoot_ = std::move(selected.root);
  pendingMapSessionId_ = std::move(selected.sessionId);
  pendingMapId_ = std::move(selected.mapId);
  pendingMapRootTaken_ = false;
  pendingRendererAcknowledgement_ = true;
  pendingRendererAutomaticExit_ = automaticExit;
  activationState_.updateProgress({3, 3, 2, 3});
  ui_scheduler::notify(ui_scheduler::WakeReason::Transfer);
  return true;
}

void MapTransferHttpServer::activationTaskThunk(void *arg) {
  auto *context = static_cast<ActivationTaskContext *>(arg);
  if (context != nullptr && context->server != nullptr) {
    MapTransferHttpServer *server = context->server;
    std::string sessionId = std::move(context->sessionId);
    const bool automaticExit = context->automaticExit;
    delete context;
    server->executeActivation(sessionId, automaticExit);
  } else {
    delete context;
  }
  vTaskDelete(nullptr);
}

} // namespace map_transfer
