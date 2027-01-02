#pragma once

#include <Arduino.h>
#include <freertos/FreeRTOS.h>
#include <freertos/semphr.h>

#include <array>
#include <atomic>
#include <functional>
#include <memory>

// Explicit direct dependency for PlatformIO circular-library include paths.
#include <WiFi.h>
#include "../device_transfer/device_transfer_http.hpp"
#include "../device_transfer/device_transfer_http_limits.hpp"
#include "map_transfer.hpp"
#include "map_stream_receiver.hpp"
#include "map_operation_journal.hpp"
#include "map_selection_health.hpp"
#include "../device_transfer/operation_admission_policy.hpp"

namespace firmware_update { class DeviceOperationOwner; }

namespace map_transfer {

using HttpTransferStatus = device_transfer::HttpTransferStatus;

class MapTransferHttpServer : private device_transfer::HttpRequestHandler {
public:
  struct ActivatedMapRoot {
    std::string root;
    std::string mapId;
    bool sessionPresent = false;
  };

  void setOperationDeviceID(const std::string &device);
  bool operationsSupported() const;
  bool requestOperationStatus(const std::string &operationID);
  std::string operationStatusJson() const;
  bool takeOperationStatusNotification();
  // Boot-only: setup() binds Storage::mapStorageRoot() (removable SD only,
  // never FFat) as soon as storage is pinned, before boot recovery reads the
  // operation journal and before configure().
  void bindStorageRoot(std::string storageRoot);
  void configure(uint16_t port = 8080,
                 device_transfer::HttpTransferServer *sharedServer = nullptr);
  void setStreamTrustStore(MapStreamTrustStore trustStore);
  void setStreamStorageAvailable(bool available);
  void setStreamStorageProbe(std::function<bool()> probe);
  void setRendererHealthProbes(bool (*font)(), bool (*pois)()) {
    fontHealthy_ = font;
    poisHealthy_ = pois;
  }
  void setStreamStorageSpaceProbe(MapStreamFreeSpaceProbe probe) { streamStorageSpaceProbe_ = std::move(probe); }
  void setStreamWriteMemoryLoan(const MapStreamWriteMemoryLoan &loan) { streamWriteMemoryLoan_ = loan; }
  bool refreshStreamStorageCapability(bool requireWritable = true);
  bool streamInstallSupported() const;
  std::array<uint64_t, 4> statusStorageRevision() const;
  bool setEnabled(bool enabled);
  void setLastError(const std::string &code, const std::string &message);
  void process();
  void beginShutdown();
  bool shutdownQuiescent() const;
  // True during active user map-library mutations, rollbacks, activations,
  // commits, or stream installs; false during idle refreshes, coverage
  // suggestions, and routine operation-status queries.
  bool hasActiveSleepHoldWork() const;
  uint32_t storageProgressSequence() const {
    return storageProgressSequence_.load(std::memory_order_relaxed);
  }
  HttpTransferStatus status() const;
  MapActivationSnapshot activationSnapshot() const;
  std::string activationStatusJson(bool compact = false) const;
  bool activationHasError() const;
  bool takeActivatedMapRoot(ActivatedMapRoot &activated);
  void acknowledgeActivatedMapRoot(const std::string &root, bool loaded);
  bool takeAutomaticExitRequest();
  void resumePendingActivations();
  using StorageControlSubmit = bool (*)(void (*)(void *), void *, bool);
  void setStorageControlSubmit(StorageControlSubmit submit) { storageControlSubmit_ = submit; }
  void setInventoryYield(MapTransferInstaller::InventoryYield firstView,
                         MapTransferInstaller::InventoryYield pendingRender) {
    firstViewYield_ = firstView;
    inventoryYield_ = pendingRender;
  }
  void setOperationOwner(firmware_update::DeviceOperationOwner *owner);
  std::string selectionHealthJson() const;
  // Boot recovery/storage worker only: resolves retained operation identity.
  void observeBootSelection(const ActiveMapSelection &selected, bool loaded,
                            bool preserveAffected = false);
  void markSelectionDegraded();
  void acknowledgeRuntimeRollback(const std::string &root, bool loaded);
  bool requestRuntimeRollback();
  void submitPendingRollback();
  void submitPendingOperationTask();
  bool takeRuntimeRollback(ActiveMapSelection &restored, bool &succeeded);
  // Authenticated BLE commands only enqueue bounded work. Filesystem access
  // executes on the storage worker through the internal operation owner.
  bool requestMapLibrary(const std::string &action,
                         const std::string &session = "",
                         const std::string &receipt = "", const std::string &requestID = "");
  std::string mapLibraryJson(bool paged = false) const;
  bool requestMapLibraryPage(size_t offset);
  void considerAutomaticMap(int32_t latitudeE7, int32_t longitudeE7, bool currentMapFound);
  void considerMapSuggestion(int32_t latitudeE7, int32_t longitudeE7, bool currentMapFound);
  void submitPendingMapLibrary() { submitLibraryTask(); }

private:
  bool (*fontHealthy_)() = nullptr;
  bool (*poisHealthy_)() = nullptr;
  class OperationStoreGuard {
  public:
    explicit OperationStoreGuard(const MapTransferHttpServer &owner) : owner_(owner) {
      if (owner_.operationStoreMutex_) xSemaphoreTakeRecursive(owner_.operationStoreMutex_,portMAX_DELAY);
    }
    ~OperationStoreGuard() {
      if (owner_.operationStoreMutex_) xSemaphoreGiveRecursive(owner_.operationStoreMutex_);
    }
    OperationStoreGuard(const OperationStoreGuard &) = delete;
    OperationStoreGuard &operator=(const OperationStoreGuard &) = delete;
  private:
    const MapTransferHttpServer &owner_;
  };
  class StateGuard {
  public:
    explicit StateGuard(const MapTransferHttpServer &owner) : owner_(owner) { owner_.lockState(); }
    ~StateGuard() { owner_.unlockState(); }
    StateGuard(const StateGuard &) = delete;
    StateGuard &operator=(const StateGuard &) = delete;
  private:
    const MapTransferHttpServer &owner_;
  };
  std::string storageRoot_; // Bound by bindStorageRoot(); empty names no volume.
  std::atomic<uint32_t> storageProgressSequence_{0};
  std::string operationDeviceID_;
  MapSelectionHealth selectionHealth_;
  std::vector<InstalledMap> libraryMaps_;
  std::string libraryAction_ = "refresh", librarySession_, libraryReceipt_;
  std::string libraryError_, libraryRequestID_, libraryCommandID_, libraryCommandError_;
  std::string pendingMapLibraryCommandID_;
  std::vector<std::string> libraryRejectedSessions_;
  bool libraryKnown_ = false, libraryAutomatic_ = true, librarySubmitted_ = false, librarySelectionStarted_ = false;
  // A journaled manual Use pins selection until reconciliation settles it.
  bool libraryManualPending_ = false;
  // Library switches leave the renderer on its previous root when loading fails.
  bool pendingMapFromLibrary_ = false, rollbackFromLibrary_ = false;
  uint32_t libraryRevision_ = 0;
  uint32_t libraryRetryAfterMs_ = 0;
  uint8_t libraryRetryStreak_ = 0;
  void scheduleLibraryRetry(uint32_t baseMs);
  void discardIdleLibraryRefreshLocked(const char *code);
  void queueLibraryRefreshLocked();
  bool libraryShuttingDown_ = false;
  bool libraryRetryPending();
  uint64_t libraryAutomaticBlock_ = 0;
  bool libraryAutomaticBlockKnown_ = false;
  bool libraryCoverageKnown_ = false, libraryCurrentCovered_ = false;
  uint32_t libraryCoverageBoundsMask_ = 0;
  std::string libraryCoveringSession_, libraryCoverageSelection_;
  size_t libraryPageOffset_ = 0;
  int32_t libraryLatitudeE7_ = 0, libraryLongitudeE7_ = 0;
  // These require the state lock.
  bool libraryActionSubmittedLocked() const {
    return librarySubmitted_ && !libraryFileCheckSubmitted_;
  }
  bool libraryFilesUncheckedLocked() const;
  bool libraryWorkQueuedLocked() const;
  const InstalledMap *shownLibraryMapLocked() const;
  bool libraryContentsDueLocked() const;
  bool libraryFallbackDueLocked() const;
  void handOffLibrarySelectionLocked(const ActiveMapSelection &selected,
                                     bool contentsPending, const std::string &commandID);
  void clearLibraryHandoffLocked();
  void releaseLibraryChecks();
  void dropLibraryFileCheckLocked();
  void recheckLibraryMapLocked(const std::string &session);
  void submitLibraryTask();
  static void libraryTask(void *context);
  static void ownedLibraryTask(void *context, const char *, bool);
  void executeLibraryTask();
  void executeLibraryFileCheck();
  void finishLibraryFileCheck(const std::string &session, InstalledMap *found);
  void resumeLibraryContentsCheck(const MapTransferInstaller::InventoryYield &shouldYield);
  void executeLibraryFallback();
  std::vector<InstalledMap> knownLibraryMaps(bool *saved = nullptr) const;
  void recoverLibraryTask(const char *code);
  std::string selectionOperationID(const ActiveMapSelection &selected) const;
  mutable operation::AdmissionFence operationAdmission_;
  bool observeOperationRevision(uint64_t revision) const;
  bool permitsOperationAdmission(const std::string &epoch, uint64_t revision) const;
  std::string operationQuery_;
  std::string operationStatus_;
  bool operationTaskSubmitted_ = false;
  bool operationStatusNotification_ = false;
  std::string terminalOperationID_;
  std::string terminalSessionID_;
  std::string terminalMapID_;
  bool terminalCleanupReported_ = false;
  uint32_t terminalCleanupReportedAtMs_ = 0;
  bool terminalAutomaticExit_ = false;
  bool terminalFailed_ = false;
  std::string rollbackOperationID_;
  struct CommitRecovery {
    operation::Identity identity;
    device_transfer::HttpResponseCompletionToken response;
    bool armed = false;
    bool responseCompleted = false;
    // Failed activation attempts and the earliest next retry (millis).
    uint8_t failures = 0;
    uint32_t retryAfterMs = 0;
    // While waiting for this session's running attempt: the storage progress
    // count last seen, and when it last moved (millis).
    bool waiting = false;
    uint32_t waitingProgress = 0;
    uint32_t waitingSinceMs = 0;
    bool pending() const { return !identity.session.empty(); }
  };
  CommitRecovery commitRecovery_;
  void armCommitRecovery(const device_transfer::HttpRequest &request);
  void retryAcceptedActivation(const std::string &sessionId);
  // These three require the state lock.
  void scheduleCommitRecoveryRetry();
  void deferCommitRecoveryRetry();
  bool commitRecoveryDue() const;
  // Completed retires the disposition and Failed spends an attempt. Deferred
  // waits for this session's attempt that is still running and making storage
  // progress, without spending one.
  enum class CommitRecoveryResult : uint8_t { Completed, Failed, Deferred };
  CommitRecoveryResult recoverCommitDisposition(const CommitRecovery &recovery);
  static void operationTask(void *context);
  void executeOperationTask();
  std::string readOperationStatus(const std::string &operationID) const;
  bool admitReceivingOperation(const device_transfer::HttpRequest &request,
                               const MapStreamInstallSnapshot &snapshot);
  std::string resolveRejectedStreamOperation(const device_transfer::HttpRequest &request,
                                             const MapStreamInstallSnapshot &snapshot);
  bool handleOperationControl(const device_transfer::HttpRequest &request,
                              device_transfer::TransferClient &client);
  bool recordPreparedOperation(const device_transfer::HttpRequest &request,
                       const MapStreamInstallSnapshot &snapshot,
                       const std::string &streamHash);
  std::string pendingMapOperationID_;
  device_transfer::HttpTransferServer ownedTransferServer_;
  device_transfer::HttpTransferServer *transferServer_ =
      &ownedTransferServer_;
  MapTransferInstaller installer_{std::string()};
  mutable SemaphoreHandle_t stateMutex_ = nullptr;
  mutable SemaphoreHandle_t operationStoreMutex_ = nullptr;
  StaticSemaphore_t operationStoreMutexStorage_{};
  StaticSemaphore_t stateMutexStorage_{};
  MapActivationState activationState_;
  MapStreamTrustStore streamTrustStore_;
  MapStreamInstallSnapshot streamInstallState_;
  bool streamStatusActive_ = false;
  bool streamStorageAvailable_ = false;
  std::function<bool()> streamStorageProbe_;
  MapStreamFreeSpaceProbe streamStorageSpaceProbe_;
  MapStreamWriteMemoryLoan streamWriteMemoryLoan_;
  std::string pendingMapRoot_;
  std::string pendingMapSessionId_;
  std::string pendingMapId_;
  bool pendingMapRootTaken_ = false;
  bool pendingRendererAcknowledgement_ = false;
  bool pendingRendererAutomaticExit_ = false;
  bool pendingAutomaticExit_ = false;
  struct DeferredActivation {
    device_transfer::HttpResponseCompletionToken response;
    std::string sessionId;
    uint32_t minimumSequence = 0;

