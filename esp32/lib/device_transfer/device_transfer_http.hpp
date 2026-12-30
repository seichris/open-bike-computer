#pragma once

#include <Arduino.h>
#include <WiFi.h>
#include <freertos/FreeRTOS.h>
#include <freertos/semphr.h>
#include <freertos/task.h>

#include <array>
#include <cstdint>
#include <string>

#include "commit_boundary_policy.hpp"
#include "device_transfer_network_protocol.hpp"
#include "device_transfer_network_owner.hpp"
#include "device_transfer_session_ready.hpp"
#include "device_transfer_tls.hpp"
#include "transfer_link_grace_policy.hpp"

namespace device_transfer {

// Housekeeping needs a single consistent observation of these fields. Only
// an explicit status request should copy credentials and sample heap/TLS data.
struct TransferActivity {
  bool enabled = false;
  std::string mode;
  bool hasError = false;
  uint32_t errorSequence = 0;
  uint32_t lastUsefulTrafficMs = 0;
  bool authorizedRequestInProgress = false;
};

struct HttpTransferStatus {
  bool configured = false;
  bool enabled = false;
  uint16_t port = 8080;
  std::string mode;
  std::string baseUrl;
  std::string apSsid;
  std::string apPassphrase;
  std::string networkTransport;
  std::string networkSsid;
  bool hotspotFallback = false;
  std::string hotspotFallbackReason;
  std::string sessionToken;
  std::string tlsCertificateSha256;
  uint32_t tlsIdentityVersion = 0;
  std::string pendingTlsCertificateSha256;
  uint32_t pendingTlsIdentityVersion = 0;
  uint32_t transferGeneration = 0;
  uint32_t statusRevision = 0;
  bool secureTransferV1 = false;
  bool signedMapStreamV1 = false;
  std::string legacyArchivePolicy;
  std::string lastErrorCode;
  std::string lastErrorMessage;
  uint32_t errorSequence = 0;
  uint32_t lastUsefulTrafficMs = 0;
  bool authorizedRequestInProgress = false;
  uint32_t internalFree = 0;
  uint32_t internalLargest = 0;
  uint32_t dmaFree = 0;
  uint32_t dmaLargest = 0;
  uint32_t psramFree = 0;
  uint32_t psramLargest = 0;
  uint32_t minimumInternalFree = 0;
  uint32_t minimumInternalLargest = 0;
  uint32_t minimumDmaFree = 0;
  uint32_t minimumDmaLargest = 0;
  uint32_t minimumPsramFree = 0;
  uint32_t minimumPsramLargest = 0;
  uint32_t workerStackHighWaterBytes = 0;
  uint32_t internalOwnerStackHighWaterBytes = 0;
  std::string resourcePhase;
  NetworkStartResult networkStart;
  TransferFailureRecord lastTransferFailure;
};

struct HttpRequest {
  std::string mapContentSession;
  std::string mapLogicalID;
  std::string mapManifestReceipt;
  std::string mapSignedManifestReceipt;
  std::string mapStreamBytes;

  std::string mapOperationAdmissionEpoch;
  uint64_t mapOperationAdmissionRevision = 0;
  bool hasMapOperationAdmissionRevision = false;
  std::string mapOperationID;
  std::string mapStreamSHA256;
  bool mapOperationHeadersPresent = false;
  std::string method;
  std::string path;
  std::string transferToken;
  std::string contentType;
  uint64_t contentLength = 0;
  bool hasContentLength = false;
  bool connectionClose = false;
  bool connectionReuseRequested = false;
  uint64_t requestSequence = 0;
  uint32_t transferGeneration = 0;
};

class HttpRequestHandler {
public:
  virtual ~HttpRequestHandler() = default;
  virtual bool handleRequest(const HttpRequest &request,
                             TransferClient &client) = 0;
  virtual bool allowShortUnauthenticatedResponseCompletion(
      const HttpRequest &request) const {
    return false;
  }
  virtual void responseDidComplete(const HttpRequest &request,
                                   bool peerClosedCleanly) {}
  virtual void responseDidAbort(const HttpRequest &request) {}
  // Called only by the HTTP worker after all requests have unwound, before
  // its handle is cleared. Resource owners finish cancellation here.
  virtual void workerWillStop() {}
};

class HttpTransferServer {
public:
  using StatusChangedCallback = void (*)();