    bool pending() const { return !sessionId.empty(); }
  };
  DeferredActivation deferredActivation_;
  // Unique server grant retained until renderer ACK or verified rollback.
  device_transfer::HttpTransferServer::CommitGrant pendingCommitGrant_ = 0;
  void releaseCommitGrant();
  enum class RollbackKind { None, Transfer, Runtime };
  StorageControlSubmit storageControlSubmit_ = nullptr;
  MapTransferInstaller::InventoryYield firstViewYield_ = nullptr;
  MapTransferInstaller::InventoryYield inventoryYield_ = nullptr;
  std::unique_ptr<MapTransferInstaller::LibraryScan> libraryScan_;
  bool libraryNeedsNextSlice_ = false;
  // The payload-file check behind an already published list. While its slice
  // is submitted it holds librarySubmitted_ too, but no action waits for it.
  std::unique_ptr<MapTransferInstaller::LibraryFileCheck> libraryFileCheck_;
  // The full read of the shown map, in the same slices after the size check.
  std::unique_ptr<MapTransferInstaller::ContentsCheck> libraryContentsCheck_;
  // A damaged map that stays selected because nothing intact came before it.
  std::string libraryNoFallbackSession_;
  bool libraryFileCheckSubmitted_ = false;
  bool libraryFileCheckStale_ = false; // Its slice must drop what it has read.
  bool libraryRefreshOwed_ = false;
  bool libraryIndexSaved_ = false; // Storage worker only.
  std::string libraryScanPolicyError_;
  firmware_update::DeviceOperationOwner *operationOwner_ = nullptr;
  RollbackKind rollbackKind_ = RollbackKind::None;
  bool rollbackSubmitted_ = false;
  bool rollbackComplete_ = false;
  bool rollbackSucceeded_ = false;
  bool rollbackAutomaticExit_ = false;
  std::string rollbackSession_;
  ActiveMapSelection rollbackRestored_;
  static void rollbackTask(void *context);
  void executeRollback();