  void configure(uint16_t port = 8080,
                 std::string apSsid = kTransferAccessPointSsid);
  void configure(HttpRequestHandler *handler, uint16_t port = 8080,
                 std::string apSsid = kTransferAccessPointSsid);
  bool registerHandler(std::string pathPrefix, HttpRequestHandler *handler);
  void setStatusChangedCallback(StatusChangedCallback callback);
  void setNetworkOperationOwner(NetworkOperationOwner *owner);
  // Runs one bounded handler call on the network owner's internal-RAM stack.
  // This worker's stack may be PSRAM, where flash-backed storage must not run.
  bool runOnInternalStack(void (*call)(void *), void *context);
  bool setEnabled(bool enabled);
  bool setEnabled(bool enabled, std::string mode);
  bool setPreferredNetwork(const LanCredentials &credentials);
  bool forceHotspotFallbackAfterEndpointFailure();
  void clearPreferredNetwork();
  bool bindAuthenticatedBleSession(uint64_t sessionId);
  void clearAuthenticatedBleSession();
  bool suspendFirmwareAuthenticatedBleSession();
  // A BLE link ended during a map or diagnostics transfer: the authenticated
  // owner's own link lost without the firmware asking opens the policy's
  // grace window (token, generation, listener and in-flight client stay); a
  // later disconnect inside an open window keeps that window's deadline;
  // anything else means the immediate teardown.
  transfer_link_grace_policy::LinkLoss suspendOwnerBleSessionForLinkLoss(
      uint32_t nowMs, bool linkWasAuthenticated, bool firmwareRequested);
  bool bleLinkGraceActive() const;
  // A BLE link appeared while the window is open: the deadline moves per the
  // policy (a full window from now, within the cap from the loss). Returns
  // the time left until the deadline afterwards, 0 when no window is open.
  uint32_t extendBleLinkGraceForLink(uint32_t nowMs);
  // Milliseconds since the loss that opened the window, 0 when none is open.
  uint32_t bleLinkGraceElapsedMs(uint32_t nowMs) const;
  // Tears the session down (clearAuthenticatedBleSession) once the window has
  // passed without the owner rebinding; returns whether it did.
  bool expireBleLinkGraceIfDue(uint32_t nowMs);
  bool isSessionEnabled() const;
  // Fills `ready` only for SessionStart::Ready: the listener is bound and the
  // session is still authorized.
  SessionStart sessionStart(SessionReady &ready) const;
  bool prepareTlsIdentityRotation();
  bool commitTlsIdentityRotation(
      const std::string &expectedCertificateSha256);
  bool cancelTlsIdentityRotation();
  void setLastError(const std::string &code, const std::string &message);
  void noteStatusChanged(const char *resourcePhase);
  void sampleResources(const char *resourcePhase);
  // Diagnostics only: call after consumer manifest/operation validation. Fenced
  // by current request authority; cannot authorize work or alter a receipt.
  bool bindResourceOperation(const HttpRequest &request, const std::string &mode,
                             const std::string &operationID);
  void process();
  TransferActivity activity() const;
  HttpTransferStatus status() const;
  bool isRequestAuthorized(const HttpRequest &request);
  void noteDiagnosticsModeDecision(bool matches);
  using CommitGrant = commit_boundary_policy::Grant;
  CommitGrant beginAuthorizedCommit(const HttpRequest &request,
                                    const std::string &mode,
                                    const std::string &operation,
                                    const std::string &artifact);
  bool endAuthorizedCommit(CommitGrant grant);
  void setCommitAdmissionClosed(bool closed);
  bool commitInProgress() const;
  void beginShutdown();
  void pollShutdown();
  bool isShutdownQuiescent() const;
  // Authorization is already gone, but publishing empty status or accepting
  // a replacement must wait until the owner has reaped the worker.
  bool workerRetiring() const;
  bool pollWorkerStopped();

private:
  uint16_t port_ = 8080;
  bool configured_ = false;
  bool enabled_ = false;
  bool startedAp_ = false;
  bool startedStation_ = false;
  bool networkStopFailed_ = false;
  // The current session's listener is bound. Unlike the worker-owned
  // listenerReady_, this is guarded by stateMutex_.
  bool sessionListening_ = false;
  bool hotspotFallback_ = false;
  std::string hotspotFallbackReason_;
  std::string requestedHotspotFallbackReason_;
  std::string networkTransport_;
  std::string networkSsid_;
  LanCredentials preferredNetwork_;
  std::string mode_;
  std::string apSsid_ = kTransferAccessPointSsid;
  std::string apPassphrase_;
  std::string sessionToken_;
  TransferTlsIdentityStore tlsIdentityStore_;
  uint64_t authenticatedBleSessionId_ = 0;
  bool bleLinkGraceActive_ = false;
  uint32_t bleLinkGraceDeadlineMs_ = 0;
  uint32_t bleLinkGraceLossMs_ = 0;
  WiFiServer server_{8080};
  mutable SemaphoreHandle_t stateMutex_ = nullptr;
  mutable SemaphoreHandle_t tlsIdentityMutex_ = nullptr;
  // Waiters can sample the current owner before they own stateMutex_.
  // The label is copied by its own task while still alive.
  struct StateOwner {
    char name[configMAX_TASK_NAME_LEN] = {};
    const void *site = nullptr;
  };
  mutable portMUX_TYPE stateProbeMux_ = portMUX_INITIALIZER_UNLOCKED;
  mutable StateOwner stateOwner_;
  mutable StateOwner stateWaitOwner_;
  mutable uint32_t stateLockedMs_ = 0;
  mutable uint32_t stateLockWaitMs_ = 0;
  std::string lastErrorCode_;
  std::string lastErrorMessage_;
  uint32_t errorSequence_ = 0;
  uint32_t lastUsefulTrafficMs_ = 0;
  bool requestInProgress_ = false;
  bool currentRequestAuthorized_ = false;
  uint8_t currentAuthorizationBits_ = 0;
  TransferFailureRecord lastTransferFailure_;
  commit_boundary_policy::Boundary commitBoundary_;
  uint32_t transferGeneration_ = 0;
  uint64_t requestSequence_ = 0;
  uint32_t statusRevision_ = 1;
  StatusChangedCallback statusChangedCallback_ = nullptr;
  uint32_t minimumInternalFree_ = UINT32_MAX;
  uint32_t minimumInternalLargest_ = UINT32_MAX;
  uint32_t minimumDmaFree_ = UINT32_MAX;
  uint32_t minimumDmaLargest_ = UINT32_MAX;
  uint32_t minimumPsramFree_ = UINT32_MAX;
  uint32_t minimumPsramLargest_ = UINT32_MAX;
  uint32_t workerStackHighWaterBytes_ = 0;
  bool workerStackSampleAvailable_ = false;
  std::string resourcePhase_ = "unobserved";
  // Boot-local correlation, retained through revocation/owner cleanup. Never
  // use the rotating authorization token as an operation identifier.
  uint32_t resourceCycle_ = 0;
  uint32_t resourceSample_ = 0;
  char resourceMode_[12] = {};
  char resourceOperation_[37] = {};
  NetworkStartResult networkStart_;
  // Worker-owned observation state; at most 16 two-record samples per session.
  NetworkReadinessSnapshot lastReadiness_;
  uint32_t readinessSamples_ = 0, lastReadinessPollMs_ = 0, readinessGeneration_ = 0;
  uint32_t acceptedClients_ = 0, tlsSucceeded_ = 0, tlsFailed_ = 0;
  bool listenerReady_ = false;
  bool readinessObserved_ = false;
  bool powerLockHeld_ = false;
  struct HandlerRegistration {
    std::string pathPrefix;
    HttpRequestHandler *handler = nullptr;
  };
  std::array<HandlerRegistration, 4> handlers_{};
  size_t handlerCount_ = 0;
  TaskHandle_t workerTask_ = nullptr;
  bool workerStopped_ = false;
  void armWorkerRetirementLocked();
  uint32_t workerStopStartedMs_ = 0, workerStopTimeoutMs_ = 0;
  bool workerStopDebug_ = false;
  TransferClient *activeClient_ = nullptr;
  NetworkOperationOwner *networkOperationOwner_ = nullptr;

  bool handleClient(TransferClient &client, size_t requestIndex);
  void runWorker();
  bool startNetwork();
  void stopNetwork();
  static void workerTaskThunk(void *arg);
  HttpRequestHandler *handlerForPath(const std::string &path) const;
  std::string generateSessionToken() const;
  void sendError(TransferClient &client, int status, const std::string &code,
                 const std::string &message);
  void rememberError(const std::string &code, const std::string &message);
  void observeResources(const char *phase);
  void observeNetwork(const char *phase, bool force = false);
  void observeTransport(const char *phase, int32_t error = 0);
  void signalStatusChanged();
  void lockState() const;
  void unlockState(bool report = true) const;
  void lockTlsIdentity() const;
  void unlockTlsIdentity() const;
  void interruptActiveClientLocked() const;
};

struct HttpResponseHeader {
  const char *name = nullptr;
  const char *value = nullptr;
};

bool sendHttpHead(TransferClient &client, int status,
                  uint64_t contentLength = 0,
                  const char *contentType = nullptr,
                  const HttpResponseHeader *additionalHeaders = nullptr,
                  size_t additionalHeaderCount = 0);
// Bound sustained TLS records and yield between them so Wi-Fi/AES DMA buffers
// can drain before the next allocation on the AMOLED board's internal heap.
bool writeHttpBytes(TransferClient &client, const uint8_t *data,
                    size_t length,
                    uint32_t timeoutMs = 5000,
                    size_t maximumChunkBytes = 1024,
                    uint32_t interChunkDelayMs = 2);
bool sendHttpJson(TransferClient &client, int status,
                  const std::string &body);
bool sendHttpError(TransferClient &client, int status,
                   const std::string &code,
                   const std::string &message);
bool readHttpBody(TransferClient &client, uint64_t contentLength,
                  uint64_t maxLength, std::string &body,
                  uint32_t timeoutMs = 5000);

} // namespace device_transfer