  bool handleRequest(const device_transfer::HttpRequest &request,
                     device_transfer::TransferClient &client) override;
  void responseDidComplete(const device_transfer::HttpRequest &request,
                           bool peerClosedCleanly) override;
  void responseDidAbort(
      const device_transfer::HttpRequest &request) override;
  bool handleInstallStream(const device_transfer::HttpRequest &request,
                           device_transfer::TransferClient &client);
  // Lowest internal memory seen while one upload was running.
  struct StreamMemoryLow {
    size_t freeBytes = SIZE_MAX;
    size_t largestBytes = SIZE_MAX;
    void sample();
  };
  void recordStreamTiming(const MapStreamInstallSnapshot &snapshot,
                          const StreamMemoryLow &memory, uint64_t networkBytes);
  void handleStatus(device_transfer::TransferClient &client);
  bool sendJson(device_transfer::TransferClient &client, int status, const std::string &body);
  void sendError(device_transfer::TransferClient &client, int status, const std::string &code,
                 const std::string &message);
  void lockState() const;
  void unlockState() const;
  void finishActivation(ActivationStatus status, std::string mapId,
              std::string errorCode, std::string errorMessage);
  void updateActivationProgress(const ActivationProgress &progress);
  bool startActivationTask(const std::string &sessionId, bool automaticExit);
  bool deferActivationUntilResponse(
      const device_transfer::HttpRequest &request, const std::string &sessionId,
      uint32_t minimumSequence = 0);
  void beginDeferredActivation(const DeferredActivation &activation,
                               bool peerClosedCleanly);
  void requestAutomaticExit();
  void executeActivation(const std::string &sessionId, bool automaticExit);
  void finishUnwoundActivation(const std::string &sessionId) noexcept;
  static void ownedActivation(void *context, const char *sessionId,
                              bool automaticExit);
  static void ownedInstalledCleanup(void *context, const char *sessionId,
                                    bool automaticExit);
  bool runStreamActivationTask(const std::string &sessionId,
                               bool automaticExit, bool internalOwner = false);
  void rememberOwnerRecovery(const char *code) noexcept;
  __attribute__((noinline)) void recordActivationOutcome(const std::string &phase,
                                                        const std::string &code);
  __attribute__((noinline)) void recordStorageWriteFailure(const char *code);
  void updateStreamInstallState(const MapStreamInstallSnapshot &snapshot,
                                bool active);
  bool streamStoragePathAccessible() const;
  bool streamStoragePathWritable() const;
  MapStreamRecoveryResult readPendingStreamInstall(MapStreamInstallSnapshot &snapshot) const;
  bool resumePendingStreamActivation(
      const MapStreamInstallSnapshot *recovered = nullptr);
  static void activationTaskThunk(void *arg);
};

} // namespace map_transfer
